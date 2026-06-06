---
id: SPEC-012
title: Unified Signed-Member Protocol — cbcl-router migration and hub consolidation
status: draft
version: 0.4.0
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
| Version | 0.4.0 |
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

The auth model is unified on **per-frame Ed25519 signatures** (the user decision: signed messages over connection-scoped challenge-response — every message is attributable, which receipts and audit need). cbcl-router's `[[SPAKE2]]` **enrolment** is **retained as the authorization layer** (a public capability-dispatch front-door cannot grant capabilities to arbitrary `[[TOFU]]` identities), but its per-connection **challenge-response handshake and session tokens are removed** — superseded by per-frame signatures (`[[#ADR-001]]`, `[[#ADR-003]]`).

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
- [ ] Every agent frame on both hubs is Ed25519-signed and reconciled against `:from` (`[[SPEC-001-cbcl-chat-core#CON-006]]`); no per-connection challenge-response remains (`[[#REQ-001]]`, `[[#REQ-009]]`).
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

#### REQ-001: Per-frame signed-member wire

The routing hub SHALL accept agent WebSocket connections (`[[RFC 6455]]`, over TLS 1.3 `[[RFC 8446]]`) on which **every** frame is `[[Ed25519]]`-signed over its canonical payload and reconciled against the message `:from` (`[[SPEC-001-cbcl-chat-core#CON-006]]`), identical to the fanning hub. The signature scheme SHALL be PureEd25519 as defined in `[[RFC 8032]]` (not Ed25519ph). The wire SHALL NOT use a per-connection `[[challenge-response]]` handshake or session tokens.

Trace: `[[#ADR-001]]`, `[[#CON-001]]`, `[[#TEST-001]]`, `[[RFC 8032]]`, `[[RFC 6455]]`, supersedes `[[SPEC-007-crypto-agent-auth]]` (challenge-response).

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

Trace: `[[#ADR-005]]`, `[[#CON-005]]`, `[[#TEST-006]]`, `[[RFC 9421]]`.

#### REQ-007: Hard exactly-once for routed asks

For a routed ask the routing hub SHALL guarantee single delivery, lease-based redispatch on agent silence/failure, and idempotent producer resubmission (`[[SPEC-011-idempotent-submission]]`). These guarantees SHALL be enforced **hub-side**; agents SHALL require no exactly-once logic (they answer what they are addressed). On a fanning hub the guarantee is the weaker claim-round soft exactly-once (`[[SPEC-003-hark-agent-chat-transport#NFR-003]]`), and this difference SHALL be documented to operators.

Trace: `[[#ADR-002]]`, `[[#CON-003]]`, `[[#TEST-007]]`.

#### REQ-008: Single transport in hark

`[[hark]]` SHALL carry **one** agent transport — the signed-member wire — replacing the separate `router` and `chat` transports. The responder SHALL implement `[[#REQ-003]]` addressing. The `recv`/`reply`/`emit` surface SHALL be unchanged.

Trace: `[[#ADR-001]]`, `[[#ADR-002]]`, `[[#TEST-008]]` (lives in the `[[hark]]` repo).

#### REQ-009: Removed surface

The per-connection `[[challenge-response]]` auth, session tokens, and any bearer-token connection auth SHALL be removed from the agent wire. The `[[SPAKE2]]` **enrolment** ceremony is retained **only** as an out-of-band authorization-onboarding step (`[[#REQ-002]]`), not as a wire-auth handshake. The legacy unsigned router frames and the chat-vs-router transport split in `[[hark]]` SHALL be removed.

Trace: `[[#ADR-001]]`, `[[#ADR-003]]`, supersedes `[[SPEC-007-crypto-agent-auth]]` wire-auth; `[[#TEST-009]]`.

#### REQ-010: Webhook → channel ingestion

The `hub_core` HTTP door SHALL support posting an inbound event **into a channel** (not only routing to an agent): given a configured webhook source, the hub SHALL authenticate the request by the source's scheme (`[[#CON-007]]`) and, by default, wrap the payload in a `tell` addressed to the configured channel, signed by the hub on behalf of the source — `(tell @channel "<payload-or-summary>" :from @<source> :on-behalf "<source-ref>")`. An optional per-source **template** MAY format the message text. The hub SHALL NOT include per-source payload parsers; structured interpretation is delegated to agents (`[[SPEC-003-hark-agent-chat-transport#ADR-007]]`). Payload size SHALL be bounded.

Trace: `[[#ADR-005]]`, `[[#CON-007]]`, `[[#TEST-010]]`.

### 3.2 Non-Functional Requirements

#### NFR-001: Per-frame verification cost

Per-frame Ed25519 verification SHALL add ≤ 1 ms at p95 per inbound agent frame on commodity hardware, so per-frame signing does not regress throughput versus the connection-scoped model. Measured via `[[#OBS-001]]`.

#### NFR-002: Routing latency

Routing-hub selection + re-addressing SHALL complete within 50 ms p95 for a registry of ≤ 1000 agents, so central dispatch is not slower than the producer perceives over HTTP. Measured via `[[#OBS-003]]`.

## 4. Architecture and Decisions

### ADR-001: One signed-member wire; per-frame signatures over per-connection challenge-response

**Context.** The router authenticates a connection once (`[[SPAKE2]]`-enrolled key, then per-connection `[[challenge-response]]`); chat signs every frame. Unifying requires choosing one.

**Decision.** Unify on **per-frame Ed25519 signatures** (`[[SPEC-001-cbcl-chat-core#CON-006]]`). Every message is independently attributable to a key — which receipts (`[[SPEC-011-idempotent-submission]]`), audit, and re-addressing all rely on — and it removes the connection-state handshake. Connection security (TLS) is orthogonal and retained.

**Consequences.** Slightly higher per-message CPU (`[[#NFR-001]]`) for strictly stronger, stateless attribution. The router's challenge-response handshake and session-token machinery are deleted (`[[#REQ-009]]`). Reverses the wire-auth half of `[[SPEC-007-crypto-agent-auth]]`. Links: `[[#REQ-001]]`, `[[#REQ-009]]`.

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

## 5. Contracts

### CON-001: Signed-member WebSocket join (reused)
**Interface.** As `[[SPEC-003-hark-agent-chat-transport#CON-001]]` / `[[SPEC-001-cbcl-chat-core#CON-006]]`: connect, send a signed `(hello … :from @handle :key "<ed25519-pub-b64>" [:dialects (…)])`; every subsequent frame is `len(4) ‖ payload ‖ sig(64)` where `sig` is a 64-byte PureEd25519 signature (`[[RFC 8032]]`) over `payload`, verified and reconciled against `:from`. The routing hub additionally checks the identity against its authorization registry (`[[#CON-006]]`) before admitting capabilities.
Implements: `[[#REQ-001]]`, `[[#REQ-005]]`. Verified by: `[[#TEST-001]]`, `[[#TEST-002]]`.

### CON-002: Dispatch-by-addressing
**Interface.** Inbound ask with recipient = the agent's own `@handle` ⇒ answer directly (no claim). Recipient = a room/`@channel` ⇒ if the dialect is in capability, contend via the claim round (`[[SPEC-003-hark-agent-chat-transport#REQ-005]]`); else drop. A direct-addressed ask MAY bypass the capability filter (the agent was chosen) and SHOULD answer or return an error (`[[#OQ-002]]`).
Implements: `[[#REQ-003]]`. Verified by: `[[#TEST-003]]`.

### CON-003: Routing-hub selection + re-addressing + receipts
**Interface.** `route(ask, registry) -> (chosen_agent, receipt)`: pick one authorized capable agent, deliver the ask re-addressed to it, open a lease + receipt; on lease expiry without a reply, redispatch to the next candidate; correlate the eventual reply to the receipt. Selection is recorded for audit.
**Error model:** no capable authorized agent ⇒ the producer/asker receives a structured "no handler" result (over the HTTP ingress, a Problem Details object, `[[RFC 9457]]`); lease exhaustion ⇒ a failure receipt.
Implements: `[[#REQ-004]]`, `[[#REQ-007]]`. Verified by: `[[#TEST-004]]`, `[[#TEST-007]]`.

### CON-004: Optional capability advertisement
**Interface.** `(hello … :dialects (d1 d2 …))`. A routing hub records the (authorized) dialects into its selection registry; a fanning hub ignores the field. An agent advertising an unauthorized dialect is refused that grant (not necessarily the connection).
Implements: `[[#REQ-005]]`. Verified by: `[[#TEST-005]]`.

### CON-005: Signed HTTP producer ingress
**Interface.** `POST /ingress` (or the existing route) with request authentication by **HTTP Message Signatures** (`[[RFC 9421]]`) using the `ed25519` algorithm — the covered components SHALL include the method, target URI, and a content digest (`[[RFC 9530]]`) of the body, and the signature parameters SHALL carry `created`, `expires`, `keyid`, and a `nonce` for replay defence — **or**, alternatively, an EdDSA JWT (`alg: EdDSA`, `crv: Ed25519`; `[[RFC 8037]]`/`[[RFC 7515]]`/`[[RFC 7519]]`). An `Idempotency-Key` request header (`[[draft-ietf-httpapi-idempotency-key-header]]`) carries the idempotency key. Returns `202 + receipt id` (async) or the result (sync), per `[[SPEC-011-idempotent-submission]]`; errors are Problem Details (`[[RFC 9457]]`). Authorization + rate-limit checked before dispatch.
Implements: `[[#REQ-006]]`. Verified by: `[[#TEST-006]]`.

### CON-006: Authorization model
**Interface.** An admin chain (bootstrapped from `CBCL_ADMIN_PUBKEY`, `[[SPEC-007-crypto-agent-auth]]`) grants an identity a capability set. The routing hub checks, at join (`[[#CON-001]]`), advertisement (`[[#CON-004]]`), and dispatch (`[[#CON-003]]`), that the identity is authorized for the dialect involved. Identity is established by signature (`[[#REQ-001]]`); authorization is this separate grant.
Implements: `[[#REQ-002]]`. Verified by: `[[#TEST-002]]`.

### CON-007: Webhook ingestion (external source → on-behalf signed message)
**Interface.** A configured webhook source is `{ id, auth, handle, channel, template? }`. On `POST` to its ingress path the hub: (1) verifies the request by the source's `auth` scheme — an HMAC shared secret (`[[RFC 2104]]` HMAC-SHA-256, e.g. GitHub `X-Hub-Signature-256`), a per-source token, an EdDSA JWT, or — for sources that support it — an HTTP Message Signature (`[[RFC 9421]]`, the same scheme as `[[#CON-005]]`) — **not** a CBCL signature, since the source is not a CBCL identity; (2) rate-limits; (3) mints `(tell <channel> "<text>" :from <handle> :on-behalf "<source-ref>")` where `<text>` is the templated summary or the (size-bounded) payload, and **the hub signs it** with its key for `<handle>` (the on-behalf trusted-translator pattern, as the concierge mints on behalf of a human); (4) fans it to the channel.
**Pre-conditions:** the source is configured (id → auth + handle + channel); the handle is one the hub is authorized to sign on behalf of external sources.
**Post-conditions:** "sign everything" holds **internally** (the fanned message is hub-signed and reconcilable); external auth is per-source. Replay is mitigated by the source scheme (timestamp/nonce) and/or an idempotency key.
**Error model:** failed external auth or over-rate → `4xx`, no message minted; unconfigured source → `404`/`401`.
Implements: `[[#REQ-010]]`. Verified by: `[[#TEST-010]]`.

## 6. Test Strategy

Per `[[PROTO-001]]` Verification Techniques; Tier-1 work additionally records the synthesis trajectory and gets cross-model adversarial review.

- **`[[#TEST-001]]`** — a signed-member agent connects to the routing hub; an unsigned/forged frame is rejected; no challenge-response occurs (positive + negative). Discharges `[[#REQ-001]]`, `[[#REQ-009]]`.
- **`[[#TEST-002]]`** — an authorized identity is granted/served its capability; an *identity-valid but unauthorized* identity is refused capability/routed asks even though its signature verifies (the identity≠authorization separation). Discharges `[[#REQ-002]]`.
- **`[[#TEST-003]]`** — responder addressing: self-addressed ask → answered directly without a claim; room-addressed ask → claim round. Discharges `[[#REQ-003]]`.
- **`[[#TEST-004]]`** — a room-addressed ask on a routing hub reaches exactly one capable authorized agent; an agent count of zero yields a structured no-handler result. Discharges `[[#REQ-004]]`.
- **`[[#TEST-005]]`** — `:dialects` is honoured by a routing hub and ignored by a fanning hub; an unauthorized advertisement is refused. Discharges `[[#REQ-005]]`.
- **`[[#TEST-006]]`** — a signed HTTP producer ask dispatches and returns a receipt-correlated result; an unsigned/over-rate request is refused; resubmission with the same idempotency key is idempotent. Discharges `[[#REQ-006]]`.
- **`[[#TEST-007]]`** — exactly-once: a routed ask delivered once; a silent agent triggers lease redispatch; the producer never sees a double-execution. Discharges `[[#REQ-007]]`.
- **`[[#TEST-008]]`** *(in `[[hark]]`)* — one transport drives both a fanning hub and a routing hub; the two-agent fanning case elects one; the routing case answers the directly-addressed ask. Discharges `[[#REQ-008]]`.
- **`[[#TEST-009]]`** — the legacy router wire (challenge-response/session-token) and the hark transport split are gone; grep/integration guard. Discharges `[[#REQ-009]]`.
- **`[[#TEST-010]]`** — a configured webhook with a valid HMAC posts an event that lands in the target channel as a hub-signed `(tell … :from @<source> :on-behalf …)`; a bad/missing signature mints **no** message and returns `4xx`; an over-rate burst is throttled; an oversized payload is bounded. Discharges `[[#REQ-010]]`.
- **Crypto fuzz/property** (Tier-1): per-frame verify, malformed/forged frames, signature substitution, replay across the HTTP ingress.

## 7. Observability

- **`[[#OBS-001]]`** — per-frame signature verify count + failure rate (histogram for `[[#NFR-001]]`).
- **`[[#OBS-002]]`** — routed-ask exactly-once violations (double-delivery / double-execution) — should be zero.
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

- **`[[#OQ-001]]`** — does enrolment stay `[[SPAKE2]]`-phrase-based (`[[SPEC-007-crypto-agent-auth]]`) or move to an admin-signed capability grant now that identity is per-frame-signed? The SPAKE2 phrase proves a shared secret out-of-band; an admin-signed grant may be simpler given signed identities. Standards context for a Tier-1 decision: SPAKE2 now has an RFC (`[[RFC 9382]]`) but is a *balanced* PAKE; the CFRG's current recommendation for new work is **CPace** (`[[draft-irtf-cfrg-cpace]]`) and, for augmented PAKE, **OPAQUE** (`[[draft-irtf-cfrg-opaque]]`) — so keeping SPAKE2 should be a knowing choice. If enrolment moves to a key-proof grant model, **GNAP** (`[[RFC 9635]]`) is the closest standard (it is built on the client proving possession of a key, which is exactly our model) and capability grants could be carried as CWT/JWT (`[[RFC 8392]]`/`[[RFC 9068]]`) if they ever become presented credentials rather than registry entries. Tier-1 decision.
- **`[[#OQ-002]]`** — do direct-addressed asks bypass the capability filter (answer-or-error) while room-addressed asks remain capability-gated? (`[[#CON-002]]`.)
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
