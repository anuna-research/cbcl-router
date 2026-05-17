---
id: SPEC-011
title: Idempotent Submission for the Ingress Endpoint
status: draft
version: 0.2.0
date: 2026-05-17
revision-history:
  - 0.1.0 (2026-05-15): Initial draft.
  - 0.2.0 (2026-05-17): Adversarial-review revisions. (a) Scoped idempotency to ask submissions only — meta requests (teach/query) are content-idempotent at the protocol layer and do not need HTTP-level dedup; removes the conflict-swallowing complexity flagged in review. (b) Tightened NFR-002 Cache-Control to be honest about ETS retention: V1 omits the long-cache hint since storage is in-memory and evaporates on router restart; producer-side caching reintroduced when SPEC-041 lands durable storage. (c) REQ-003 now requires replay responses to carry the receipt's actual current state — explicit list of fields the dispatcher MUST reconstruct.
author: Anuna Research (https://anuna.io)
depends-on:
  - SPEC-006 (cbcl-sdk-architecture)
related:
  - PROTO-001 (USDD agent protocol)
  - SPEC-010-pull-based-dispatch (superseded; design exploration carved out of)
  - SPEC-041-message-persistence (durable receipt log; affects key retention)
  - IETF Idempotency-Key Header (draft-ietf-httpapi-idempotency-key-header)
target: existing crate `cbcl-router`
---

# SPEC-011: Idempotent Submission for the Ingress Endpoint

> **Status:** Draft (v0.2.0; implementation landed on branch `spec/SPEC-011-idempotent-submission`). The pre-spec state was: the `Idempotency-Key` HTTP header was read in `cbcl-ingress-handler.lfe:39` but never threaded to the dispatcher, so producer retries across transient network failures caused the same work to be dispatched twice. This specification closed that gap; the Problem section below describes the conditions the implementation now addresses.

## Problem

The router today accepts an `Idempotency-Key: <token>` header on `POST /ingress/v1/messages` (per the implementation at `cbcl-ingress-handler.lfe:39`). The value is extracted, logged, and discarded. The dispatcher's `submit/4` arity-bumped to take an `idempotency-key` parameter (`cbcl-dispatcher.lfe:63-68`) but uses it only as part of the call signature; it never participates in a deduplication decision.

Consequences observable today:

1. **Producer retries are unsafe.** A producer that sees a connection timeout, a 5xx, or any other ambiguous failure between sending a request and observing a 202 response cannot retry without risking duplicate execution. The router has no mechanism to recognise the retry as such. For idempotent operations this is at worst wasteful; for any operation with side effects (the typical case for an agent-mediated workflow), it is a correctness bug.
2. **The header is a promise the router does not keep.** Producer SDKs implementing the [[IETF Idempotency-Key Header]] convention reasonably assume that sending the header gives them at-most-once semantics. The router's silent acceptance of the header without honouring it is a worse failure mode than rejecting the header outright would be — clients believe they have retry safety they do not.
3. **No safe path exists for "did my request land?" recovery.** A producer that crashes between sending and receiving the response has no way to find out whether the work was accepted. Re-submitting without an idempotency-key is a guess; submitting with one would only help if the router honoured it.

The fix is small in surface area but precise in semantics: extract the key, look it up, return the existing receipt if the key has been seen before, return 409 on cross-principal collision, otherwise create the new receipt with the key recorded for future lookups. The non-trivial decisions are around scope (per-principal vs. global), retention, and collision behaviour; this specification settles them.

## Scope

**In scope:**

- Extraction and validation of the `Idempotency-Key` HTTP header at `/ingress/v1/messages` for **ask submissions** (simple-message and dialect-wrapped frames).
- Storage of the key alongside the receipt row that the request produces.
- Lookup of the key on every inbound ask submission; same-principal match returns the existing receipt with its current state, cross-principal match returns 409.
- Response shape changes that signal idempotent replay to the producer.

**Out of scope:**

- **Meta requests** (`(meta (teach ...))`, `(meta (query ...))`, `(meta (subscribe ...))`). These are content-idempotent at the protocol layer: teach is content-addressed via SHA-256 digest, query is read-only, subscribe is set-membership. Layering HTTP idempotency on top adds complexity (conflict-swallow paths, distinct error semantics) without benefit. Meta requests carrying an `Idempotency-Key` header SHALL have the header ignored (logged once at debug level for visibility; not echoed).
- Durable producer-side cache hints. V1 omits the `Cache-Control` header on 202 responses because the underlying receipt-log storage is in-memory ETS and evaporates on router restart — producers caching for hours would observe duplicates after a deploy. The hint returns when [[SPEC-041-message-persistence]] lands durable storage.
- The dispatch model itself (push vs. pull, leases, redispatch). This specification does not change how work is routed to agents — only how submission requests are deduplicated at ingress.
- Durable receipt log persistence ([[SPEC-041-message-persistence]]). This specification works with the ETS-backed receipt log today and benefits from but does not require Mnesia. The key-retention model is "as long as the receipt exists in storage," explicitly meaning "until router restart" under the V1 substrate.
- Idempotency for the agent-side WebSocket protocol (hello, ready, terminal frames). This specification covers only the producer-facing HTTP endpoint.
- Body-content comparison on key match. See [[#OQ-001]] for the deferred decision.
- Authentication and authorisation. The submitting principal is whatever the existing `cbcl-auth` layer resolves; this specification consumes its output.

## Users and use cases

### Producer (HTTP client)

**Goals:** Submit an ask, retry safely on network or 5xx failure without risking duplicate execution, distinguish a fresh acceptance from a replayed acceptance, locally cache the response keyed by idempotency-key to avoid unnecessary retry traffic.

**Constraints:** May be a thin HTTP client (`curl`), a producer SDK (the Rust `cbcl-rs` client, the [[hark]] daemon when acting as producer for `hark dialect publish`), or another agent's outbound stage. Cannot be assumed to retain durable state across producer crashes — the idempotency-key generated client-side is the only signal that survives.

**Key affordance:** Producer generates a random token (UUIDv4 or equivalent), sends it as `Idempotency-Key: <token>`, retries with the same token until it receives a 202. If the first attempt actually landed at the router but the response was lost, the retry returns 202 with `idempotent_replay: true` and the same `receipt_id`. The producer has at-most-once execution semantics with at-least-once submission semantics.

### Operator

**Goals:** Observe the idempotency collision rate as a signal for misbehaving producers (counter-style keys, key reuse across unrelated work, or active probing by an attacker).

**Constraint:** Counters surface through the standard observability pipeline; no separate dashboard work in V1.

---

## Architectural Decisions

### ADR-001: Globally unique key namespace with originating-principal owner tracking

**Decision:** The `Idempotency-Key` value is a single global namespace. Each receipt row records the originating principal alongside the key. Same-principal retries collapse to the original receipt. Submissions from any other principal carrying a colliding key receive HTTP 409 with no further detail in the response body.

**Alternatives considered:**

- *Per-principal namespace.* The standard pattern in many APIs (Stripe, AWS). Rejected because the producer SDK already needs to generate sufficiently-unique keys (collision within a single principal's keyspace is also a bug) — the marginal cost of generating globally-unique-quality keys (UUIDv4, random 128-bit tokens) is effectively zero. The benefit is a simpler router-side lookup model (one index, not a composite) and no need to thread principal identity into every dedup query as a partition key.
- *Per-(principal, dialect) namespace.* Tighter scope than per-principal but adds dialect to every dedup lookup. Rejected as gratuitous; produces no concrete benefit over per-principal except in the edge case of intentional cross-dialect key reuse, which is not a real producer pattern.
- *Globally unique without owner tracking.* Rejected because it would let any authenticated producer probe for the existence of any other producer's receipts by submitting with a guessed key and observing whether the response is 202 (new) or 200/202-replay (existing). The owner-tracking variant returns 409 to non-owners, leaking only "this key is taken somewhere" — strictly less information.

**Why this is the right shape:**

- A single `idempotency_key → receipt_id` index is principal-free at the lookup level; the principal check is a secondary verification on the matched row.
- Compatible with the IETF Idempotency-Key Header draft semantics (the draft is silent on cross-principal behaviour, allowing implementations to choose; 409 is consistent with the draft's general posture).
- Producer SDKs can use UUIDv4 with no router-side namespacing logic. Birthday-collision probability across two well-behaved producers is ~10⁻³⁸ at billion-key scale.

**Trade-off accepted:** A misbehaving producer using counter-style keys (`req-1`, `req-2`) will collide with other counter-style producers and see 409s instead of accepted submissions. Mitigated by SDK guidance: every published producer SDK generates random tokens; CLI documentation strongly recommends the same for ad-hoc integrations; the 409 response surfaces the issue quickly in development.

**Trace:**
- [[#REQ-001]]
- [[#REQ-003]]
- [[#CON-001]]

### ADR-002: Key stored as a field on the receipt row, not a separate index table

**Decision:** The `idempotency_key` is a nullable field on the receipt row, with a unique index. There is no separate `idempotency_keys` table mapping keys to receipt-ids.

**Alternatives considered:**

- *Separate key→receipt-id mapping table.* Would allow keys to be retained or evicted on a different schedule than receipts. Rejected because it duplicates state with no operational benefit: the receipt is the thing the key resolves to, and keeping them co-located means a single read returns both.
- *Hash-mapping in dispatcher process memory.* Rejected outright — session state; lost on restart; not observable.

**Why this is the right shape:**

- One write per submission, one row, one lookup. Atomicity is trivial (the row is the unit of mutation).
- Retention falls out of receipt-log retention. Whatever [[SPEC-041-message-persistence]] (or its current ETS predecessor) decides for receipt longevity, idempotency keys inherit. Producers don't need to learn a separate retention rule.
- Compatible with ETS (today) and Mnesia (post-SPEC-041) without changes to the dedup logic.

**Trade-off accepted:** Keys cannot be evicted independently of receipts. If a deployment ever needs "expire idempotency dedup after 24h but keep receipts for audit longer," that requires either a separate retention process that clears `idempotency_key` to null on aged rows, or a follow-up specification with a separate table. Neither problem is in V1.

**Trace:**
- [[#REQ-002]]
- [[#CON-002]]

### ADR-003: Replay returns the existing receipt's current state, not a snapshot at the time of first submission

**Decision:** On idempotent replay (same-principal retry of an existing key), the router returns the existing receipt's `receipt_id` and the receipt's CURRENT state, not the state at first submission. The `idempotent_replay: true` flag in the response body signals that this is a replay rather than a new acceptance.

**Alternatives considered:**

- *Cache the original 202 response body and return it verbatim on replay.* Rejected because the receipt's state will have advanced (likely from "pending" to "dispatched" or further) by the time the producer retries, and the cached response would mislead the producer about current state.
- *Return only the receipt-id and require the producer to issue a separate `GET /receipts/v1/:id`.* Rejected as gratuitously chatty; the producer is already asking "did my submission land?" — answering with the current state is more useful than answering with a pointer to ask again.

**Why this is the right shape:**

- The receipt-id is stable across the receipt's lifecycle. Whatever the producer's reason for retrying — they can use the receipt-id to track from here on.
- The `idempotent_replay` flag is the precise piece of information the producer needs: "this is a replay, not a fresh acceptance, so any side effects of submission have already happened." Producer SDKs can use it to skip local bookkeeping that they would otherwise perform on a fresh acceptance.
- No separate response shape for replay vs. fresh — just one boolean.

**Trace:**
- [[#REQ-004]]
- [[#CON-001]]

---

## Requirements

### REQ-001: Extract and validate the Idempotency-Key header

The router SHALL extract the `Idempotency-Key` HTTP header value from inbound `POST /ingress/v1/messages` submissions when present.

The router SHALL validate the extracted value:

- The value MUST be a non-empty string of length ≥ 1 and ≤ 255 bytes (NFR-001).
- The value MUST contain only printable ASCII characters in the range 0x21–0x7E (HTTP header value safety; precludes control characters, whitespace, and non-ASCII bytes).

Non-conforming values SHALL be rejected with HTTP 400 Bad Request and `application/problem+json` body `{type, status: 400, title: "invalid-idempotency-key"}` before any state mutation.

Submissions without an `Idempotency-Key` header SHALL be processed as new submissions without any deduplication check. The resulting receipt row's `idempotency_key` field SHALL be NULL.

**Trace:**
- [[#TEST-001]]
- [[#TEST-002]]
- [[#CON-001]]

### REQ-002: Persist the key alongside the receipt

When a new receipt is created in response to an inbound submission carrying a validated `Idempotency-Key`, the router SHALL persist the key as the `idempotency_key` field of the receipt row, alongside the existing `originating_principal` field that the auth layer already populates.

The receipt log SHALL maintain a unique index on `idempotency_key WHERE idempotency_key IS NOT NULL`. This index is the lookup primitive for REQ-003.

The index implementation MUST guarantee that two concurrent submissions carrying the same key cannot both insert receipts; exactly one MUST succeed and the other MUST trigger the same lookup path as a sequential retry (REQ-003).

**Trace:**
- [[#TEST-003]]
- [[#CON-002]]
- [[#ADR-002]]

### REQ-003: Lookup on retry; same-principal returns existing receipt, cross-principal returns 409

On every inbound **ask** submission carrying a validated `Idempotency-Key`, the router SHALL query the unique index defined in REQ-002 before inserting a new receipt. **Meta** submissions (see [[#Scope]]) SHALL skip this lookup; the key has no observable effect on meta paths.

If a matching row exists:

1. **If the submitting principal equals the matched row's `originating_principal`:** The router SHALL return HTTP 202 Accepted with the existing receipt's `receipt_id` AND each of the following fields reflecting the receipt's actual state at the time of the response:
   - `seq` — the sequence number of the original ask row (typically 0). Constant across replays.
   - `capability` — the original dispatched capability string (`<dialect>:<verb>`). Constant across replays.
   - `dispatched_to` — the agent-id that received the original dispatch, or `null` if the receipt was never successfully dispatched (e.g. accepted but no eligible agent at the time).
   - `status` — one of `"pending"` (only the ask row exists; dispatch incomplete or undispatched), `"dispatched"` (in flight with an agent and no terminal yet), `"terminal"` (a reply or error row has been written to the receipt log). Computed by inspecting the receipt's rows at response-generation time, NOT cached at first-submission time.

   The body SHALL carry `idempotent_replay: true` (REQ-004). The inbound message body SHALL NOT be persisted; the original body persists on the existing row. The router MUST NOT initiate a second dispatch.

   Implementations MUST NOT return placeholder, hardcoded, or stale values for these fields. A replay response that returns `"pending"` for a receipt that has actually reached terminal state is a defect, not an acceptable approximation.

2. **If the submitting principal is different from the matched row's `originating_principal`:** The router SHALL return HTTP 409 Conflict with `application/problem+json` body containing only `{type, status: 409, title: "idempotency-key-conflict"}`. The response MUST NOT include the existing receipt's `receipt_id`, the originating principal's identity, the receipt's state, or any other information about the existing receipt beyond the existence of a conflict.

If no matching row exists, the router SHALL proceed with the normal submission path, creating a new receipt row with the key recorded per REQ-002.

**Trace:**
- [[#TEST-004]]
- [[#TEST-005]]
- [[#TEST-006]]
- [[#TEST-009]]
- [[#CON-001]]
- [[#ADR-001]]

### REQ-004: Response shape signals replay vs. fresh

On every 202 Accepted response from `POST /ingress/v1/messages`, the router SHALL include the following in the response body:

```json
{
  "receipt_id": "rcp-...",
  "seq": <integer>,
  "status": "pending|dispatched|...",
  "capability": "<dialect>:<verb>",
  "dispatched_to": "<agent-id-or-null>",
  "idempotent_replay": <boolean>
}
```

- `idempotent_replay` SHALL be `false` if the receipt was newly created by this request.
- `idempotent_replay` SHALL be `true` if the response is a same-principal match against an existing receipt (REQ-003 case 1).
- `dispatched_to` MAY be present or absent. When present, it indicates the agent-id the receipt was dispatched to (current behaviour); when absent, the receipt has not been dispatched yet at the time the response is generated.

The router SHALL also include a `Location: /receipts/v1/<receipt_id>` response header on every 202 (per RFC 7231 §6.3.3 for Accepted responses).

The router SHALL NOT include a long-cache `Cache-Control` header on 202 responses under the V1 in-memory storage substrate (see NFR-002 for the rationale and the post-[[SPEC-041-message-persistence]] policy).

**Trace:**
- [[#TEST-007]]
- [[#TEST-008]]
- [[#CON-001]]
- [[#ADR-003]]

### REQ-005: Idempotency-key retention follows receipt retention

The router SHALL NOT separately evict idempotency keys from the receipt log. A key remains valid for deduplication for as long as its containing receipt row exists in storage. Any retention or compaction policy applied to the receipt log applies uniformly to its idempotency-key field.

When a receipt row is removed from storage (router restart under V1's in-memory ETS substrate; per the future retention policy decision in [[SPEC-041-message-persistence]]; or by any other authorised mechanism), the key is removed with it; a subsequent submission carrying the now-removed key proceeds as a new submission. **Under the V1 substrate, retention is effectively until-router-restart.** Producers and operators MUST account for this when reasoning about at-most-once guarantees across deployment events.

**Trace:**
- [[#CON-002]]
- [[#ADR-002]]

---

## Non-Functional Requirements

### NFR-001: Maximum key length

The `Idempotency-Key` value SHALL be rejected if it exceeds 255 bytes (UTF-8 encoded length, though ASCII-only per REQ-001).

The 255-byte limit is chosen to fit comfortably in a single ETS or Mnesia field, accommodate UUIDv4 string representations (36 bytes), Base64-encoded 256-bit tokens (44 bytes), and common request-correlation conventions like ULIDs (26 bytes) — all with substantial headroom for prefix-namespaced schemes producers may use locally.

**Verification:** [[#TEST-002]].

### NFR-002: Producer cache hint (deferred to durable storage)

V1 SHALL NOT emit a long-cache `Cache-Control` header on 202 responses. Producer SDKs MAY apply their own local caching policy.

**Why deferred:** Under the V1 in-memory ETS substrate, the receipt log evaporates on router restart. A producer caching the `(Idempotency-Key → 202 response)` mapping for hours, retrying within that window against a router that restarted in between, would observe a **new** receipt — and execute side-effecting work twice. The at-most-once guarantee this spec sells holds only between router restarts. Emitting a 24h cache hint over a substrate that does not honour 24h retention would be a documented lie.

When [[SPEC-041-message-persistence]] lands durable receipt-log storage, this NFR is updated to reintroduce `Cache-Control: private, max-age=N` with N matching the receipt-log retention floor.

**Verification:** Smoke test asserts the absence of any `cache-control` header carrying a `max-age > 0` directive on 202 responses; positive presence of `Cache-Control` is reintroduced post-SPEC-041.

### NFR-003: Dedup-lookup latency

Idempotency-key lookup SHALL add no more than 5 milliseconds (95th percentile) to ingress request handling under nominal load (< 100 RPS, < 100k receipts in the log). The lookup is a unique-index probe on the receipt-log table; both ETS (today) and Mnesia (post-[[SPEC-041-message-persistence]]) provide this in sub-millisecond time. The 5ms budget allows for network and serialisation overhead.

**Verification:** [[#OBS-001]] (latency histogram); load test as part of integration suite.

---

## Contracts

### CON-001: Ingress endpoint behaviour with Idempotency-Key

**Endpoint:** `POST /ingress/v1/messages`

**Request headers:**
- `Authorization: Bearer <token>` (REQUIRED — per existing auth)
- `Content-Type: application/cbcl` (REQUIRED — per existing parser contract)
- `Idempotency-Key: <opaque-string>` (OPTIONAL but RECOMMENDED — see REQ-001)

**Request body:** Canonical CBCL bytes per [[SPEC-006-cbcl-sdk-architecture]].

**Pre-conditions:**

- Authentication SHALL have succeeded (existing behaviour).
- Body SHALL parse as a well-formed CBCL message (existing behaviour).
- If `Idempotency-Key` is present, it SHALL satisfy the validation rules in REQ-001 (non-empty, ≤ 255 bytes, printable ASCII).

**Post-conditions on 202 Accepted, new receipt:**

- A new receipt row exists in storage with `originating_principal = <authenticated principal>` and, if `Idempotency-Key` was present, `idempotency_key = <header value>`.
- Response body contains `{receipt_id, seq, status, capability, dispatched_to, idempotent_replay: false}` per REQ-004.
- Response headers include `Location: /receipts/v1/<receipt_id>`. NO long-cache `Cache-Control` header is emitted under V1 (NFR-002).

**Post-conditions on 202 Accepted, idempotent replay:**

- No new receipt row was created.
- Response body contains the existing receipt's `{receipt_id, seq, status, capability, dispatched_to, idempotent_replay: true}` per REQ-004 — the receipt's CURRENT state, not a cached snapshot.
- Response headers include `Location: /receipts/v1/<receipt_id>`. NO long-cache `Cache-Control` header is emitted under V1 (NFR-002).

**Post-conditions on 400 Bad Request (invalid key):**

- No receipt row was created; no state was mutated.
- Response body is `{type: "https://cbcl.dev/problems/invalid-idempotency-key", status: 400, title: "invalid-idempotency-key"}`.

**Post-conditions on 409 Conflict (cross-principal collision):**

- An existing receipt row with the submitted `Idempotency-Key` exists with a different `originating_principal` (REQ-003 case 2).
- No new receipt row was created; no state was mutated.
- Response body is `{type: "https://cbcl.dev/problems/idempotency-key-conflict", status: 409, title: "idempotency-key-conflict"}`. NO other fields about the existing receipt are disclosed.

**Post-conditions on 503 Service Unavailable (claim-retry-exhausted):**

- The idempotency-key claim retry budget (3 attempts) was exhausted against a transient storage condition (deleted-row race under future retention policies). Today this path is unreachable because nothing deletes from the index; reserved for forward-compatibility.
- No new receipt row was created; no state was mutated.
- Response body is `{type: "https://cbcl.dev/problems/claim-retry-exhausted", status: 503, ...}`. Distinct from 409 — this is a transient storage condition, NOT a cross-principal collision; producers MUST retry with backoff.

**Implements:** [[#REQ-001]], [[#REQ-003]], [[#REQ-004]]

**Verified by:** [[#TEST-001]] through [[#TEST-008]]

### CON-002: Receipt row schema extension

The existing receipt row gains three fields (in addition to those already present):

| Field | Type | Notes |
|-------|------|-------|
| `idempotency_key` | binary, nullable | Producer-supplied token; unique-indexed when non-null |
| `originating_principal` | binary | Already present in the auth flow as the resolved principal id; this spec promotes it to a stable field on the receipt row |
| `dispatched_to` | binary, nullable | Agent-id the dispatcher chose at append time. Set on the ask row only. Required to survive transition to terminal state (the in-memory `cbcl-inflight` ETS table is cleared on terminal, so replays of completed receipts cannot recover the handling agent from it; the receipt row is the durable source). NULL for meta paths (no agent dispatch) and for capacity-exceeded paths (no agent matched). |

The implementation SHALL add a unique index over `idempotency_key WHERE idempotency_key IS NOT NULL` to enable the REQ-003 lookup.

For the ETS-backed receipt log (current implementation), the index is a separate ETS table mapping `idempotency_key → receipt_id` maintained transactionally with the receipt insert. For the future Mnesia-backed receipt log (per [[SPEC-041-message-persistence]]), the index is a Mnesia secondary index on the receipts table.

**Implements:** [[#REQ-002]], [[#REQ-003]], [[#REQ-005]]

**Verified by:** [[#TEST-003]], [[#TEST-004]], [[#TEST-009]]

---

## Test Specifications

Each REQ has at least one positive test, plus negative-input and negative-output tests where applicable, per [[PROTO-001]] Requirement-Targeted Test Decomposition.

### TEST-001: New submission with idempotency-key persists the key

**Validates:** [[#REQ-001]], [[#REQ-002]]

**Positive:** Producer P submits with `Idempotency-Key: K1` (a valid UUIDv4). Response is 202 with `idempotent_replay: false` and a fresh `receipt_id`. Inspect the receipt log: the row's `idempotency_key` equals `K1` and `originating_principal` equals P's principal id.

**Positive (no key):** Producer P submits without `Idempotency-Key`. Response is 202 with `idempotent_replay: false` and a fresh `receipt_id`. The row's `idempotency_key` is NULL.

### TEST-002: Invalid key values rejected with 400

**Validates:** [[#REQ-001]], [[#NFR-001]]

**Negative-input:** Submissions with the following `Idempotency-Key` header values are each rejected with 400 and the `invalid-idempotency-key` problem-json body:
- Empty string (`""`)
- 256-byte ASCII string
- String containing a control character (e.g., `\x01`)
- String containing whitespace (`"foo bar"`)
- String containing non-ASCII bytes (`"café"` — UTF-8 encoding includes 0xC3 0xA9, both above the 0x7E ceiling)

**Negative-output:** Verify no receipt row was created for any of the rejected requests.

### TEST-003: Concurrent submission with same key creates only one receipt

**Validates:** [[#REQ-002]]

**Positive (property-based):** N concurrent submissions from the same principal with the same `Idempotency-Key: K`. After all complete: exactly one receipt row exists with `idempotency_key = K`; N - 1 responses report `idempotent_replay: true` and the same `receipt_id`; the body of the original submission (not any of the retries' bodies) is the one persisted.

**Negative-output:** Verify no scenario produces two receipt rows for the same key.

### TEST-004: Same-principal retry returns existing receipt

**Validates:** [[#REQ-003]] case 1, [[#REQ-004]]

**Positive:** Producer P submits with `Idempotency-Key: K`. Response is 202, `receipt_id = R`, `idempotent_replay: false`. P submits identical request with same `Idempotency-Key: K`. Response is 202, `receipt_id = R` (same), `idempotent_replay: true`, status field reflects R's CURRENT state at second-call time (which may have advanced past "pending" if dispatch happened in between).

**Positive (later state):** After P's first submission, wait until R is dispatched (status becomes something other than "pending"). P retries. Response carries the new state, not the original "pending."

### TEST-005: Cross-principal collision returns 409

**Validates:** [[#REQ-003]] case 2

**Positive:** Producer P1 submits with `Idempotency-Key: K` — receives 202 with receipt R1. Producer P2 (different principal) submits with same `Idempotency-Key: K` — receives 409 with the body specified in REQ-003. P1's receipt R1 remains intact, queryable, and accessible to P1.

**Negative-output:** Verify P2's 409 response body contains exactly `{type, status: 409, title: "idempotency-key-conflict"}` — NO `receipt_id`, NO `originating_principal`, NO state, NO other fields.

### TEST-006: Cross-principal collision is not exploitable for receipt enumeration

**Validates:** [[#REQ-003]] case 2 information-disclosure property

**Negative-output:** Producer P1 submits a sequence of N receipts with keys K1, K2, ..., KN. Producer P2 probes by submitting with each of the same keys K1..KN. For each, P2 receives a 409 with the standard body. Across N attempts, P2 obtains zero information about P1's receipts beyond "these N keys are taken somewhere." Specifically: P2 cannot recover any `receipt_id`, cannot distinguish P1's receipts from any other principal's receipts, and cannot determine the state of any of P1's receipts via this channel.

(This is a security property; the test framework verifies the absence of leaked information by comparing 409 response bodies byte-for-byte to the documented constant.)

### TEST-007: 202 response shape on new acceptance

**Validates:** [[#REQ-004]]

**Positive:** Submit a new request. Response is 202 with:
- JSON body containing exactly `{receipt_id, seq, status, capability, idempotent_replay}` (and optionally `dispatched_to`)
- `idempotent_replay` is `false`
- `Location` header equal to `/receipts/v1/<receipt_id>`
- NO long-cache `Cache-Control` header (V1; see NFR-002)

### TEST-008: 202 response shape on idempotent replay

**Validates:** [[#REQ-004]]

**Positive:** Submit, then retry with same key. Second response is 202 with:
- Same `receipt_id` as the first response
- `idempotent_replay` is `true`
- `status` reflects the receipt's current state (may differ from first response if dispatch progressed)
- Same `Location` header as the first response
- NO long-cache `Cache-Control` header

### TEST-009: Replay reflects later receipt state, not original

**Validates:** [[#REQ-003]] case 1 current-state requirement

**Positive (dispatched):** Producer P submits with `Idempotency-Key: K`. Receipt R is dispatched to agent A; response 1 carries `status="pending"` or `status="dispatched"` and `dispatched_to=A`. **Without** invoking a terminal, P retries with the same key. Response 2 carries the same `receipt_id` and `dispatched_to=A`; `status` is either `"pending"` or `"dispatched"` consistent with R's actual state.

**Positive (terminal):** Drive R to terminal state (a `reply` or `error` row written via `cbcl-storage:append-terminal` or via the agent's WS path). P retries. Response carries `status="terminal"` and `dispatched_to` reflects the agent that handled R.

**Positive (undispatched) — DEFERRED:** This case ("submit with no agent available; receipt persists in `pending` state pending future agent registration") is **unreachable under V1's architecture**. V1's no-agent path returns `capacity-exceeded` *without* creating a receipt row (the idempotency claim happens inside `record-and-send`, which is skipped on the no-agent path). A future capacity-pending architecture that persists the row before agent assignment would activate this case; for V1 the assertion to make is the negation (`replay-reflects-pending-state` test in `cbcl-idempotency-tests.lfe`).

**Negative-output:** Verify no replay response returns hardcoded placeholder values (`status="pending"` while R is terminal; `capability="replay"`; `dispatched_to="unknown"`). The fields must reflect storage reality.

### TEST-010: Meta requests ignore Idempotency-Key

**Validates:** [[#Scope]] meta exclusion

**Positive:** Submit `(meta (teach @router (define test-d (cbcl) @author)))` with `Idempotency-Key: K-meta`. Submit identical meta request with same key from same principal. Both submissions are processed independently (both produce fresh receipts; neither response carries `idempotent_replay: true`). The key is NOT recorded in the idempotency index.

**Negative-output:** Submit `(meta (teach ...))` with `Idempotency-Key: K-meta`. Then submit an **ask** with the same `K-meta`. The ask SHOULD succeed as a fresh submission — the prior meta request did not claim the key, so it's free for the ask path.

---

## Observability

### OBS-001: Dedup-lookup latency

**Metric:** Histogram. `cbcl_router.idempotency.lookup_latency_ms`

**Use:** Verify NFR-003 under production load; detect performance regressions if the receipt log grows large.

**Trace:** [[#NFR-003]]

### OBS-002: Idempotency outcomes

**Metric:** Counter. `cbcl_router.idempotency.outcome_total{outcome=<fresh|replay|cross_principal_conflict|invalid>}`

The four outcomes:
- `fresh`: new key seen, receipt created
- `replay`: same-principal retry, returned existing receipt
- `cross_principal_conflict`: 409 returned
- `invalid`: header value rejected at validation (REQ-001)

**Use:**
- `replay` count signals producers' retry behaviour — high values mean producers are retrying often, possibly due to upstream flakiness.
- `cross_principal_conflict` should be near zero under normal operation; non-zero is either an attacker probing or a misconfigured producer reusing keys.
- `invalid` should be near zero; non-zero signals SDK bugs or hand-rolled producer clients with broken key generation.

**Trace:** [[#REQ-003]], [[#REQ-001]]

---

## Open Questions

### OQ-001: Body comparison on key match

When a producer retries with the same `Idempotency-Key` but a DIFFERENT request body, what should the router do?

- *Stripe's behaviour:* Return 422 Unprocessable Entity with a "key was reused with different parameters" message. Forces producers to either fix the key or fix the body.
- *Permissive (V1 default in this spec):* Treat the second body as irrelevant; return the existing receipt's state with `idempotent_replay: true`. The original body persists; the retry's body is discarded silently.

The permissive option matches REQ-003 as written and is simpler to implement. The Stripe option provides stronger correctness guarantees against producer bugs (you've accidentally reused a key for unrelated work) but requires storing a fingerprint of every original body for comparison on every retry — modest cost but real.

**Decision:** V1 takes the permissive option. Producers are responsible for not reusing keys across unrelated work; the router trusts the key's uniqueness claim. A follow-up specification could add body-fingerprint comparison if real producer bugs demonstrate the need.

### OQ-002: Maximum receipt-log retention as an upper bound on key validity

REQ-005 ties key retention to receipt-log retention. The receipt log's retention policy is currently "forever (in ETS, until restart)" and will be defined by [[SPEC-041-message-persistence]] follow-up work.

If the eventual retention policy is, e.g., "keep receipts for 90 days," then idempotency keys are valid for at most 90 days. A producer's local cache (NFR-002 hints at 24 hours) is shorter than this lower bound, so producers won't naturally see a "key was valid but now isn't" failure mode in practice — but the question is worth flagging in case a deployment ever sets aggressive retention.

**Decision:** Defer. V1 retention is "forever (in current implementation memory)" and SPEC-041 will revisit. No action required in this specification.

### OQ-003: Idempotency for the agent-side WebSocket protocol

Agents also send frames to the router (terminals, progress tells, dialect teaches, etc.) and could in principle benefit from idempotent semantics for retries on flaky WebSocket connections. The current spec covers only the producer-side HTTP endpoint.

Most agent-side frames are already idempotent by construction:
- Terminal frames are guarded by the lease-holder check (proposed in [[SPEC-010-pull-based-dispatch]], parked); even without leases, a duplicate terminal for an already-terminal receipt would be a state-machine no-op.
- Progress tells are append-only; duplicates are wasteful but not unsafe.
- Dialect teaches are content-addressed via SHA-256 digest; duplicates collapse naturally.

**Decision:** Out of scope for this specification. Agent-side WebSocket idempotency is an open question for a future specification if real flakiness patterns demonstrate the need.

---

## Migration Path

The implementation work is small enough to ship as a single change set:

1. **Add the schema fields.** Extend the receipt-storage module (`cbcl-storage.lfe`) to accept and persist `idempotency_key` and `originating_principal` alongside the existing receipt fields. Maintain an in-process ETS-backed unique-index table keyed by `idempotency_key`.
2. **Add the lookup path in the dispatcher.** Before persisting a new receipt, query the index. On hit, branch into the same-principal-replay or cross-principal-collision path per REQ-003.
3. **Wire the header through ingress.** `cbcl-ingress-handler.lfe` already extracts the header (line 39); validate it per REQ-001 and pass to the dispatcher's `submit/4`.
4. **Update the response shape.** Add `idempotent_replay`, `status`, and `Location` to the 202 path; add the 409 path with the documented problem-json body. NO long-cache `Cache-Control` under V1 (NFR-002 v0.2.0).
5. **Update the documentation in [[docs/HTTP-API]].**
6. **Tests.** TEST-001 through TEST-008 as specified, plus property-based concurrency testing (TEST-003) to verify the index's atomicity guarantee.

Estimated effort: 2-3 days of focused work for an engineer familiar with the codebase. No new dependencies, no new processes, no Mnesia or other substrate changes required. The work is local to `cbcl-storage.lfe`, `cbcl-dispatcher.lfe`, `cbcl-ingress-handler.lfe`, and the test suite.

**Future-compatibility:** The schema fields, lookup behaviour, and response shape are all stable across the eventual SPEC-041 Mnesia transition. The only thing that changes is the implementation of the unique-index — from an in-process ETS sidecar to a Mnesia secondary index — with no observable behaviour change.
