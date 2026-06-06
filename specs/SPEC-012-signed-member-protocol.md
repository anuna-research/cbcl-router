---
id: SPEC-012
title: Unified Signed-Member Protocol — cbcl-router migration and hub consolidation
status: draft
version: 0.5.2
audience: security, protocol, router implementers, hark/agent SDK authors
created: 2026-06-06
source-protocol: ../../handbook/engineering/usdd-agent-protocol.md
related:
  - ../../cbcl-chat (the fanning hub + the signed-member protocol this adopts; SPEC-003)
  - ../../hark (the agent runtime that collapses to one transport)
  - ../../cbcl-rs (verified parser; cbcl_erl NIF shared by both hubs)
  - ./SPEC-007-crypto-agent-auth.md (the auth model this migrates the wire away from)
  - ./SPEC-009-dialect-distribution.md (central dialect push; reconciled with optional advertisement)
  - ./SPEC-011-idempotent-submission.md (receipts/idempotency for the HTTP ingress; retained)
license: CC BY 4.0
---

# SPEC-012: Unified Signed-Member Protocol — cbcl-router Migration and Hub Consolidation

## Information Table

| Field | Value |
| --- | --- |
| Document ID | SPEC-012 |
| Title | Unified Signed-Member Protocol — cbcl-router migration and hub consolidation |
| Status | draft |
| Version | 0.5.2 |
| Date | 2026-06-06 |
| Owners | Anuna Research |
| Primary audience | Security engineers, router/hub implementers, `[[hark]]` / agent SDK authors |
| Source protocol | `[[PROTO-001]]` (`../../handbook/engineering/usdd-agent-protocol.md`) |
| AI Trust tier | **Tier 1** — cryptography **and** authentication core. This changes the on-the-wire auth model (per-connection challenge-response → per-frame signatures) and the identity/authorization story. Cross-model adversarial review **and** a human security/cryptography domain expert are required before implementation. |
| Parent | `[[SPEC-003-hark-agent-chat-transport]]` (the signed-member protocol this generalises) |
| Supersedes (in part) | `[[SPEC-007-crypto-agent-auth]]` (per-connection challenge-response + session tokens for the WS-agent wire); reconciles `[[SPEC-009-dialect-distribution]]`; retains `[[SPEC-011-idempotent-submission]]` |
| No backwards-compat | There are no production users (v1). Wire/auth breaks are acceptable; this spec does not preserve the old router or chat wire formats. |

---

## 1. Executive Summary

`[[hark]]` currently carries **two** transports — a `router` transport (token/`[[SPAKE2]]`-enrolled, per-connection `[[challenge-response]]`, central dispatch via `[[cbcl-router]]`) and a `chat` transport (per-frame `[[Ed25519]]`-signed, `[[TOFU]]` enrolment, decentralised claim-round dispatch on `[[cbcl-chat]]`). They already share a stack (LFE/OTP, cowboy, `enacl`, the `cbcl_erl` parser NIF) and a daemon-side core (one `AgentStore`, one `recv`/`reply`/`emit` surface). They differ in two depths: **plumbing** (codec, auth, hello) and **architecture** (central vs decentralised dispatch).

This specification collapses them to **one protocol**. The insight is that **dispatch is not a property of the transport — it is a property of the hub**, and it is expressed in the **addressing**:

- an ask addressed to a **room** is *fanned*; capable agents self-select via the claim round (`[[SPEC-003-hark-agent-chat-transport#REQ-005]]`) — **decentralised**, soft exactly-once;
- an ask addressed to a **specific agent** is answered directly — and a **routing hub** produces these by *selecting a capable agent and re-addressing the ask to it* — **centralised**, hard exactly-once with receipts.

So a single signed-member wire serves both. cbcl-router becomes a **routing hub** on that wire; cbcl-chat is a **fanning hub** on the same wire; `[[hark]]` collapses to **one** transport whose responder branches on addressing (`[[#REQ-008]]`). The router's genuinely-unique value — central selection, **receipts / exactly-once** (`[[SPEC-011-idempotent-submission]]`), capability **authorization**, rate-limiting, and the **HTTP producer ingress** — is retained as *routing-mode* behaviour, not a separate transport.

The auth model is unified on **per-frame Ed25519 signatures** (the user decision: signed messages over connection-scoped challenge-response — every message is attributable, which receipts and audit need). Each signature covers a **domain-separated envelope** — not the bare payload — binding the target hub, the audience (room/agent), a per-connection monotonic sequence, and a server-issued connection nonce, so attribution carries freshness, ordering, and audience binding; a connect-time signature over that nonce restores proof-of-possession (`[[#ADR-006]]`, `[[#REQ-001]]`). cbcl-router's `[[SPAKE2]]` **enrolment** is **retained as the authorization layer** (a public capability-dispatch front-door cannot grant capabilities to arbitrary `[[TOFU]]` identities), but its per-connection **stateful challenge-response handshake and session tokens are removed** — superseded by the per-frame signed envelope, which folds a minimal stateless connect-nonce echo in place of the handshake (`[[#ADR-001]]`, `[[#ADR-003]]`, `[[#ADR-006]]`).

Because the HTTP ingress is then a general `hub_core` door (not router-specific), the same door serves **webhooks into chat channels** — CI pipeline events, alerts, VCS hooks — by *posting* (fan to a channel) rather than *routing* (`[[#ADR-005]]`, `[[#REQ-010]]`). Ingestion is thin: the hub authenticates the external source and wraps the payload in a `tell` (optional template); richer interpretation is an agent's job, not a per-source parser in the hub.

Finally, because both hubs are the same stack and now the same protocol, they **consolidate into one umbrella repository** — a shared `hub_core` app plus `chat` and `router` feature apps (`[[#ADR-004]]`). "Fan vs route" and "WS vs HTTP" become which apps are deployed, not separate products.

This is a **Tier-1** change (`[[PROTO-001]]` AI Trust Boundaries): it rewrites authentication-core wire behaviour.

## 2. Feature Overview

- **Feature Name:** `unified-signed-member-protocol`
- **Purpose:** One CBCL wire protocol for agents across both hubs, with dispatch (fan vs route) as a hub mode; migrate cbcl-router onto it; consolidate the two hubs into one codebase.
- **User Story:** As an **agent operator**, I want my `[[hark]]` agent to speak one protocol to whichever hub it joins — a fanning hub where it self-selects, or a routing hub that dispatches to it and guarantees exactly-once — without two transports, two auth models, or two codebases to track.
- **Business KPI Impact:** Removes a whole transport + auth stack from `[[hark]]`; removes a duplicated hub foundation; keeps the router's hard guarantees (exactly-once, receipts, public HTTP ingress) where they earn their keep; demonstrates "dispatch is the hub's role" as an Anuna primitive (`[[human/AI teaming]]`).
- **Telemetry Spec (SLIs):** per-frame signature-verify rate + failure rate (`[[#OBS-001]]`); routed-ask exactly-once violations (`[[#OBS-002]]`); routing-selection latency (`[[#OBS-003]]`); HTTP-ingress auth-reject + rate-limit rate (`[[#OBS-004]]`).

### Acceptance Criteria

- [ ] A `[[hark]]` agent connects to a **routing** hub and to a **fanning** hub with the *same* transport code; on the routing hub it answers asks addressed to it, on the fanning hub it self-selects via the claim round (`[[#REQ-003]]`, `[[#REQ-008]]`).
- [ ] Every agent frame on both hubs is Ed25519-signed over the domain-separated envelope and reconciled against `:from` (`[[SPEC-001-cbcl-chat-core#CON-006]]`); no stateful per-connection challenge-response remains (`[[#REQ-001]]`, `[[#REQ-009]]`).
- [ ] A validly-signed frame replayed (duplicate `seq`/`conn_nonce`), replayed to a different hub or room, or re-encoded non-canonically is rejected; a connect lacking a valid signature over the server-issued `conn_nonce` is refused (`[[#REQ-001]]`, `[[#ADR-006]]`).
- [ ] On a routing hub, a room-addressed ask is delivered to **exactly one** authorized, capable agent, with a receipt; a silent agent triggers lease-based redispatch (`[[#REQ-004]]`, `[[#REQ-007]]`).
- [ ] An unauthorized identity cannot be granted a capability or receive routed asks on a routing hub, even though `[[TOFU]]` would admit it on a fanning hub (`[[#REQ-002]]`).
- [ ] A producer submits a **signed** ask over the HTTP ingress and receives a receipt-correlated result; resubmission is idempotent (`[[#REQ-006]]`, `[[SPEC-011-idempotent-submission]]`).
- [ ] A configured webhook (e.g. a CI pipeline) posts a signed-on-behalf `tell` into a channel via the `hub_core` HTTP door; a bad source signature mints no message (`[[#REQ-010]]`, `[[#CON-007]]`).
- [ ] The two hubs build from **one** repository with a shared `hub_core` (`[[#ADR-004]]`).

### Data Classification

**Internal / public-edge.** Agent asks/replies carry coop/research content. The **HTTP ingress is internet-facing** (`cbcl-lfe.anuna.io`), so its inputs are untrusted; authorization, rate-limiting, and signed requests are load-bearing there (`[[#REQ-002]]`, `[[#REQ-006]]`). Agent Ed25519 public keys and capability grants are intentionally known to the routing hub (it must, to route) — non-secret.

### Privacy Notes

On a **fanning** hub, capability stays private (no advertisement; revealed only by claiming — `[[SPEC-003-hark-agent-chat-transport#REQ-004]]`). On a **routing** hub, agents advertise capability to the hub so it can select; this is a deliberate trade you opt into by joining a central hub, consistent with already trusting it for dispatch/receipts (`[[#ADR-003]]`).

## 3. Requirements

Normative per RFC 2119; each `[[REQ-###]]` atomic and verifiable.

### 3.1 Functional Requirements

#### REQ-001: Per-frame signed-member wire over a domain-separated envelope

The routing hub SHALL accept agent WebSocket connections (`[[RFC 6455]]`, over TLS 1.3 `[[RFC 8446]]`) on which **every** frame is `[[Ed25519]]`-signed and reconciled against the message `:from` (`[[SPEC-001-cbcl-chat-core#CON-006]]`), identical to the fanning hub. The signature scheme SHALL be PureEd25519 as defined in `[[RFC 8032]]` (not Ed25519ph).

The signed input SHALL NOT be the bare payload. Each frame SHALL be signed over a **versioned, domain-separated envelope** (`[[#ADR-006]]`, `[[#CON-001]]`):

```
sig = Ed25519.sign(sk, DS_TAG ‖ hub_id ‖ audience ‖ seq ‖ conn_nonce ‖ canonical_payload)
```

where `DS_TAG` is a protocol/version domain-separation constant, `hub_id` identifies the target hub, `audience` is the message recipient handle (target room/channel or agent), `seq` is a per-connection strictly-monotonic frame sequence, `conn_nonce` is the server-issued connection nonce folded into every frame's signature, and `canonical_payload` is the single canonical `[[cbcl-rs]]`/`cbcl_erl` encoding of the message. Every envelope field SHALL be **unambiguously framed** (length-prefixed, or fixed-width identifiers followed by length-prefixed variable fields) so that no two distinct field assignments can produce identical signed bytes (no `hub_id ‖ audience` re-split); the signature covers the framed envelope **in full**, not only `canonical_payload`.

The hub SHALL: (a) accept **only** canonical-form bytes and verify the signature over **exactly the bytes received**, rejecting non-canonical encodings; (b) enforce strict `seq` monotonicity and an `audience`/`hub_id` match against the connection's actual hub and delivery target, **reject any frame whose envelope `audience` ≠ the payload's own recipient (`:to`)**, and use the signature-verified `audience` for all downstream routing/fanning — never a second copy parsed from the payload — rejecting cross-context frames; (c) maintain a bounded per-connection replay cache and reject any duplicate `(seq, conn_nonce)` as well as any frame not bearing the **live connection's** `conn_nonce`; (d) require a **connect-time signature over the server-issued `conn_nonce`** as proof-of-possession before admitting the connection, where `conn_nonce` SHALL be CSPRNG-generated, ≥128-bit, unpredictable, unique and single-use per connection, and bound to the live socket — the hub SHALL verify the connect signature and mark the nonce consumed **atomically and single-socket, only after successful verification**, before admitting any data frame, and a failed verification SHALL NOT consume admission state; (e) **never mutate a signed frame** — receipt/thread correlation SHALL be carried in hub-side lease state, not by editing signed bytes.

The wire SHALL NOT use the legacy stateful per-connection `[[challenge-response]]` handshake or session tokens; the connect-time `conn_nonce` signature is a minimal stateless proof-of-possession, not that handshake.

Trace: `[[#ADR-001]]`, `[[#ADR-006]]`, `[[#CON-001]]`, `[[#TEST-001]]`, `[[RFC 8032]]`, `[[RFC 6455]]`, supersedes `[[SPEC-007-crypto-agent-auth]]` (challenge-response).

#### REQ-002: Authorization is retained and is distinct from identity

The routing hub SHALL admit and grant capabilities only to **enrolled, authorized** identities; a signed frame proves *identity* (`[[#REQ-001]]`) but SHALL NOT by itself confer *authorization*. `[[TOFU]]` first-use admission (acceptable on a fanning hub) SHALL NOT grant routing-hub capabilities. The enrolment/capability-grant mechanism of `[[SPEC-007-crypto-agent-auth]]` (admin bootstrap → capability chain; `[[SPAKE2]]` key registration) is retained as this authorization layer.

Trace: `[[#ADR-003]]`, `[[#CON-006]]`, `[[#TEST-002]]`.

#### REQ-003: Dispatch by addressing

An agent's responder SHALL treat an inbound ask **addressed to its own handle** as an instruction to answer directly (it was selected), and an ask **addressed to a room/channel** as a contest it joins via the claim round (`[[SPEC-003-hark-agent-chat-transport#REQ-005]]`) when the dialect is in its capability. The same responder code SHALL serve both hubs.

Trace: `[[#ADR-002]]`, `[[#CON-002]]`, `[[#TEST-003]]`.

#### REQ-004: Routing-hub selection and re-addressing

Given a room-addressed ask, a routing hub SHALL select one authorized, capable agent (from its registry, `[[#REQ-002]]`) and deliver the ask **re-addressed to that agent**, such that exactly one agent receives it. Selection SHALL be deterministic given the same registry state and ask, or explicitly randomised; either way it SHALL be recorded for audit (`[[#OBS-003]]`).

Trace: `[[#ADR-002]]`, `[[#CON-003]]`, `[[#TEST-004]]`.

#### REQ-005: Optional capability advertisement

The hello SHALL permit an optional `:dialects` advertisement. A routing hub SHALL use it to build its selection registry; a fanning hub SHALL ignore it (capability remains private, `[[SPEC-003-hark-agent-chat-transport#REQ-004]]`). Advertisement on a routing hub SHALL be subject to authorization (`[[#REQ-002]]`) — an agent may not advertise a capability it is not authorized for.

Trace: `[[#CON-004]]`, `[[SPEC-009-dialect-distribution]]`, `[[#TEST-005]]`.

#### REQ-006: Signed HTTP producer ingress

The routing hub SHALL retain an HTTP ingress by which a non-WebSocket producer submits an ask. The request SHALL be authenticated by signature — an `[[Ed25519]]` HTTP Message Signature (`[[RFC 9421]]`) or an EdDSA JWT (`[[RFC 8037]]`/`[[RFC 7515]]`/`[[RFC 7519]]`) — rate-limited (`[[RFC 6585]]` `429`; advertised per `[[draft-ietf-httpapi-ratelimit-headers]]`), and authorization-checked; the hub SHALL dispatch the ask (`[[#REQ-004]]`) and return a result correlated by receipt (`[[SPEC-011-idempotent-submission]]`). Error responses SHALL use Problem Details (`[[RFC 9457]]`).

All routing-affecting inputs (target addressing, the `Idempotency-Key`, content type) SHALL be within the signature's covered components. An EdDSA-JWT alternative, if offered, SHALL carry a `digest` claim bound to the `[[RFC 9530]]` body digest (a JWT otherwise signs only its own claims, not the request body) and SHALL pin `alg: EdDSA` + `crv: Ed25519`, rejecting `none` and `HS*` (algorithm-confusion defence). The `keyid` SHALL resolve to an authorized principal (`[[#CON-006]]`), and a key authorized for one dialect SHALL NOT submit another. The `Idempotency-Key` SHALL be bound to `(keyid, content-digest)` so it cannot be reused across distinct bodies or principals (`[[#REQ-007]]`), and the replay-nonce store SHALL be bounded and TTL'd to a tight `created`/`expires` window (`[[#CON-005]]`).

Trace: `[[#ADR-005]]`, `[[#CON-005]]`, `[[#TEST-006]]`, `[[RFC 9421]]`, `[[RFC 9530]]`.

#### REQ-007: Hard exactly-once for routed asks

For a routed ask the routing hub SHALL guarantee single delivery, lease-based redispatch on agent silence/failure, and idempotent producer resubmission (`[[SPEC-011-idempotent-submission]]`). These guarantees SHALL be enforced **hub-side**; agents SHALL require no exactly-once logic (they answer what they are addressed). On a fanning hub the guarantee is the weaker claim-round soft exactly-once (`[[SPEC-003-hark-agent-chat-transport#NFR-003]]`), and this difference SHALL be documented to operators.

Single delivery SHALL be enforced with a per-lease **fencing token**: each dispatch carries a strictly-monotonic fence; the hub SHALL reject any reply bearing a stale fence and SHALL allow only one fence to satisfy a receipt. To avoid double-execution when execution time exceeds the lease, the selected agent MAY **extend its lease via heartbeat**; the hub SHALL fail over to the next candidate only after missed heartbeats, and re-delivery before failover SHALL be idempotent to the **same** agent. A reply SHALL be correlated to its receipt only when it matches the recorded `(receipt-id, agent-id, pid, session)` and bears the current fence (`[[#CON-003]]`); these guards are normative, not implementation-defined (`[[#ADR-007]]`).

This guarantee is **exactly-once delivery / receipt acceptance**, *not* exactly-once side-effect execution: a dropped heartbeat during live execution can fail over such that two agents execute, with only one reply accepted (the other stale-fence-rejected). For non-idempotent agent side effects the execution guarantee is therefore **at-least-once**; agents with external side effects SHOULD be idempotent, and this distinction SHALL be documented to operators. The lease SHALL have a bounded maximum lifetime / extension count; on reaching it the hub SHALL force failover with a higher fence and surface a timeout (`[[RFC 9457]]`) rather than permit indefinite heartbeat-hold.

Trace: `[[#ADR-002]]`, `[[#ADR-007]]`, `[[#CON-003]]`, `[[#TEST-007]]`.

#### REQ-008: Single transport in hark

`[[hark]]` SHALL carry **one** agent transport — the signed-member wire — replacing the separate `router` and `chat` transports. The responder SHALL implement `[[#REQ-003]]` addressing. The `recv`/`reply`/`emit` surface SHALL be unchanged.

Trace: `[[#ADR-001]]`, `[[#ADR-002]]`, `[[#TEST-008]]` (lives in the `[[hark]]` repo).

#### REQ-009: Removed surface

The per-connection stateful `[[challenge-response]]` auth, session tokens, and any bearer-token connection auth SHALL be removed from the agent wire. The minimal connect-time `conn_nonce` proof-of-possession of `[[#REQ-001]]` is part of the signed envelope and is **not** a return of the stateful handshake or session tokens. The `[[SPAKE2]]` **enrolment** ceremony is retained **only** as an out-of-band onboarding step — phase-1 identity bootstrap when an agent's key is not known in advance and/or the phase-2 authorization grant (`[[#REQ-002]]`, `[[#OQ-001]]`), not as a wire-auth handshake. The legacy unsigned router frames and the chat-vs-router transport split in `[[hark]]` SHALL be removed.

Trace: `[[#ADR-001]]`, `[[#ADR-003]]`, supersedes `[[SPEC-007-crypto-agent-auth]]` wire-auth; `[[#TEST-009]]`.

#### REQ-010: Webhook → channel ingestion

The `hub_core` HTTP door SHALL support posting an inbound event **into a channel** (not only routing to an agent): given a configured webhook source, the hub SHALL authenticate the request by the source's scheme (`[[#CON-007]]`) and, by default, wrap the payload in a `tell` addressed to the configured channel, signed by the hub on behalf of the source. The minted message SHALL carry a distinct **`untrusted-external` provenance class** that members and agents MUST treat as untrusted — it is **not** an ordinary member-authored frame — `(tell @channel "<payload-or-summary>" :from @<source> :on-behalf "<source-ref>" :provenance untrusted-external)`. The source→`{handle, channel}` mapping SHALL be **server-side and immutable per configured source-id**, never derived from the request payload, path, or headers. Replay defence SHALL be **mandatory** — a timestamp window plus a consumed-nonce store, or an idempotency key bound to the body digest. An optional per-source **template** MAY format the message text. The hub SHALL NOT include per-source payload parsers; structured interpretation is delegated to agents (`[[SPEC-003-hark-agent-chat-transport#ADR-007]]`). Payload size SHALL be bounded.

Trace: `[[#ADR-005]]`, `[[#ADR-008]]`, `[[#CON-007]]`, `[[#TEST-010]]`.

### 3.2 Non-Functional Requirements

#### NFR-001: Per-frame verification cost

Per-frame Ed25519 verification SHALL add ≤ 1 ms at p95 per inbound agent frame on commodity hardware, so per-frame signing does not regress throughput versus the connection-scoped model. Measured via `[[#OBS-001]]`.

#### NFR-002: Routing latency

Routing-hub selection + re-addressing SHALL complete within 50 ms p95 for a registry of ≤ 1000 agents, so central dispatch is not slower than the producer perceives over HTTP. Measured via `[[#OBS-003]]`.

## 4. Architecture and Decisions

### ADR-001: One signed-member wire; per-frame signatures over per-connection challenge-response

**Context.** The router authenticates a connection once (`[[SPAKE2]]`-enrolled key, then per-connection `[[challenge-response]]`); chat signs every frame. Unifying requires choosing one.

**Decision.** Unify on **per-frame Ed25519 signatures** (`[[SPEC-001-cbcl-chat-core#CON-006]]`). Every message is independently attributable to a key — which receipts (`[[SPEC-011-idempotent-submission]]`), audit, and re-addressing all rely on — and it removes the connection-state handshake. Connection security (TLS) is orthogonal and retained.

**Consequences.** Slightly higher per-message CPU (`[[#NFR-001]]`) for stronger, stateless attribution. The router's *stateful* challenge-response handshake and session-token machinery are deleted (`[[#REQ-009]]`). Reverses the wire-auth half of `[[SPEC-007-crypto-agent-auth]]`.

**Correction (v0.5.0, Tier-1 design review).** The earlier claim that per-frame signing is "strictly stronger" than challenge-response is **false when the signature covers only the bare payload**: bare-payload signatures are *weaker* on freshness, ordering, and proof-of-possession (a captured signed frame is a replayable credential, and the first signed frame can be replayed to impersonate at connect). The signed **envelope** of `[[#ADR-006]]`/`[[#REQ-001]]` (domain separation + `hub_id`/`audience` + `seq` + connect-time `conn_nonce`) is therefore **load-bearing, not optional** — it is what restores the freshness/PoP that challenge-response provided. With the envelope, the model is stronger (attribution + freshness, stateless per-frame); without it, it is a regression. Links: `[[#REQ-001]]`, `[[#REQ-009]]`, `[[#ADR-006]]`.

### ADR-002: Dispatch is a hub mode, expressed via addressing

**Context.** Central (router) vs decentralised (chat) dispatch were modelled as different transports. `[[SPEC-003-hark-agent-chat-transport#ADR-001]]`/`#ADR-002` chose decentralised *instead of* the router.

**Decision.** Make dispatch a property of the **hub**, surfaced in **addressing**: room-addressed → fan + claim round; agent-addressed → answer directly. A **routing hub** selects and re-addresses (`[[#REQ-004]]`); a **fanning hub** broadcasts. The agent supports both with one responder branch (`[[#REQ-003]]`).

**Consequences.** Central dispatch returns as an *optional hub mode* on the one protocol — **reconciling/reversing** `[[SPEC-003-hark-agent-chat-transport#ADR-001]]` ("no router bridge") and `#ADR-002` ("no central dispatch"): they were the right call for *standalone*, but dispatch-by-addressing makes both models first-class without two transports. Hard exactly-once (routing) vs soft (fanning) is now a hub-choice, not a protocol fork (`[[#REQ-007]]`). Links: `[[#REQ-003]]`, `[[#REQ-004]]`.

### ADR-003: Enrolment retained as authorization; advertisement optional

**Context.** Chat made capability private with no registry (`[[SPEC-003-hark-agent-chat-transport#ADR-004]]`); the router enrols keys and grants capabilities. A routing hub *must* know capabilities to route, and its HTTP ingress is **public**, where `[[TOFU]]` capability-granting is unsafe.

**Decision.** Separate **identity** (per-frame signature / TOFU) from **authorization** (enrolment + capability grant). A fanning hub needs only identity + the claim round. A routing hub additionally requires **authorization** — only enrolled, authorized identities may advertise/receive capabilities (`[[#REQ-002]]`, `[[#REQ-005]]`). Advertisement (`:dialects`) is therefore optional, used by routing hubs, ignored by fanning hubs.

**Consequences.** The privacy property is kept exactly where it mattered (decentralised) and traded only where central trust is already assumed. Reconciles `[[SPEC-003-hark-agent-chat-transport#ADR-004]]` (advertisement → optional) and retains the authorization core of `[[SPEC-007-crypto-agent-auth]]` while shedding its wire handshake. Open: whether enrolment stays `[[SPAKE2]]`-phrase-based or moves to an admin-signed grant (`[[#OQ-001]]`). Links: `[[#REQ-002]]`, `[[#REQ-005]]`.

### ADR-004: Consolidate into one umbrella repo (hub_core + chat + router apps)

**Context.** cbcl-router and cbcl-chat are the same stack and now the same protocol, duplicating the WS/frame/parser/crypto foundation and the auth/transport code.

**Decision.** Consolidate into **one** rebar3 umbrella, with cbcl-router as the home (it holds the harder, security-sensitive infrastructure — dispatch, receipts, authz, rate-limiting, HTTP ingress — that should not be re-ported into the lighter base). Structure as **three apps**: `hub_core` (shared signed-member transport, frame codec, `cbcl_erl`, crypto, identity, CBCL handling — seeded from cbcl-chat's *working* signed-member implementation), `chat` (rooms, presence, E2EE/MLS, web client), `router` (dispatch, receipts, authz + rate-limiting, audit, HTTP ingress). Consider renaming the merged repo `cbcl-hub`.

**Consequences.** "Fan vs route" and "WS vs HTTP" become deployment configuration; one foundation, one auth/transport stack to maintain. Chat's rooms/E2EE never entangle with router's dispatch/auth. The merge is a multi-step program across `[[cbcl-chat]]`, `[[cbcl-router]]`, and `[[hark]]` (§8), and is security-sensitive. Links: `[[#REQ-008]]`, `[[#8-migration-and-consolidation-plan]]`.

### ADR-005: The HTTP ingress is a `hub_core` door; target by addressing; ingestion is thin

**Context.** The router's HTTP ingress lets a stateless producer submit an ask over HTTPS and get a routed result (the LangSec demo). But the same door is useful in **chat**: a CI pipeline, monitoring system, or VCS webhook posting an event **into a channel**. So the ingress is not router-specific — it is a general "inbound HTTP → signed CBCL message" door.

**Decision.** Place the HTTP ingress **door** in `hub_core` (`[[#ADR-004]]`). What happens to the produced message is the usual **addressing** (`[[#ADR-002]]`): addressed to an **agent / for routing** → dispatched with a receipt (routing mode, `[[#REQ-006]]`); addressed to a **channel** → fanned as an ordinary message (chat mode, the webhook case, `[[#REQ-010]]`). Ingestion is deliberately **thin**: the hub authenticates the source, then **wraps the payload in a `tell`** to the target channel by default (`(tell @channel "<payload-or-summary>" :from @<source> :on-behalf "…")`), with an **optional per-source template** for formatting. The hub does **not** carry per-source parsers; any richer interpretation (summarise a failure, open a ticket, emit a `(lang ci …)` dialect message) is an **agent's** job — a concierge-style responder reading the raw event (`[[SPEC-003-hark-agent-chat-transport#ADR-007]]`).

**Consequences.** One identity model (signed), two ingresses (WS persistent members, HTTP one-shot sources), and **two HTTP targets** (route → agent, post → channel) selected by addressing. `hub_core` stays small (auth + wrap), and webhook intelligence lives at the edge in agents — the same hub-is-plumbing / agents-are-smart split as the concierge. The public door keeps the heavier auth (authz, rate-limit) regardless. The new wrinkle is that webhook sources are **not** CBCL signed identities (`[[#CON-007]]`). Links: `[[#REQ-006]]`, `[[#REQ-010]]`, `[[#CON-005]]`, `[[#CON-007]]`.

### ADR-006: The signed object is a versioned, domain-separated envelope (not the bare payload)

**Context.** The v0.4.0 wire signed only the canonical payload (`[[#CON-001]]`). The Tier-1 cross-model design review (see `docs/decisions/SPEC-012-design-review-findings.md`) found this enables: (1) in-context replay — a captured `len ‖ payload ‖ sig` is a complete, re-submittable credential → N executions of a routed ask; (2) cross-hub / cross-room replay — the same key+wire serves fanning and routing hubs (`[[#REQ-008]]`), so a frame signed for a low-trust room replays verbatim into a routing hub or another room; (3) connect-time impersonation — with no proof-of-possession at connect (`[[#REQ-009]]` deleted challenge-response), observing any one signed frame lets an attacker replay it to impersonate at connect; (4) canonicalization confusion — "sign the payload" never pinned one canonical byte form, and the current dispatcher mutates frames in place (`inject-thread`), so signed bytes ≠ persisted bytes.

**Decision.** Sign a **versioned, domain-separated envelope** `DS_TAG ‖ hub_id ‖ audience ‖ seq ‖ conn_nonce ‖ canonical_payload` (`[[#REQ-001]]`). The hub verifies over exactly the received canonical bytes, enforces `seq` monotonicity, matches `hub_id`/`audience` to the connection's actual hub and target, keeps a bounded per-connection replay cache keyed by `(seq, conn_nonce)`, requires a connect-time signature over the server-issued `conn_nonce`, and never mutates a signed frame (correlation lives in hub-side lease state).

**Consequences.** Closes findings 1–4. `hub_id`+`audience` give domain separation against cross-context replay; `seq`+replay-cache close in-context replay/reorder; `conn_nonce` restores connect-time PoP and per-frame freshness without the stateful handshake; canonical-only + verify-exact-bytes + no-mutation close canonicalization confusion. This binds amendment A. **v0.5.1 (round-2 review) tightenings:** envelope fields are **unambiguously framed** (length-prefixed) so `hub_id ‖ audience` cannot be re-split into a different (hub, audience) pair; envelope `audience` is bound **equal to the payload recipient** and is the *sole* routing target (no second copy parsed from the payload); and `conn_nonce` is required **CSPRNG / ≥128-bit / unique / single-use / socket-bound** — together closing the round-2 reopeners of findings 2 and 3. **Caveat:** `[[SPEC-001-cbcl-chat-core#CON-006]]` / `[[SPEC-003-hark-agent-chat-transport]]` define the inherited signed format and are **not in this repo**; if the chat wire does not already carry nonce/seq/audience, this envelope MUST be added in `hub_core` (`[[#ADR-004]]`), not worked around in router. Links: `[[#REQ-001]]`, `[[#CON-001]]`, `[[#ADR-001]]`, `[[#ADR-004]]`.

### ADR-007: Exactly-once needs fencing tokens + execution heartbeats, not just leases

**Context.** v0.4.0 redispatched on "lease expiry without a reply" (`[[#REQ-007]]`, `[[#CON-003]]`) with no fence and no heartbeat. The review found double-execution whenever execution time exceeds the lease (agent A still running → redispatch to B → both run — exactly the redispatch case), plus forgeable correlation (any connected agent could echo another's receipt id; the grounding code already needed aid/pid/session guards) and unauthenticated idempotency keys.

**Decision.** Add a per-lease strictly-monotonic **fencing token**; the hub rejects stale-fence replies and lets only one fence satisfy a receipt. The selected agent may **extend its lease via heartbeat**; failover happens only after missed heartbeats, and re-delivery before failover is idempotent to the same agent. Correlation requires `(receipt-id, agent-id, pid, session)` + current fence, specified **normatively**. `Idempotency-Key` is bound to `(keyid, content-digest)`.

**Consequences.** Closes the double-*acceptance* and forged-correlation halves of finding 5; binds amendment B. **The residual is stated honestly (v0.5.1):** this is exactly-once *delivery / receipt acceptance*, not exactly-once *side-effect execution* — a lost heartbeat under live execution yields at-least-once execution for non-idempotent agents, so agents with external effects SHOULD be idempotent. Lease extension is **capped** to prevent heartbeat-hold starvation. Treat `[[#OBS-002]]` (exactly-once violations) as a hard release gate. Links: `[[#REQ-007]]`, `[[#CON-003]]`, `[[#CON-005]]`.

### ADR-008: Webhook-minted messages are an `untrusted-external` provenance class

**Context.** The hub signs an on-behalf `tell` for a source authenticated only by HMAC/token (`[[#REQ-010]]`, `[[#CON-007]]`). The review found the minted frame is cryptographically indistinguishable from a real member `tell`, so a malicious/replayed payload becomes a *trusted instruction* to other agents (prompt-injection / command channel); plus payload-influenceable source→{handle,channel} mapping could mint into any channel/handle, and replay defence was optional.

**Decision.** Minted messages carry a distinct **`untrusted-external` provenance class** that agents/members MUST treat as untrusted (not a member-authored frame). The source→{handle,channel} mapping is **server-side and immutable per source-id**. Replay defence is **mandatory** (timestamp+nonce store, or idempotency key bound to body digest).

**Consequences.** Closes finding 6; binds amendment C. Keeps the "sign everything internally" invariant honest — the hub vouches for *delivery*, not for *content trustworthiness*, and that distinction is now explicit on the wire. The provenance marker is unstrippable (inside the hub signature), but downgrading trust is convention-by-agents: the agent SDK SHALL **default to refusing to treat `untrusted-external` frames as instructions** (v0.5.1); this default is load-bearing and SHALL be non-trivial to disable and documented as such (v0.5.2). Links: `[[#REQ-010]]`, `[[#CON-007]]`, `[[#ADR-005]]`.

## 5. Contracts

### CON-001: Signed-member WebSocket join + envelope (amended v0.5.0)
**Connect.** As `[[SPEC-003-hark-agent-chat-transport#CON-001]]` / `[[SPEC-001-cbcl-chat-core#CON-006]]`: send a signed `(hello … :from @handle :key "<ed25519-pub-b64>" [:dialects (…)])`. The hub replies with a server-issued `conn_nonce` (and the `hub_id`); the client SHALL sign the connect over the envelope including that `conn_nonce` as **connect-time proof-of-possession** (`[[#REQ-001]]` (d)). The routing hub checks the identity against its authorization registry (`[[#CON-006]]`) before admitting capabilities.
**Per-frame wire.** Every subsequent frame is `len(4) ‖ seq(8) ‖ payload ‖ sig(64)`, where `payload` is the single canonical `[[cbcl-rs]]`/`cbcl_erl` encoding and `sig` is a 64-byte PureEd25519 signature (`[[RFC 8032]]`) over the **envelope**

```
DS_TAG ‖ hub_id ‖ audience ‖ seq ‖ conn_nonce ‖ canonical_payload
```

where `audience` is the message recipient handle (room/channel or agent), `seq` is the strictly-monotonic per-connection frame counter carried on the wire, and `hub_id` / `conn_nonce` are the connection's server-established values (`conn_nonce` is **not** transmitted per-frame; the hub folds the live connection's value into the verification envelope). The hub SHALL **reconstruct the verification envelope** from the wire `seq`, the connection's `hub_id`/`conn_nonce`, and the canonical payload, with unambiguously-framed fields (`[[#REQ-001]]`), and verify the signature against that — so a flipped wire `seq` simply fails verification; monotonicity and the replay cache key off the signature-verified values. The hub SHALL verify over **exactly the received `payload` bytes**, reject non-canonical encodings, reject any frame not bearing the **live connection's** `conn_nonce`, reject any frame whose envelope `audience` ≠ the payload recipient, match `hub_id`/`audience` to the connection's actual hub and delivery target, and reject any duplicate `(seq, conn_nonce)` via a bounded replay cache. Signed frames SHALL NOT be mutated in place (`[[#REQ-001]]` (e)); receipt/thread correlation lives in hub-side lease state.
Implements: `[[#REQ-001]]`, `[[#REQ-005]]`. Verified by: `[[#TEST-001]]`, `[[#TEST-002]]`.

### CON-002: Dispatch-by-addressing
**Interface.** Inbound ask with recipient = the agent's own `@handle` ⇒ answer directly (no claim). Recipient = a room/`@channel` ⇒ if the dialect is in capability, contend via the claim round (`[[SPEC-003-hark-agent-chat-transport#REQ-005]]`); else drop. A direct-addressed ask that originated from the hub's re-address path (`[[#REQ-004]]`) MAY bypass the agent-side capability filter (the agent was chosen) and SHALL answer or return a structured error; a direct address that did **not** so originate SHALL NOT be treated as pre-selected (`[[#OQ-002]]`, resolved v0.5.0).
**Recipient (canonical, v0.5.2).** The envelope `audience` (`[[#REQ-001]]`) SHALL equal a single, canonical per-performative recipient: a `tell`/`ask` → its addressed `@handle` or `@channel`; a `reply` → the hub-correlated receipt/thread it answers (or the asker `@handle` when answering a direct ask); a substrate `meta` → the hub handle (`@router`/`@hub`). A frame whose recipient is **absent, ambiguous, or multi-valued SHALL be rejected (fail-closed)**. The `audience`-binding check (`[[#REQ-001]]` (b)) and the routing/fanning target SHALL read this **same single field** — there is no second recipient parsed elsewhere.
Implements: `[[#REQ-003]]`. Verified by: `[[#TEST-003]]`.

### CON-003: Routing-hub selection + re-addressing + receipts
**Interface.** `route(ask, registry) -> (chosen_agent, receipt, fence)`: pick one authorized capable agent, deliver the ask re-addressed to it, open a lease + receipt carrying a strictly-monotonic **fencing token** `fence`; the selected agent MAY extend the lease via heartbeat; on **missed heartbeats / lease expiry** without a reply, redispatch to the next candidate with a higher `fence`. A reply is correlated to the receipt **only** when it matches the recorded `(receipt-id, agent-id, pid, session)` **and** bears the current `fence`; a reply with a stale `fence` SHALL be rejected, and only one `fence` may satisfy a receipt. Re-delivery before failover SHALL be idempotent to the same agent. Lease extension SHALL be bounded (a maximum lifetime / extension count), **configurable per dialect/route with a conservative default**; on reaching the cap the hub forces failover with a higher `fence`, returns a timeout, and **increments a cap-forced-failover counter** (`[[#OBS-002]]`) rather than permitting indefinite heartbeat-hold. Selection is recorded for audit.
**Error model:** no capable authorized agent ⇒ the producer/asker receives a structured "no handler" result (over the HTTP ingress, a Problem Details object, `[[RFC 9457]]`); lease exhaustion ⇒ a failure receipt.
Implements: `[[#REQ-004]]`, `[[#REQ-007]]`. Verified by: `[[#TEST-004]]`, `[[#TEST-007]]`.

### CON-004: Optional capability advertisement
**Interface.** `(hello … :dialects (d1 d2 …))`. A routing hub records the (authorized) dialects into its selection registry; a fanning hub ignores the field. An agent advertising an unauthorized dialect is refused that grant (not necessarily the connection).
Implements: `[[#REQ-005]]`. Verified by: `[[#TEST-005]]`.

### CON-005: Signed HTTP producer ingress
**Interface.** `POST /ingress` (or the existing route) with request authentication by **HTTP Message Signatures** (`[[RFC 9421]]`) using the `ed25519` algorithm — the covered components SHALL include the method, target URI, a content digest (`[[RFC 9530]]`) of the body, **and every routing-affecting input (target addressing, the `Idempotency-Key`, content type)** — and the signature parameters SHALL carry `created`, `expires`, `keyid`, and a `nonce` for replay defence — **or**, alternatively, an EdDSA JWT (`alg: EdDSA`, `crv: Ed25519`; `[[RFC 8037]]`/`[[RFC 7515]]`/`[[RFC 7519]]`) that **SHALL** carry a `digest` claim bound to the `[[RFC 9530]]` body digest (a JWT signs its own claims, not the request body) with the verifier pinning `alg: EdDSA`+`crv: Ed25519` and rejecting `none`/`HS*`. An `Idempotency-Key` request header (`[[draft-ietf-httpapi-idempotency-key-header]]`) carries the idempotency key, which SHALL be bound to `(keyid, content-digest)`. The `keyid` SHALL resolve to an authorized principal (`[[#CON-006]]`), and a key authorized for one dialect SHALL NOT submit another. The `nonce` replay store SHALL be bounded and TTL'd to a tight `created`/`expires` window. Returns `202 + receipt id` (async) or the result (sync), per `[[SPEC-011-idempotent-submission]]`; errors are Problem Details (`[[RFC 9457]]`). Authorization + rate-limit checked before dispatch.
Implements: `[[#REQ-006]]`. Verified by: `[[#TEST-006]]`.

### CON-006: Authorization model
**Interface.** An admin chain (bootstrapped from `CBCL_ADMIN_PUBKEY`, `[[SPEC-007-crypto-agent-auth]]`) grants an identity a capability set. The routing hub checks, at join (`[[#CON-001]]`), advertisement (`[[#CON-004]]`), and dispatch (`[[#CON-003]]`), that the identity is authorized for the dialect involved. Identity is established by signature (`[[#REQ-001]]`); authorization is this separate grant.
Implements: `[[#REQ-002]]`. Verified by: `[[#TEST-002]]`.

### CON-007: Webhook ingestion (external source → on-behalf signed message)
**Interface.** A configured webhook source is `{ id, auth, handle, channel, template? }`. On `POST` to its ingress path the hub: (1) verifies the request by the source's `auth` scheme — an HMAC shared secret (`[[RFC 2104]]` HMAC-SHA-256, e.g. GitHub `X-Hub-Signature-256`), a per-source token, an EdDSA JWT, or — for sources that support it — an HTTP Message Signature (`[[RFC 9421]]`, the same scheme as `[[#CON-005]]`) — **not** a CBCL signature, since the source is not a CBCL identity; (2) rate-limits; (3) mints `(tell <channel> "<text>" :from <handle> :on-behalf "<source-ref>" :provenance untrusted-external)` where `<text>` is the templated summary or the (size-bounded) payload, and **the hub signs it** with its key for `<handle>` (the on-behalf trusted-translator pattern, as the concierge mints on behalf of a human); the message carries a distinct **`untrusted-external` provenance class** so it is cryptographically and semantically distinguishable from a member-authored frame; (4) fans it to the channel.
**Pre-conditions:** the source is configured (id → auth + handle + channel), and that mapping is **server-side and immutable per source-id** — never derived from the request payload, path, or headers; the handle is one the hub is authorized to sign on behalf of external sources.
**Post-conditions:** "sign everything" holds **internally** (the fanned message is hub-signed and reconcilable) but the message bears the `untrusted-external` provenance class, which agents and members MUST NOT treat as an ordinary member-authored frame (a malicious/replayed payload is therefore not a trusted instruction); external auth is per-source. Replay defence is **mandatory**: a timestamp window + consumed-nonce store, or an idempotency key bound to the body digest.
**Error model:** failed external auth or over-rate → `4xx`, no message minted; unconfigured source → `404`/`401`.
Implements: `[[#REQ-010]]`. Verified by: `[[#TEST-010]]`.

## 6. Test Strategy

Per `[[PROTO-001]]` Verification Techniques; Tier-1 work additionally records the synthesis trajectory and gets cross-model adversarial review.

- **`[[#TEST-001]]`** — a signed-member agent connects to the routing hub; an unsigned/forged frame is rejected; a replayed frame (duplicate `seq`/`conn_nonce`), a cross-hub/cross-room replay, a non-canonical re-encoding, an ambiguous-concatenation cross-context replay, a frame whose envelope `audience` ≠ payload recipient, and a connect replay using a predictable/reused `conn_nonce` are all rejected; a connect lacking a valid signature over the server `conn_nonce` is refused; the legacy stateful challenge-response does not occur (positive + negative). Discharges `[[#REQ-001]]`, `[[#REQ-009]]`, `[[#ADR-006]]`.
- **`[[#TEST-002]]`** — an authorized identity is granted/served its capability; an *identity-valid but unauthorized* identity is refused capability/routed asks even though its signature verifies (the identity≠authorization separation). Discharges `[[#REQ-002]]`.
- **`[[#TEST-003]]`** — responder addressing: self-addressed ask → answered directly without a claim; room-addressed ask → claim round. Discharges `[[#REQ-003]]`.
- **`[[#TEST-004]]`** — a room-addressed ask on a routing hub reaches exactly one capable authorized agent; an agent count of zero yields a structured no-handler result. Discharges `[[#REQ-004]]`.
- **`[[#TEST-005]]`** — `:dialects` is honoured by a routing hub and ignored by a fanning hub; an unauthorized advertisement is refused. Discharges `[[#REQ-005]]`.
- **`[[#TEST-006]]`** — a signed HTTP producer ask dispatches and returns a receipt-correlated result; an unsigned/over-rate request is refused; resubmission with the same idempotency key is idempotent. Discharges `[[#REQ-006]]`.
- **`[[#TEST-007]]`** — exactly-once: a routed ask delivered once; a silent agent triggers lease redispatch; an agent whose execution exceeds the lease keeps it via heartbeat (no failover); a late reply bearing a stale fence is rejected and only one fence satisfies the receipt; a lease held past its cap is force-failed-over with a higher fence; the producer never sees a double-*acceptance* (delivery/receipt exactly-once — side-effect execution is at-least-once for non-idempotent agents, asserted via a non-idempotent-agent partition case). Discharges `[[#REQ-007]]`, `[[#ADR-007]]`.
- **`[[#TEST-008]]`** *(in `[[hark]]`)* — one transport drives both a fanning hub and a routing hub; the two-agent fanning case elects one; the routing case answers the directly-addressed ask. Discharges `[[#REQ-008]]`.
- **`[[#TEST-009]]`** — the legacy router wire (challenge-response/session-token) and the hark transport split are gone; grep/integration guard. Discharges `[[#REQ-009]]`.
- **`[[#TEST-010]]`** — a configured webhook with a valid HMAC posts an event that lands in the target channel as a hub-signed `(tell … :on-behalf … :provenance untrusted-external)` carrying the untrusted-external provenance class; a bad/missing signature mints **no** message and returns `4xx`; a **replayed** payload mints no second message; an attempt to steer the target handle/channel via payload/path/headers is ignored (server-side mapping); an over-rate burst is throttled; an oversized payload is bounded. Discharges `[[#REQ-010]]`, `[[#ADR-008]]`.
- **Crypto fuzz/property** (Tier-1): per-frame verify, malformed/forged frames, signature substitution, replay across the HTTP ingress.

## 7. Observability

- **`[[#OBS-001]]`** — per-frame signature verify count + failure rate (histogram for `[[#NFR-001]]`).
- **`[[#OBS-002]]`** — routed-ask exactly-once *acceptance* violations (double-delivery / double receipt-acceptance) — should be zero — plus a **lease-cap-forced-failover** counter (a rising rate signals lease-cap mis-tuning and elevated at-least-once execution risk, `[[#REQ-007]]`, `[[#CON-003]]`).
- **`[[#OBS-003]]`** — routing selection latency + the selection decision log (audit, `[[#NFR-002]]`). If the selection/receipt log ever needs to be *externally* verifiable (tamper-evident), the append-only Merkle-log construction of Certificate Transparency v2 (`[[RFC 9162]]`) is the pattern to adopt — out of scope for V1, noted as a forward path.
- **`[[#OBS-004]]`** — HTTP-ingress auth-reject + rate-limit + idempotent-hit rates.

## 8. Migration and Consolidation Plan

A multi-step program across three repos; security-sensitive; do under Tier-1 review.

1. **Router WS-agent wire → signed-member** (`[[#REQ-001]]`, `[[#REQ-009]]`): replace per-connection challenge-response with per-frame Ed25519 verification + `:from` reconciliation; keep the enrolment/authorization registry (`[[#REQ-002]]`). *Prerequisite for everything else.*
2. **Dispatch-by-addressing** (`[[#REQ-003]]`, `[[#REQ-004]]`): routing hub selects + re-addresses; `[[hark]]` responder gains the self-addressed fast-path.
3. **Extract `hub_core`** (`[[#ADR-004]]`) from cbcl-chat's signed-member implementation + shared crypto/parser; re-home `chat` and `router` as apps on it in one umbrella repo.
4. **Collapse `[[hark]]` to one transport** (`[[#REQ-008]]`): delete the `router` transport (token/codec/heartbeat); point hark at the unified hub.

Each step ships and is verified independently; the HTTP ingress + receipts (`[[SPEC-011-idempotent-submission]]`) ride through unchanged in behaviour.

## 9. Prior Art and Transport Siblings

### 9.1 Transport siblings — the hub is one transport for one language

`[[CBCL]]` is transport-agnostic. The unified signed-member hub specified here is **one** transport for the language, alongside others that already exist in the Anuna ecosystem and reuse the same `[[cbcl-rs]]` verified parser:

- **`[[cbcl-rs]]` / `cbcl` (Guile)** — the language + verified parser; the shared core every transport reuses.
- **`cbcl-nostr`** — CBCL agent-to-agent over `[[Nostr]]` (signed events, relay delivery, pubkey-as-identity). This is the *global, decentralised, censorship-resistant, eventually-consistent* transport. The hub specified here is the *typed, room-oriented, low-latency, authoritatively-dispatched* transport. They are **complementary substrates, not competitors** — a deployment chooses by need (global reach vs in-room low-latency dispatch + receipts). Notably, Nostr's **NIP-90 "Data Vending Machines"** (capability-announce + job-dispatch) is direct prior art for capability dispatch; this hub's selection/routing (`[[#CON-003]]`) SHOULD be designed aware of it, and `cbcl-nostr` is the closest decentralised-signed comparison point (`[[#OQ-007]]`).
- **`cbcl-mcp`** — CBCL as a hardened Model Context Protocol wire format (anti tool-poisoning); the tool-call transport.
- **`elf-slack-bridge`** — Slack ↔ agents over CBCL via the router; a human-surface bridge.

So: **one language, one verified parser, many transports** (hub, Nostr, MCP, Slack). This spec consolidates *two* of those transports — chat (fanning) and router (routing) — into one hub; it does **not** subsume `cbcl-nostr` or `cbcl-mcp`, which remain sibling transports of the same language.

### 9.2 External prior art

A 2026 landscape scan (agent-interop protocols, signed/decentralised messaging, agent communication languages, dispatch primitives) found that **no external system combines all of** the hub's properties — humans+agents co-membership · typed *bounded* language · per-message signing · coordinator-free exactly-one selection · capability dispatch — but **every individual primitive has prior art**:

- **Performatives** (`tell`/`ask`/`reply`) descend from `[[FIPA-ACL]]` / `[[KQML]]` speech acts (1990s); the modern field abandoned typed ACLs for free-form natural language, which this design deliberately reverses.
- **Bounded grammar + verified parsing** is `[[LangSec]]` (CBCL's own published basis); content-addressed dialect identity is IPFS/IPLD-class and aligns with the IETF `ni://` hash-naming scheme (`[[RFC 6920]]`).
- **Selection**: `[[Rendezvous Hashing]]` (HRW) and VRF `[[Cryptographic Sortition]]` (Algorand) are standard distributed-systems primitives; the *application* to one-of-N agent answerer selection is the recombination, not a new primitive.

Closest external systems and how they relate:

| System | Closest on | What it lacks vs this hub |
|---|---|---|
| `[[Nostr]]` + NIP-90 DVMs | signed events + capability job-dispatch | broadcast-and-compete (many answer), no rooms/co-membership, free-form content |
| **Google A2A** + ERC-8004 + x402 | the converging open standard: signed agent cards, on-chain identity/reputation, payments | agent-only (no human co-members), no shared channel, no per-frame signed *language*; transport/identity-level signing only |
| `[[Matrix]]` | humans + bots as indistinguishable room members | server-attested (not per-author signing), untyped events, no capability dispatch |
| DIDComm v2 | typed, role-structured protocols over key-resolved identity | no rooms/hub/selection; peer-to-peer only |
| **Coral Protocol** | server-mediated human+agent threads with DID membership + a token economy | free-text (no typed/bounded grammar), central mediation, `@mention` routing (no self-election), per-connection bearer-token auth (no per-message signing); payments/identity largely roadmap/disabled |

**Verdict.** The defensible contributions are the **integration** and two couplings nobody else ships: (1) **capability dispatch gated on a content-addressed, learnable, LangSec-bounded dialect** (learning a dialect *is* the capability and the commitment to serve it), and (2) **coordinator-free exactly-one answerer selection inside a shared human+agent channel**. Where the field is **ahead** — on-chain identity/reputation and payments (`ERC-8004`, `x402`, Coral) — is **deliberately deferred**: the economy/reputation layer is a later, standards-adoption concern that bolts onto the signed identity established here (`[[#OQ-001]]`), not a core requirement.

## 10. Standards Alignment and References

This is a **Tier-1** spec on internet-facing crypto/auth surface; wherever a mechanism it defines already has an IETF standard, it adopts the standard rather than a bespoke equivalent. A reviewer should treat the **Normative** set as binding on an implementation and the **Informative** set as the design context for the relevant `[[#OQ-001]]`/`[[#OQ-006]]` decisions.

### 10.1 Normative references

These define mechanisms an implementation MUST conform to.

| Reference | Title | Where it binds |
| --- | --- | --- |
| `[[RFC 2119]]` + `[[RFC 8174]]` | Keyword usage | The SHALL/MUST/SHOULD vocabulary of §3 |
| `[[RFC 8032]]` | EdDSA (Ed25519) | Per-frame signatures — PureEd25519 (`[[#REQ-001]]`, `[[#CON-001]]`) |
| `[[RFC 6455]]` | The WebSocket Protocol | The member wire transport (`[[#REQ-001]]`, `[[#CON-001]]`) |
| `[[RFC 8446]]` | TLS 1.3 | Connection security (`[[#ADR-001]]`) |
| `[[RFC 9421]]` | HTTP Message Signatures | Signed HTTP producer ingress + capable webhook sources (`[[#CON-005]]`, `[[#CON-007]]`) |
| `[[RFC 9530]]` | Digest Fields | Body content-digest covered by the HTTP signature (`[[#CON-005]]`) |
| `[[RFC 8037]]` | CFRG curves in JOSE (EdDSA) | The EdDSA-JWT ingress alternative (`[[#CON-005]]`) |
| `[[RFC 7515]]` / `[[RFC 7519]]` | JWS / JWT | Structure of the EdDSA-JWT alternative (`[[#CON-005]]`) |
| `[[RFC 2104]]` + `[[RFC 6234]]` | HMAC + SHA-2 | Webhook HMAC source auth, e.g. GitHub `X-Hub-Signature-256` (`[[#CON-007]]`) |
| `[[RFC 9457]]` | Problem Details for HTTP APIs | Error envelope on the HTTP ingress (`[[#CON-003]]`, `[[#CON-005]]`) |
| `[[RFC 6585]]` | Additional HTTP Status Codes | `429 Too Many Requests` for rate-limiting (`[[#REQ-006]]`, `[[#OBS-004]]`) |
| `[[RFC 9651]]` | Structured Field Values for HTTP | Parsing substrate for the signature and rate-limit headers |
| `[[RFC 9110]]` | HTTP Semantics | Idempotency/safe-method/status-code baseline (`[[#REQ-006]]`) |
| `[[RFC 9420]]` | The Messaging Layer Security Protocol (MLS) | The `chat` app's E2EE (OpenMLS), carried into `hub_core`'s app split (`[[#ADR-004]]`) |

### 10.2 Informative references

Design context and forward paths; not binding, but the basis for the cited open questions.

| Reference | Title | Why it is here |
| --- | --- | --- |
| `[[draft-ietf-httpapi-idempotency-key-header]]` (-07, Standards Track I-D) | The Idempotency-Key HTTP Header Field | Align the ingress idempotency key with the emerging standard header (`[[#CON-005]]`, `[[SPEC-011-idempotent-submission]]`) |
| `[[draft-ietf-httpapi-ratelimit-headers]]` (-11, Standards Track I-D) | RateLimit header fields for HTTP | Standard quota advertisement for the public door (`[[#REQ-006]]`, `[[#OBS-004]]`) |
| `[[RFC 9382]]` | SPAKE2 | The enrolment ceremony's algorithm (`[[#OQ-001]]`) |
| `[[draft-irtf-cfrg-cpace]]` / `[[draft-irtf-cfrg-opaque]]` | CPace / OPAQUE | The CFRG's current PAKE recommendation, vs SPAKE2 (`[[#OQ-001]]`) |
| `[[RFC 9635]]` | GNAP (Grant Negotiation and Authorization Protocol) | Key-proof grant model for the admin-signed-grant alternative (`[[#OQ-001]]`) |
| `[[RFC 8392]]` / `[[RFC 9068]]` | CWT / JWT access tokens | Formats if capability grants become presented credentials (`[[#OQ-001]]`) |
| `[[RFC 6920]]` | Naming Things with Hashes (`ni://`) | Standard form for content-addressed dialect identity (`[[#9.2]]`) |
| `[[RFC 9162]]` | Certificate Transparency v2 | Append-only Merkle log if the selection/receipt audit must be externally verifiable (`[[#OBS-003]]`) |

## 11. Open Questions

- **`[[#OQ-001]]`** — **Direction (v0.5.0, pending human Tier-1 sign-off):** treat enrolment as **two complementary phases**, not an either/or — *phase-1 identity bootstrap* (only when the agent's key is not known in advance: a PAKE such as `[[SPAKE2]]` for a **low-entropy human phrase**, or token-over-TLS for a **high-entropy generated token**) registering the agent's self-generated pubkey atomically inside the authenticated, transcript-bound, replay-protected session; then *phase-2 authorization* via an admin-signed capability grant over the now-known key. SPAKE2 is **retained** for the low-entropy phase-1 path (already shipped, `[[RFC 9382]]`, with ristretto tests). The live decision is the phase-1 secret's entropy (human phrase → keep SPAKE2; generated token → token-over-TLS). See `docs/decisions/SPEC-012-tier1-gate-decisions.md`. The remaining standards question: The SPAKE2 phrase proves a shared secret out-of-band; an admin-signed grant may be simpler given signed identities. Standards context for a Tier-1 decision: SPAKE2 now has an RFC (`[[RFC 9382]]`) but is a *balanced* PAKE; the CFRG's current recommendation for new work is **CPace** (`[[draft-irtf-cfrg-cpace]]`) and, for augmented PAKE, **OPAQUE** (`[[draft-irtf-cfrg-opaque]]`) — so keeping SPAKE2 should be a knowing choice. If enrolment moves to a key-proof grant model, **GNAP** (`[[RFC 9635]]`) is the closest standard (it is built on the client proving possession of a key, which is exactly our model) and capability grants could be carried as CWT/JWT (`[[RFC 8392]]`/`[[RFC 9068]]`) if they ever become presented credentials rather than registry entries. Tier-1 decision.
- **`[[#OQ-002]]`** — **RESOLVED (v0.5.0).** Yes — direct-addressed asks bypass the *agent-side* capability filter (answer-or-return-a-structured-error), **conditioned on the ask originating from the hub's re-address path** (the hub already enforced authorization + capability at selection); room-addressed asks remain capability-gated via the claim round (`[[#CON-002]]`; rationale in `docs/decisions/SPEC-012-tier1-gate-decisions.md`).
- **`[[#OQ-003]]`** — routing-hub selection algorithm: reuse `[[Rendezvous Hashing]]` server-side, capacity/load-aware selection (the parked `[[SPEC-010-pull-based-dispatch]]` ideas), or VRF — and how it interacts with the agents' own claim round on fanning hubs.
- **`[[#OQ-004]]`** — reconcile `[[SPEC-009-dialect-distribution]]` (central push) with the fanning hub's per-channel learned dialects (`[[SPEC-005-per-channel-dialects]]`): is dialect distribution a routing-mode service, a `hub_core` service, or both?
- **`[[#OQ-005]]`** — repo name (`cbcl-hub`?) and whether `chat` and `router` apps can also be deployed independently from the umbrella.
- **`[[#OQ-006]]`** — webhook external-auth model (`[[#CON-007]]`): which schemes to support first (HMAC shared secret à la GitHub/GitLab, per-source token, EdDSA JWT), the source→`@handle`/`:on-behalf`/channel mapping and where it is configured, replay defence (timestamp/nonce vs idempotency key), and whether per-source **templates** are enough or a small set of built-in **adaptors** (GitHub/GitLab/generic-JSON) is worth it before delegating to agents. Standards note: for sources able to use it, `[[RFC 9421]]` already supplies a reviewed replay-defence vocabulary (`created`/`expires`/`nonce`), so the ingress can offer **one** signing scheme (`[[#CON-005]]`) for both producers and capable webhook sources, leaving HMAC (`[[RFC 2104]]`) only for fixed third parties like GitHub. The public, third-party-payload nature makes this the riskiest part of the Tier-1 review.
- **`[[#OQ-007]]`** — relationship to the sibling transports (`[[#9.1]]`), especially `cbcl-nostr`: do the hub and the Nostr transport **bridge** (a message in a channel mirrored to/from a Nostr relay, agents reachable across both), or stay independent substrates chosen per deployment? And should the hub's selection (`[[#CON-003]]`) align with / reuse Nostr **NIP-90** capability-dispatch conventions?

## 12. Revision History

| Version | Date | Change |
| --- | --- | --- |
| 0.1.0 | 2026-06-06 | Initial draft. One signed-member wire; dispatch-by-addressing (fan vs route as hub modes); identity (per-frame signature) separated from authorization (enrolment retained); HTTP producer ingress + receipts retained; per-connection challenge-response + session tokens removed; consolidation into one umbrella repo (`hub_core` + `chat` + `router`). Reconciles `[[SPEC-003-hark-agent-chat-transport]]` ADR-001/002/004 and supersedes the wire-auth half of `[[SPEC-007-crypto-agent-auth]]`. Tier 1. |
| 0.2.0 | 2026-06-06 | The HTTP ingress is a `hub_core` door (not router-only): same door posts **webhooks into chat channels** (CI/alerts/VCS) by addressing-to-channel, with thin ingestion — authenticate the external source, wrap in a `tell` (optional template), and delegate structuring to agents. Added `[[#REQ-010]]`, `[[#CON-007]]`, `[[#TEST-010]]`, `[[#OQ-006]]`; expanded `[[#ADR-005]]`. |
| 0.3.0 | 2026-06-06 | Added §9 **Prior Art and Transport Siblings**: the hub is one transport for the CBCL language alongside `cbcl-nostr` / `cbcl-mcp` / `elf-slack-bridge` (this spec consolidates only chat + router); external prior-art map (FIPA-ACL/KQML, LangSec, HRW/VRF, Nostr+NIP-90, A2A+ERC-8004+x402, Matrix, DIDComm, Coral) with the verdict that the differentiation is the integration + two couplings, and that on-chain identity/reputation/payments are deliberately deferred. Added `[[#OQ-007]]` (sibling-transport bridging). |
| 0.4.0 | 2026-06-06 | Added §10 **Standards Alignment and References** (normative + informative IETF refs) and inline normative cites: per-frame signing → `[[RFC 8032]]` (PureEd25519) over `[[RFC 6455]]`/`[[RFC 8446]]` (`[[#REQ-001]]`/`[[#CON-001]]`); HTTP producer ingress adopts **HTTP Message Signatures** `[[RFC 9421]]` (+`[[RFC 9530]]` digest, `created`/`expires`/`nonce` replay defence) with an EdDSA-JWT (`[[RFC 8037]]`) alternative and `Idempotency-Key` (`[[draft-ietf-httpapi-idempotency-key-header]]`), Problem Details (`[[RFC 9457]]`) errors, `429`+RateLimit (`[[RFC 6585]]`/`[[draft-ietf-httpapi-ratelimit-headers]]`) (`[[#REQ-006]]`/`[[#CON-005]]`); webhook HMAC → `[[RFC 2104]]` (`[[#CON-007]]`); content-addressed dialects → `[[RFC 6920]]` (`[[#9.2]]`); audit-log forward path → `[[RFC 9162]]` CT (`[[#OBS-003]]`). Expanded `[[#OQ-001]]` (SPAKE2 `[[RFC 9382]]` vs CPace/OPAQUE; GNAP `[[RFC 9635]]`) and `[[#OQ-006]]` (unify on the `[[RFC 9421]]` replay vocabulary). Renumbered Open Questions → §11, Revision History → §12. |
| 0.5.0 | 2026-06-06 | **Tier-1 cross-model adversarial design review applied — amendments A/B/C** (six blocking findings; see `docs/decisions/SPEC-012-design-review-findings.md`). **A** — per-frame signatures now cover a versioned, domain-separated **envelope** (`DS_TAG ‖ hub_id ‖ audience ‖ seq ‖ conn_nonce ‖ canonical_payload`) with canonical-only verify-exact-bytes, `seq` monotonicity, a bounded per-connection replay cache, a connect-time proof-of-possession over a server nonce, and no in-place frame mutation — closing in-context / cross-hub / cross-room replay and connect-time impersonation (`[[#REQ-001]]`, `[[#CON-001]]`, new `[[#ADR-006]]`; corrects the "strictly stronger" claim in `[[#ADR-001]]`). **B** — exactly-once gains per-lease **fencing tokens**, execution heartbeats, stale-fence rejection, and normative correlation guards `(receipt-id, agent-id, pid, session)`, with `Idempotency-Key` bound to `(keyid, content-digest)` (`[[#REQ-007]]`, `[[#CON-003]]`, `[[#CON-005]]`, new `[[#ADR-007]]`). **C** — webhook minting gains a distinct **`untrusted-external` provenance class**, server-side immutable source→{handle,channel} mapping, and **mandatory** replay defence (`[[#REQ-010]]`, `[[#CON-007]]`, new `[[#ADR-008]]`). Non-blocking review items folded in: EdDSA-JWT body-digest claim + strict alg allowlist, covered-components must include routing inputs, `keyid`→authz binding, bounded nonce store (`[[#REQ-006]]`/`[[#CON-005]]`); direct-address bypass conditioned on hub-origin (`[[#CON-002]]`). **`[[#OQ-002]]` resolved**; **`[[#OQ-001]]`** given a two-phase direction (PAKE/token bootstrap + admin-signed grant), pending human Tier-1 sign-off. Decisions recorded in `docs/decisions/SPEC-012-tier1-gate-decisions.md`. |
| 0.5.1 | 2026-06-06 | **Round-2 Tier-1 design review applied.** Round 2 confirmed findings 1/4/6 CLOSED and returned three blocking precision gaps in amendment A's envelope plus an honesty gap on exactly-once. Closed: (i) **unambiguous envelope framing** — fields length-prefixed so `hub_id ‖ audience` cannot be re-split, signature covers the framed envelope in full (`[[#REQ-001]]`, `[[#CON-001]]`, `[[#ADR-006]]`); (ii) **envelope `audience` bound equal to the payload recipient** and used as the sole routing target (`[[#REQ-001]]` (b), `[[#CON-001]]`); (iii) **`conn_nonce` hardened** — CSPRNG, ≥128-bit, unique, single-use, socket-bound; reject frames not bearing the live nonce (`[[#REQ-001]]` (c)/(d)). Honesty/robustness: exactly-once restated as **delivery/receipt acceptance, not side-effect execution** (at-least-once for non-idempotent agents) with a **bounded lease cap** against heartbeat-hold starvation (`[[#REQ-007]]`, `[[#CON-003]]`, `[[#ADR-007]]`); wire-`seq`-vs-signed-`seq` reconciliation made explicit (`[[#CON-001]]`); SDK SHALL default to refusing `untrusted-external` frames as instructions (`[[#ADR-008]]`). TEST-001/007 extended. See `docs/decisions/SPEC-012-design-review-findings.md` (round-2 section). |
| 0.5.2 | 2026-06-06 | **Round-3 design review: NON_BLOCKING_ONLY — design converged** (all round-2 items CLOSED, no new blocking findings). Folded in the load-bearing non-blocking precision nits: a canonical **per-performative recipient** definition for tell/ask/reply/meta with fail-closed on absent/ambiguous/multi-valued, read as the single source of truth for the `audience`-binding check and routing (`[[#CON-002]]`, `[[#REQ-001]]`); connect-PoP **atomic verify-then-consume, single-socket**, no admission state burned on failed verify (`[[#REQ-001]]` (d)); lease cap made **per-dialect configurable with a conservative default** plus a **cap-forced-failover counter** (`[[#CON-003]]`, `[[#OBS-002]]`); SDK `untrusted-external` refusal default declared load-bearing / non-trivial to disable (`[[#ADR-008]]`). Remaining open items are by-design gate items, not review findings: human Tier-1 security/crypto sign-off, the `[[#OQ-001]]` enrolment decision, the `hub_core`/`[[SPEC-001-cbcl-chat-core#CON-006]]` inherited-format confirmation (a slice-1 prerequisite), and the optional EdDSA-JWT ingress surface (`[[#OQ-006]]`). See `docs/decisions/SPEC-012-design-review-findings.md` (round-3 section). |
