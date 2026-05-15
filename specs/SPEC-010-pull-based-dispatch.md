---
id: SPEC-010
title: Pull-Based Dispatch with Lease-Based Redispatch and Idempotent Submission
status: draft
version: 0.1.0
date: 2026-05-15
author: Anuna Research (https://anuna.io)
depends-on:
  - SPEC-006 (cbcl-sdk-architecture)
  - SPEC-009 (dialect-distribution)
  - SPEC-041 (message-persistence)
related:
  - PROTO-001 (USDD agent protocol)
  - cbcl-rs/specs/SPEC-002-structural-contracts.md (canonical message grammar)
target: existing crate `cbcl-router`
---

# SPEC-010: Pull-Based Dispatch with Lease-Based Redispatch and Idempotent Submission

> **Status:** Draft. Current implementation in `apps/cbcl_router/src/cbcl-dispatcher.lfe` is push-based with no leases, no redispatch on failure, no admission control beyond "no agent advertises this dialect → 429", and no idempotency-key honouring at the dispatcher (the header is read at ingress but never threaded through). This specification defines the dispatch flow the substrate needs once agents are conversational resources (busy for the duration of a multi-turn interaction) rather than stateless request-handlers.

## Problem

The [[CBCL Router]] today routes every inbound ask synchronously through the [[cbcl-dispatcher]] [[gen_server]], which selects an agent by least-loaded count over a `tab2list` scan of the agent registry and pushes the ask via `erlang:send/2` to the agent's WebSocket process pid. This shape has worked for the request-handler model — an agent advertises a dialect, the dispatcher hands a frame, the agent replies, the receipt is closed. It does not survive contact with the [[Conversational Agent]] model the protocol now supports.

Three concrete deficiencies surface as soon as agents become busy-for-the-conversation:

1. **No admission control under saturation.** The current `{error, capacity-exceeded}` branch fires only when no agent advertises the requested dialect at all. There is no distinction between "no eligible agent" and "every agent is currently in a conversation." Producers receive a misleading 429 that conflates two operationally distinct conditions. Under bursty load there is no signal at all — the dispatcher's gen_server mailbox absorbs the burst implicitly until `gen_server:call` timeouts begin firing, at which point producers see opaque 500-class errors.
2. **No redispatch on failure.** Once a frame is `erlang:send`-ed to an agent's WebSocket pid, the dispatcher records a row in the `cbcl-inflight` [[ETS]] table and forgets. If the agent's WS process crashes, the [[Process Monitor]] in `cbcl-agent-registry` drops the agent's registry row — but the in-flight row remains as an orphan and the work is silently lost from the producer's perspective. The producer holds a `receipt_id` that will never receive a terminal.
3. **Idempotent retry is unsafe.** The ingress handler reads the `Idempotency-Key` header but never threads it to the dispatcher (`cbcl-ingress-handler.lfe:39`). A producer that retries because of a network blip can therefore cause the same work to be dispatched twice. With redispatch added (as needed for #2) the problem compounds: a partially-completed work item could be re-presented to a fresh agent, executed again, and produce two terminals for one logical operation.

The fix touches three layers — admission, dispatch, redispatch — and they share a common substrate: a [[Receipt]] resource carrying enough state to be observed, leased, expired, and redispatched without the dispatcher holding any session-level memory of the work in flight. That substrate is what this specification defines.

The architectural posture is informed by two converging references:

- **[[Principled Design Of The Modern Web Architecture]]** ([[Fielding]] & [[Taylor]], 2000) — specifically the [[Statelessness]] and [[Layered Systems]] constraints. The router holds resource state of named resources (receipts, agents) but never session state about ongoing client relationships. The lease lives on the receipt, the readiness flag lives on the agent, neither lives in the dispatcher's process memory.
- **[[Programming Erlang Second Edition]]** ([[Armstrong]], 2013) and the surrounding [[OTP]] tradition — specifically [[Let It Crash]], [[Supervision Tree]], [[Link and Monitor]], and the [[gen_stage]] demand-driven pattern. The dispatcher becomes a thin coordinator over [[Mnesia]] rows; per-conversation state lives in those rows, not in per-conversation processes; failure detection uses [[BEAM Monitor]] for the fast path and a lease-deadline [[Sweeper]] for the slow path.

These two traditions agree on the shape of the answer: persistent named resources, demand-driven consumers, atomic state transitions on the resources themselves, no session memory in the broker. The remainder of this specification is the concrete instantiation.

## Scope

**In scope:**

- The [[Receipt]] resource state machine: `pending` → `leased` → (`terminal` | `pending` on lease expiry / dispatcher disconnect) → optional `dead-letter`.
- The [[Pull-Based Dispatch]] protocol: `(meta (ready :dialects ...))` frames from agents, atomic claim of one pending receipt per ready frame, optional `:ready true` piggyback on terminals as a latency optimisation.
- [[Lease]] semantics: acquisition on dispatch, extension by heartbeat or any inbound progress frame from the lease holder, expiry on deadline, release on terminal.
- Idempotent submission: producer-supplied [[Idempotency Key]] threaded from ingress through to receipt-row creation, with globally-unique-with-owner-tracking semantics and 409 on cross-principal collision.
- Bounded admission: per-dialect and per-(principal, dialect) pending-queue depth caps, with 429 + `Retry-After` on overflow.
- Dual-path redispatch: fast path via [[BEAM Monitor]] `DOWN` for live WS-process death; slow path via lease-deadline sweeper for wedged-but-connected agents.
- Bounded redispatch: per-receipt retry counter, transition to dead-letter on cap.
- Agent readiness as a resource attribute of the [[Agent Registry]] row, not as session state in the dispatcher.

**Out of scope:**

- Replacement of [[SPEC-041]]'s pluggable storage interface. This specification depends on SPEC-041 being implemented with a transactional backend ([[Mnesia]] in practice) — receipt-state transitions require atomic update primitives that the in-memory [[ETS]] backend cannot provide for multiple concurrent claimants. SPEC-041 is therefore a hard prerequisite for V1.
- Per-conversation worker processes. An [[OTP]] idiom worth flagging but explicitly rejected here in favour of stateless-coordinator-plus-row-state. See [[#ADR-006]].
- Exponential backoff between redispatches. Redispatch is triggered by agent-ready events, not by a fixed schedule, so the natural cadence is bounded by agent-pull frequency. See [[#ADR-007]].
- Operator-initiated manual redispatch of dead-lettered receipts. A future affordance; not in V1.
- Cross-router federation. The design is federation-ready by construction (every state-bearing artefact is a named addressable resource) but no concrete multi-router topology is specified here.
- Replacement of the existing [[Shared-Secret Bearer]] authentication. Auth is orthogonal; the principal identity that authentication produces is the input to the idempotency-key owner-tracking logic.

## Users and use cases

### Producer (external agent submitting work)

**Goals:** Submit an ask, receive a durable [[Receipt]] handle, retry safely on network failure without risking duplicate execution, observe receipt progress through a stable URI, distinguish "still pending an agent" from "actively being worked on" from "completed" from "failed permanently."

**Constraints:** May be a thin HTTP client, an LFE/Erlang application, a CLI tool, or another agent. Must operate over commodity HTTP with standard idempotency conventions. Cannot be assumed to maintain durable per-request state across its own restarts — the [[Idempotency Key]] is the only signal that survives a producer crash.

**Key affordance:** `POST /ingress/v1/messages` with `Idempotency-Key: <opaque-token>` returns 202 + receipt URI on first submission and the same 202 + same receipt URI on every retry from the same principal. Producer SDKs cache the response keyed by idempotency-key to avoid unnecessary wire traffic.

### Connected agent (worker performing dialect-scoped work)

**Goals:** Receive work only when ready, hold one or more conversations to completion without being asked to handle additional work concurrently (default `:max-concurrency 1`), heartbeat during long-running operations to retain the lease, terminate cleanly on completion or error.

**Constraints:** Single WebSocket connection per session. Agent process state is in-memory; a process crash forfeits any in-progress conversation (the lease times out and the work redispatches). May reconnect with the same `agent-id` but the WS process pid differs across reconnects; old in-flight rows from the dead session must not affect the new session.

**Key affordance:** `(meta (ready :dialects (X Y)))` advertises readiness for a set of dialects. Router replies with at most one ask frame, or nothing if the pending queue is empty for those dialects. Agent loops: ready → receive ask → work (with periodic `(meta (heartbeat :receipt R))` if work exceeds heartbeat cadence) → terminal → ready.

**Reference embodiment:** [[hark]] is the canonical agent client — a Rust per-user daemon that holds one router WebSocket *per `hark init`-created agent handle*. From the router's perspective each handle is a distinct agent-id; the daemon multiplexes locally between handles and CLI invocations but does not aggregate handles onto a single WebSocket. Per-handle `:max-concurrency 1` therefore matches hark's current architecture: a `hark recv`-driven worker handles exactly one conversation at a time and signals ready when its CLI emits the terminal. Other agent embodiments (in-tree LFE agents, bespoke external agents) may choose different multiplexing strategies; the protocol does not require hark's specific shape.

### Operator

**Goals:** Tune queue depth and lease parameters per deployment, observe queue depth and dead-letter rate, manually inspect dead-lettered receipts, configure per-dialect overrides for long-running operations.

**Constraints:** Configuration happens at deployment time via application config or runtime configuration endpoints. Per-dialect overrides are declared as part of the dialect definition (an extension to [[SPEC-009]] payload, kept additive so existing dialects continue working with defaults).

**Key affordance:** Metrics endpoints exposing pending-queue depth, lease-lifetime distributions, redispatch counts, dead-letter rates, idempotency collision rates. Operator-visible alarms for sustained queue depth, sustained dead-letter rate.

---

## Architectural Decisions

### ADR-001: Pull-based dispatch with explicit ready frames

**Decision:** Agents signal readiness via explicit `(meta (ready :dialects ...))` frames. The router does not push work to agents that have not most-recently signalled ready. A terminal frame MAY carry `:ready true` as a piggyback signal for the next cycle.

**Alternatives considered:**

- *Push-based dispatch over least-loaded selection (current implementation).* Rejected because the busy/idle state of a conversational agent is binary, not continuous, and "least-loaded" degenerates to first-fit under realistic load. More importantly, pushing to an agent whose [[WebSocket]] is open but whose process is wedged silently loses work; the symmetric pull model makes wedged agents observable (they stop pulling).
- *Credit-based dispatch with `:max-concurrency` declared at hello.* Rejected for V1 but left as a backward-compatible extension. The trade-off is that credit-based makes wedged-but-WS-alive agents indistinguishable from idle agents (the credit counter says they have headroom; the process state says they don't). Explicit-ready makes the agent's claim about its own state observable as a frame, which is debuggable from a wire capture. We can add `:max-concurrency k` later as an opt-in for genuinely multiplexing agents.
- *Long-poll pull (`(meta (pull :wait T))` blocking until work arrives).* Rejected because holding pull frames in dispatcher memory recreates the session-state problem at the pull layer instead of the ask layer.

**Why this is the right shape:**

- The constraint "agent unavailable during active conversation" is exactly the transition the protocol needs to communicate; encoding it as an explicit frame matches the semantics. Credit accounting hides the transition behind a number.
- Strictly more conservative than credit-based: a `:max-concurrency`-capable agent can be emulated by an explicit-ready agent that re-sends ready after every terminal. The reverse is not true.
- Aligned with [[Statelessness]]: the ready frame is self-describing; the router does not retain memory of past ready frames beyond writing the corresponding attribute on the [[Agent Registry]] row.
- Aligned with [[gen_stage]] / [[Programming Erlang Second Edition]] demand-driven concurrency: consumers (agents) ask for events from producers (the router as queue over [[Mnesia]]).

**Trade-off accepted:** One additional round-trip of latency between terminal and next-ask for an actively-cycling agent, mitigated by the `:ready true` piggyback affordance on terminals.

**Trace:**
- [[#REQ-001]]
- [[#REQ-002]]
- [[#CON-002]]
- [[Statelessness]]
- [[Pull-Based Dispatch]]

### ADR-002: Receipt log IS the queue

**Decision:** Pending asks live as rows in the [[Receipt Log]] in state `pending`. There is no separate queue data structure. Dispatch is a state transition `pending → leased` on the receipt row. Redispatch is a state transition `leased → pending` triggered by lease expiry or agent disconnect.

**Alternatives considered:**

- *Separate in-memory ETS queue.* Rejected because it duplicates state with the receipt log, loses on restart, and requires consistency-maintenance code between the two stores.
- *Separate Mnesia queue table.* Rejected for the same duplication reasons; the receipt row already exists by the time dispatch happens (per [[SPEC-041]] REQ-001 the receipt is persisted before the 202 returns), so adding a second table buys nothing.
- *Per-dialect process holding a queue.* OTP-idiomatic but recreates per-dialect session state and complicates the SPEC-041 persistence story (the queue would have to be replicated to storage anyway).

**Why this is the right shape:**

- The receipt is a named, addressable [[Resources|resource]] with a URI (`/receipts/v1/<id>`). Pending vs. leased vs. terminal is state of that resource — pure [[Resource State]], not session state. Aligns with [[Statelessness]].
- The HTTP 202 + receipt-URI pattern is the [[Layered Systems|REST-canonical]] representation of "accepted, processing not yet complete" (RFC 7231 §6.3.3). The receipt-log-as-queue is the textbook implementation.
- Durability is free: persistence requirements are inherited from SPEC-041 — every guarantee made for receipts applies to pending queue entries.
- Intermediary-friendly: a federated downstream router can mirror the receipt log and become a puller against it without protocol changes.

**Trade-off accepted:** Queue scans become storage queries rather than in-memory operations. Mitigated by an index on `(dialect, state, created_at)` so "oldest pending row for dialect X" is O(log n) rather than O(n). On [[Mnesia]] this is a secondary-index lookup with built-in ordering by sort key.

**Trace:**
- [[#REQ-003]]
- [[#REQ-010]]
- [[#CON-005]]
- [[SPEC-041]] (storage substrate)
- [[Resource State]]

### ADR-003: Lease as a field of the receipt resource

**Decision:** The lease is two fields on the receipt row: `lease_holder` (agent-id and WS-process pid) and `lease_expires_at` (monotonic timestamp). Acquisition is part of the `pending → leased` transaction; extension is a write to `lease_expires_at`; release is the transition to `terminal`; expiry is detected by the [[Sweeper]] scanning for `state=leased AND lease_expires_at < now`.

**Alternatives considered:**

- *Lease as a separate table indexed by receipt-id.* Rejected because it splits the receipt's state across two storage primitives without operational benefit. Every read of a receipt's status would need a join.
- *Lease held only in dispatcher memory.* Rejected outright because it is session state — does not survive dispatcher restart, not observable to intermediaries.

**Why this is the right shape:**

- Co-locates all receipt-resource state. A single Mnesia transaction can transition `pending → leased` and write the lease fields atomically.
- Failure-tolerant: a dispatcher restart finds existing leases on receipts and either honours them (if the lease holder is still alive — checked via [[BEAM Monitor]]) or sweeps them (if the holder is dead, the lease is already expired in semantics if not yet in clock time).
- Observable: an operator querying a receipt's status sees its lease state directly, no separate join required.

**Trace:**
- [[#REQ-005]]
- [[#REQ-006]]
- [[#REQ-007]]
- [[#REQ-008]]
- [[#CON-005]]

### ADR-004: Agent readiness as an attribute of the agent registry row

**Decision:** The [[Agent Registry]] row gains a `ready` boolean (or `ready_at` timestamp for freshness). `(meta (ready))` sets it; successful dispatch clears it; agent disconnect drops the row entirely.

**Alternatives considered:**

- *Per-dialect waiting list of ready agents in dispatcher memory.* The natural OTP / queueing implementation, but it is session state by Fielding's definition (dispatcher remembers something about the agent's recent action between unrelated requests). Rejected for the same reasons ADR-002 rejects a separate queue.
- *Server forgets — agent must re-send ready after every empty response.* Strictly stateless, but creates a polling storm proportional to idle agent count × poll frequency and adds full poll-interval latency to dispatch when the queue is empty at ready time.

**Why this is the right shape:**

- The agent is already a resource in the registry. Adding `ready` is identical in shape to the existing `dialects` field — incremental, observable, federation-mirrorable.
- Symmetric scanning: a producer ask arrives → scan agents for `ready=true AND dialect_match`. An agent ready arrives → scan receipts for `pending AND dialect_match`. Same operation pattern in both directions; same indexes.
- Restart-recoverable: on dispatcher restart, all agents re-hello and re-send ready when next idle. The state converges in one heartbeat interval without any stored memory of pre-restart ready state.

**Trade-off accepted:** The agent's `ready` flag is technically more state than a stateless server would hold. Justified because the alternative (option A above) is materially worse for latency and load, and because the flag is resource state of a named resource, not session state of a connection.

**Trace:**
- [[#REQ-011]]
- [[#CON-005]]

### ADR-005: Idempotency keys are globally unique with owner tracking

**Decision:** The [[Idempotency Key]] is a single global namespace. Each receipt row records the originating principal alongside the key. Retries by the same principal collapse to the original receipt; submissions from any other principal with a colliding key receive HTTP 409 with no further detail in the response body.

**Alternatives considered:**

- *Per-principal namespace.* Standard pattern (Stripe, AWS). Rejected because the producer SDK already has to generate sufficiently-unique keys to avoid intra-principal collisions, so the marginal cost of generating globally-unique-quality keys (UUIDv4 / random tokens) is zero. The benefit is a simpler router-side lookup model and no need to thread principal identity into every dedup query.
- *Per-(principal, dialect) namespace.* Tighter scope than per-principal but adds dialect to every dedup lookup. Rejected as gratuitous complexity.
- *Globally unique without owner tracking.* Rejected because it would let any producer probe for the existence of any other producer's receipts by submitting with a guessed key and observing whether the response is 202 (new) or 200 (existing). The owner-tracking version returns 409 to non-owners, leaking only "this key is taken somewhere" — strictly less information.

**Why this is the right shape:**

- Routers can build a single `idempotency_key → receipt_id` index that is principal-free at the lookup level; principal check is a secondary verification on the matched row.
- Compatible with the IETF Idempotency-Key Header draft semantics.
- Producer SDKs can use UUIDv4 with no router-side namespacing logic. Birthday-collision probability across two well-behaved producers is astronomical.

**Trade-off accepted:** A misbehaving producer using counter-style (`req-1`, `req-2`) idempotency keys will collide with other counter-style producers. Mitigated by SDK guidance: every published producer SDK generates random tokens; documentation strongly recommends the same for custom integrations; the 409 response surfaces the issue quickly in development.

**Trace:**
- [[#REQ-003]]
- [[#REQ-004]]
- [[#CON-001]]

### ADR-006: Sweeper over Mnesia, not process-per-conversation

**Decision:** Lease expiry is detected by a single periodic sweeper process scanning the receipt log for `state=leased AND lease_expires_at < now`. Each active conversation has no dedicated BEAM process beyond the agent's WS handler (which exists regardless).

**Alternatives considered:**

- *One BEAM process per active conversation, supervised under a `simple_one_for_one` supervisor.* The OTP-idiomatic approach. The per-conversation worker holds the lease, runs the heartbeat timer, manages redispatch on its own crash. Operationally elegant: `:observer` shows every active conversation as a process; per-conversation invariants live in one place; crashes are killable individually.

**Why we picked the sweeper:**

- The per-conversation-process pattern reintroduces session state in BEAM clothing: the worker's process state IS the conversation's lease state, even though it could equally well be a Mnesia row. Strict statelessness pushes us toward "the row is the truth, no process needed."
- O(1) processes regardless of conversation count. Scales cleanly to many concurrent idle long-lived conversations (the workload [[CBCL]] targets).
- Restart-trivial: sweeper crash → supervisor restarts → next tick scans the table → no state is lost because state was never in the sweeper.
- Federation-ready: a downstream router cannot proxy a per-conversation process; it can mirror a Mnesia row.

**Trade-off accepted:** Lower operational observability — there is no per-conversation process to `:observer` or trace. Mitigated by the receipt URI being a stable handle to inspect any conversation's lease state directly, and by per-conversation tracing being implementable as a logging hook on receipt transitions if a need arises later.

**Trace:**
- [[#REQ-008]]
- [[#NFR-003]]
- [[Sweeper]]
- [[Statelessness]]
- [[Programming Erlang Second Edition]]

### ADR-007: Dual-path redispatch — BEAM monitor (fast) + lease sweeper (slow)

**Decision:** Failure detection runs on two independent paths.

- **Fast path:** BEAM `monitor` on every leased agent's WS pid. On `'DOWN'`, atomically transition all receipts where `lease_holder.pid = dead_pid` from `leased` back to `pending` and increment their `redispatch_count`. Detection latency under 100ms typical.
- **Slow path:** A sweeper process ticking every 5s scans for `state=leased AND lease_expires_at < now` and applies the same transition. Detection latency bounded by sweeper tick + lease overshoot beyond `now`.

**Alternatives considered:**

- *Sweeper only.* Rejected because it adds up to 5s of latency to detecting crashed WS processes, which is the common-case failure mode and one BEAM detects natively in microseconds.
- *BEAM monitor only.* Rejected because it cannot detect wedged-but-WS-alive agents (the process is technically alive; no DOWN fires). Such agents would hold leases indefinitely.

**Why this is the right shape:**

- The two paths cover orthogonal failure modes. Hard crashes / disconnects → monitor. Soft hangs / GC pauses / deadlocks → sweeper.
- Sweeper cadence can be relatively coarse (5s) because the common case is already covered by the fast path. This keeps sweeper load light.
- Composes with [[Link and Monitor]] semantics already in `cbcl-agent-registry.lfe`. No new failure-detection primitive needed.

**Trade-off accepted:** Two failure-detection paths to test. Mitigated by tests for each independently and a property-based test asserting that a leased receipt always eventually transitions away from `leased` (to either `terminal` or back to `pending`).

**Trace:**
- [[#REQ-007]]
- [[#REQ-008]]
- [[#NFR-003]]
- [[#NFR-004]]
- [[BEAM Monitor]]

### ADR-008: No exponential backoff between redispatches

**Decision:** Redispatch is triggered by the next agent-ready event matching the receipt's dialect. There is no fixed delay or backoff schedule between redispatches.

**Alternatives considered:**

- *Exponential backoff with jitter (Temporal-style).* Rejected because our redispatch trigger is "an agent is ready," not a wall-clock schedule. Adding backoff would stall agents that ARE ready, wasting capacity, in service of a delay we don't need (the redispatch counter cap protects against poison-message loops on a much shorter horizon than backoff would).

**Why this is the right shape:**

- The cadence of redispatch is naturally bounded by agent-pull frequency. In a healthy system, redispatches happen as fast as a fresh agent says ready; in a poisoned system, the redispatch counter caps total attempts in 1-3 ready-cycles.
- Simpler operator model: max-redispatch is the only knob; producers don't need to reason about backoff windows.

**Trade-off accepted:** None significant. The space of "what if exponential backoff would help" reduces to "what if we need to slow down redispatch under sustained agent failure" — answered by the per-dialect redispatch cap, which kicks in much faster than backoff would.

**Trace:**
- [[#REQ-009]]
- [[#NFR-005]]

### ADR-009: Mnesia as the V1 storage substrate

**Decision:** [[SPEC-041]]'s pluggable storage backend must be implemented with [[Mnesia]] before this specification's requirements can be met. The transactional state transitions (`pending → leased`, `leased → pending` on expiry/disconnect, `leased → terminal`) require ACID semantics across multiple concurrent claimants that [[ETS]] cannot provide without serialising every transition through a single gen_server (defeating the architecture).

**Alternatives considered:**

- *Keep ETS for receipts, gate state transitions through a gen_server.* Rejected because the gen_server becomes the throughput bottleneck the redesign is intended to eliminate. The current dispatcher already serialises through one mailbox; we are removing that constraint.
- *External database (Postgres, FoundationDB).* Rejected for V1 as overkill. Mnesia gives us local-node ACID, indexed lookup, and BEAM-native data types with no operational deployment complexity. External databases can be added as a SPEC-041 backend later.

**Why this is the right shape:**

- Mnesia is part of [[OTP]]; no operational deployment cost.
- Transactional, indexed, supports secondary indexes for the `(dialect, state, created_at)` lookup pattern.
- Distributed-ready: future multi-node deployments can replicate Mnesia tables without protocol changes.
- The [[SPEC-041]] pluggable interface accommodates this without changes — Mnesia becomes a backend like any other.

**Trade-off accepted:** Mnesia has known operational quirks (schema management, netsplit handling, fragmented tables). Mitigated by deferring multi-node deployment to a follow-up specification; V1 runs single-node where these quirks don't apply.

**Trace:**
- [[#REQ-003]]
- [[#REQ-005]]
- [[SPEC-041]]
- [[Mnesia]]

### ADR-010: Thread-affinity routing preserved under pull-based dispatch

**Decision:** Conversation continuations (frames carrying `:thread R` for an existing receipt R) are routed preferentially to the agent that most recently held R's lease, subject to readiness and dialect-match constraints. Affinity is encoded as a field on the receipt row (`last_lease_holder_agent_id`), not as session state.

**Alternatives considered:**

- *Drop thread-affinity entirely under the new model.* Rejected because it would silently regress the property tested by `thread-affinity-does-not-cross-dialect-boundary` (current `cbcl-dialect-distribution-tests.lfe:299-321`) and would force agents to rebuild conversation context from scratch on every follow-up frame in a multi-turn dialogue. Loss of working context is the operationally expensive failure mode this property prevents.
- *Sticky session via [[Cowboy]] connection routing.* Rejected because it would tie affinity to WS connection identity rather than agent identity. A hark daemon reconnecting (same agent-id, new pid) would lose affinity even though the agent identity is unchanged.
- *Producer specifies the agent-id explicitly.* Rejected because producers don't and shouldn't know the substrate's agent topology; affinity is a routing optimisation, not a manual switch.

**Why this is the right shape:**

- Affinity-as-row-field is the same architectural pattern as lease-as-row-field (ADR-003) and ready-as-registry-field (ADR-004) — every routing-relevant fact lives on a named resource, never in dispatcher process memory.
- Field semantics are simple: set on every `pending → leased` transition, never cleared. A receipt's affinity target is "the agent who most recently held this work," which is exactly the agent with the most relevant conversation context.
- Naturally composes with redispatch: if A held R, then A crashed and B picked it up, then a follow-up arrives, B is the right target — not the original A. The "most recent" semantic captures this automatically.
- Survives reconnect: hark daemon disconnects with agent-id `worker-7`, reconnects with same id and new WS pid. `last_lease_holder_agent_id = worker-7` still matches the (newly-registered) `worker-7` and affinity applies. The agent's local hark-side state has the conversation context (or doesn't — the agent's responsibility).
- Dialect-scoping prevents the bug the existing test catches: an agent advertising dialect X cannot be made to handle a follow-up in dialect Y just because it held the original receipt.

**Trade-off accepted:** Affinity is a hint, not a guarantee. If the target agent is busy at the time the follow-up arrives, the system will not block waiting for it — the follow-up goes to whichever ready agent matches the dialect. Producers requiring strict same-worker semantics must implement that at the application layer (e.g., by serialising their submissions and waiting for terminals before sending follow-ups).

**Reference to [[hark]]:** Hark's MVP explicitly states "The daemon does not track in-flight thread ids" (hark/specs/router-protocol.md L220-222). The router is the authoritative source of thread→agent mapping. This ADR formalises that contract under the new dispatch model.

**Trace:**
- [[#REQ-015]]
- [[#TEST-020]]
- [[#TEST-021]]
- [[#CON-005]]

---

## Requirements

### REQ-001: Pull-based dispatch protocol

The router SHALL dispatch a queued ask to an agent ONLY in response to an inbound `(meta (ready :dialects ...))` frame from that agent, OR in response to a producer ask submission when at least one agent has previously declared readiness for a matching dialect and has not had that readiness consumed.

The router SHALL NOT send dispatched-ask frames to agents that have not most-recently declared readiness for the relevant dialect.

A `(reply ... :ready true)` terminal frame SHALL be treated as equivalent to receiving a terminal followed immediately by a `(meta (ready :dialects D))` where D is the agent's currently-advertised dialect set.

**Trace:**
- [[#TEST-001]]
- [[#CON-002]]
- [[#CON-003]]
- [[#ADR-001]]

### REQ-002: Ready signal as agent resource state

The router SHALL maintain a `ready` attribute on each registered agent's row in the [[Agent Registry]]. The attribute SHALL be set to `true` upon receipt of `(meta (ready ...))` from that agent and SHALL be set to `false` atomically with successful dispatch of a queued ask to that agent.

The router SHALL NOT maintain any per-agent waiting-list or readiness state outside the agent registry row.

When a producer ask arrives for dialect D and at least one agent in the registry has both `ready=true` and `D ∈ dialects`, the router SHALL atomically (a) mark the agent `ready=false`, (b) transition the receipt to `state=leased` with the agent as `lease_holder`, and (c) send the dispatch frame to the agent. All three operations SHALL succeed or none SHALL.

**Trace:**
- [[#TEST-002]]
- [[#CON-002]]
- [[#CON-005]]
- [[#ADR-004]]

### REQ-003: Idempotent submission with global key namespace

The router SHALL extract the `Idempotency-Key` header value from inbound submissions and persist it as a field of the resulting receipt row. The router SHALL maintain a unique index on `idempotency_key` across the receipt log.

On a subsequent submission carrying an `Idempotency-Key` matching an existing receipt row, the router SHALL:

1. If the submitting principal matches the receipt's `originating_principal` field: return HTTP 202 with the existing receipt URI and the receipt's current state. Do NOT create a new receipt row. Do NOT dispatch the inbound payload.
2. If the submitting principal does NOT match: return HTTP 409 Conflict with `application/problem+json` body containing only `{type, status: 409, title: "idempotency-key-conflict"}`. Do NOT disclose the existing receipt's id, principal, or state.

A submission without an `Idempotency-Key` header SHALL be processed as a new submission without any deduplication check, and the resulting receipt row SHALL have `idempotency_key = NULL`.

**Trace:**
- [[#TEST-003]]
- [[#TEST-004]]
- [[#CON-001]]
- [[#ADR-005]]

### REQ-004: Cross-principal collision returns 409

When an inbound submission carries an `Idempotency-Key` that matches an existing receipt row whose `originating_principal` differs from the submitting principal, the router SHALL return HTTP 409 with the body described in REQ-003. The response SHALL NOT include any information about the existing receipt beyond the fact that a conflict exists.

**Trace:**
- [[#TEST-004]]
- [[#CON-001]]
- [[#ADR-005]]

### REQ-005: Receipt resource state machine

Every receipt row SHALL be in exactly one of the following states at any time:

| State | Meaning |
|-------|---------|
| `pending` | Submission accepted, persisted, awaiting dispatch. No lease. |
| `leased` | Dispatched to an agent. `lease_holder` and `lease_expires_at` populated. |
| `terminal` | Agent has returned a terminal frame (reply or error). No lease. |
| `dead-letter` | Redispatch count exceeded the cap. No lease. Never re-enters queue. |

The only permitted transitions are:

- `pending → leased` (on dispatch — REQ-002)
- `leased → terminal` (on terminal frame from lease holder — REQ-005a)
- `leased → pending` (on lease expiry or holder disconnect, IF `redispatch_count < max_redispatch` — REQ-007, REQ-008)
- `leased → dead-letter` (on lease expiry or holder disconnect, IF `redispatch_count >= max_redispatch` — REQ-009)

All transitions SHALL be atomic with respect to concurrent observers. Any read of a receipt row SHALL observe exactly one of the four states above, never an intermediate.

**REQ-005a:** A terminal frame from a principal that is NOT the current `lease_holder` SHALL be rejected: the frame's contents are persisted to the receipt log (as audit) but no state transition occurs. This prevents a stale-session agent from corrupting receipt state after a reconnect rebound the work.

**Trace:**
- [[#TEST-005]]
- [[#TEST-006]]
- [[#CON-005]]
- [[#ADR-002]]
- [[#ADR-003]]

### REQ-006: Heartbeat extends lease

A `(meta (heartbeat :receipt R))` frame from the current `lease_holder` of receipt R SHALL extend `lease_expires_at` to `now + lease_duration_default` (NFR-001), where `lease_duration_default` MAY be overridden by the dialect's declared `lease_duration` if present.

A heartbeat from a sender that is NOT the current lease holder SHALL be silently ignored (no audit row, no state change).

Any other inbound frame from the lease holder referring to the same receipt (progress tells via `:thread`, partial replies, etc.) SHALL also extend the lease. The lease is "any sign of life from the holder."

**Trace:**
- [[#TEST-007]]
- [[#CON-004]]
- [[#NFR-001]]
- [[#NFR-002]]

### REQ-007: Fast-path redispatch on agent disconnect

When the [[BEAM Monitor]] watching an agent's WebSocket process emits `{'DOWN', _, process, Pid, _}`, the router SHALL, within 100ms of the message arrival at the registry process:

1. Scan the receipt log for rows where `state=leased AND lease_holder.pid = Pid`.
2. For each such row:
   - If `redispatch_count < max_redispatch` (NFR-005): atomically transition `leased → pending`, clear the lease, increment `redispatch_count`. Receipt re-enters the queue and is eligible for the next matching ready frame.
   - Otherwise: atomically transition `leased → dead-letter`. Record `dead_letter_reason = "max-redispatch-exceeded"`.
3. Drop the agent's registry row (per existing registry behaviour).

The 100ms bound is wall-clock; it allows for the Mnesia transaction completion under reasonable load and bounds the worst case under which a producer querying receipt status sees a stale `leased` state.

**Trace:**
- [[#TEST-008]]
- [[#TEST-009]]
- [[#NFR-004]]
- [[#NFR-005]]
- [[#ADR-007]]

### REQ-008: Slow-path redispatch on lease expiry

A [[Sweeper]] process SHALL run every `sweeper_tick_interval` (NFR-003) and execute the following operation:

1. Scan the receipt log for rows where `state=leased AND lease_expires_at < now`.
2. For each such row, apply the same atomic transition logic as REQ-007 step 2.

The sweeper SHALL operate idempotently: a row that is no longer `leased` when the sweeper attempts its transition (because REQ-007 already handled it, or because a terminal frame arrived in the same window) SHALL be a no-op.

The sweeper process SHALL be supervised by the [[cbcl-router-sup]] under a `permanent` restart strategy. A sweeper crash SHALL NOT lose any data because all state lives in Mnesia; on restart the next tick observes the same `state=leased AND lease_expires_at < now` set.

**Trace:**
- [[#TEST-010]]
- [[#TEST-011]]
- [[#NFR-003]]
- [[#ADR-006]]
- [[#ADR-007]]

### REQ-009: Bounded redispatch with dead-letter terminus

Each receipt row SHALL maintain a `redispatch_count` field, initialised to `0` on first creation and incremented atomically on every `leased → pending` transition.

When `redispatch_count` would exceed `max_redispatch` (NFR-005), the receipt SHALL transition to `dead-letter` instead of `pending`. The `dead-letter` state is terminal — the receipt MUST NOT re-enter the queue from `dead-letter` under any automatic mechanism.

The receipt status endpoint (`GET /receipts/v1/:id`) SHALL surface `dead-letter` state with `reason: "max-redispatch-exceeded"` and `attempts: N` in the response body.

**Trace:**
- [[#TEST-012]]
- [[#CON-006]]
- [[#NFR-005]]
- [[#ADR-007]]
- [[#ADR-008]]

### REQ-010: Bounded pending queue with overflow rejection

The router SHALL maintain two pending-queue depth limits, evaluated at ingress before persisting the receipt:

- `max_pending_per_dialect` (NFR-006): The total count of `state=pending` rows for any single dialect.
- `max_pending_per_principal_per_dialect` (NFR-007): The count of `state=pending` rows for a given (principal, dialect) tuple.

If a new submission would exceed either limit, the router SHALL:

1. NOT persist the receipt row.
2. Return HTTP 429 with `application/problem+json` body containing `{type, status: 429, title: "pending-queue-full", retry_after_seconds: N}` and a `Retry-After: N` HTTP header where N is `retry_after_default` (NFR-008).

The 429 response title SHALL be distinct from "no-eligible-handler" (the existing 429 returned when no agent advertises the dialect at all). Producers MUST be able to distinguish "try again, capacity will free up" from "no handler exists for this dialect, retrying will not help."

**Trace:**
- [[#TEST-013]]
- [[#TEST-014]]
- [[#CON-001]]
- [[#NFR-006]]
- [[#NFR-007]]
- [[#NFR-008]]

### REQ-011: No router-side session state for readiness or pending matching

The router process state (the dispatcher's `gen_server` state, the registry's gen_server state, the sweeper's process state) SHALL NOT contain any per-receipt or per-agent-readiness data that could not be reconstructed from the [[Mnesia]] receipt log and agent registry table.

Specifically, the dispatcher SHALL NOT maintain:

- A waiting-list of agent processes that have signalled ready but for whom no work was available
- A list of pending dispatches keyed by receipt-id
- A copy of `lease_holder` or `lease_expires_at` data outside the receipt row

This is enforced by the architectural property that a process crash (dispatcher, registry, or sweeper) followed by supervisor restart SHALL result in an operationally identical system within one sweeper-tick window — no agent must re-hello, no producer must re-submit, no in-flight conversation must restart.

**Trace:**
- [[#TEST-015]]
- [[#ADR-001]]
- [[#ADR-002]]
- [[#ADR-004]]
- [[#ADR-006]]

### REQ-012: Submission returns 202 with receipt URI

Every successful submission (whether new or an idempotency-key match) SHALL return HTTP 202 Accepted with:

- `Location` header containing the receipt URI: `/receipts/v1/<receipt_id>`
- JSON body containing `{receipt_id, status, capability, idempotent_replay: bool}`
- `Cache-Control: private, max-age=N` header allowing producer-side caching of the idempotency-key → receipt-id mapping (N = NFR-009)

The `idempotent_replay` boolean SHALL be `true` if the response is an idempotency-key match against an existing receipt, `false` if the receipt was newly created by this request. This lets producer SDKs distinguish "the work I just submitted" from "the work I previously submitted is still being tracked" without parsing receipt state.

**Trace:**
- [[#TEST-016]]
- [[#CON-001]]
- [[#ADR-002]]
- [[#ADR-005]]

### REQ-013: Dialect-scoped lease duration override

A dialect definition (per [[SPEC-009]]) MAY declare a `lease_duration_seconds` parameter. If present, this value SHALL be used as the default `lease_expires_at - now` for receipts in this dialect, in place of the router-wide `lease_duration_default` (NFR-001).

The router SHALL enforce `lease_duration_seconds ≤ lease_duration_max` (NFR-001a). Dialects declaring a longer lease SHALL be rejected at teach time with an explicit error.

**Trace:**
- [[#TEST-017]]
- [[#CON-005]]
- [[#NFR-001]]
- [[#NFR-001a]]

### REQ-014: Agent multi-dialect readiness

An agent that advertises multiple dialects MAY send `(meta (ready :dialects (X Y Z)))` to signal readiness for any of those dialects. The router SHALL match the agent against pending receipts in ANY of the listed dialects, dispatching the oldest matching receipt regardless of dialect.

If the agent omits `:dialects` from the ready frame, the router SHALL interpret this as "ready for all dialects this agent advertised at hello time."

**Trace:**
- [[#TEST-018]]
- [[#CON-002]]

### REQ-015: Thread-affinity routing for conversation continuations

When a producer ask carries a `:thread R` parameter referring to an existing receipt R, the router SHALL prefer the agent that previously held R's lease over other ready agents, subject to two scoping constraints.

**Affinity target selection.** The affinity target is the `agent_id` recorded in R's `last_lease_holder_agent_id` field (CON-005). This field is set on every `pending → leased` transition and is NEVER cleared, so it persists through completion, redispatch, and dead-letter.

**Affinity is applied iff ALL of the following hold:**

1. The affinity target is currently registered with `ready=true`.
2. The affinity target advertises the dialect of the new inbound frame (NOT necessarily the dialect of R — see scope constraint 2 below).
3. The pending queue contains a receipt for that dialect (i.e., normal selection would have picked something).

**Scope constraint 1: affinity within a single receipt.** Multiple frames carrying the same `:thread R` SHALL route to the same agent for as long as that agent meets the conditions above. This preserves multi-turn conversation context on a single worker.

**Scope constraint 2: dialect boundary.** Affinity SHALL NOT smuggle work in dialect Y to an agent that only advertises dialect X, even if that agent previously handled receipt R in dialect X and the new frame carries `:thread R`. If the affinity target does not advertise the new frame's dialect, affinity is abandoned and standard ready-set selection applies.

**Fall-through.** When affinity does not apply (target not ready, target no longer registered, target does not advertise the new dialect, or `:thread` references a receipt that has never been leased), the router SHALL use standard ready-set selection per REQ-002.

**Trace:**
- [[#TEST-020]]
- [[#TEST-021]]
- [[#CON-001]]
- [[#CON-005]]
- [[#ADR-010]]

---

## Non-Functional Requirements

### NFR-001: Default lease duration

The router-wide default lease duration SHALL be 60 seconds. Receipts entering `leased` state SHALL have `lease_expires_at = now + 60s` unless overridden by the dialect's declared `lease_duration_seconds` (REQ-013).

**Verification:** [[#TEST-007]]; configuration value inspectable via `/health/config` endpoint.

### NFR-001a: Maximum lease duration

No dialect SHALL declare a `lease_duration_seconds` exceeding 300 seconds (5 minutes) without explicit operator override. Submissions to dialects with non-conforming declarations SHALL be rejected at teach time.

The rationale is that any operation legitimately requiring more than 5 minutes of held lease should declare so explicitly through the operator-override path; the cap forces visibility into long-running work at the dialect-design layer rather than allowing it to accumulate silently.

**Verification:** [[#TEST-017]] (teach-time rejection); [[#OBS-005]] (long-running operation rate).

### NFR-002: Heartbeat cadence

Agent SDKs SHOULD send `(meta (heartbeat :receipt R))` every 20 seconds for any active leased receipt. The 3:1 ratio with `lease_duration_default` (NFR-001) allows two missed heartbeats before lease expiry, providing margin against transient network or GC delays.

The router does NOT enforce this cadence — heartbeats are an SDK responsibility. The router enforces only the lease expiry deadline (REQ-006, REQ-008).

**Verification:** SDK documentation; SDK contract tests demonstrate cadence under standard load.

### NFR-003: Sweeper tick interval

The lease-expiry sweeper SHALL run with `sweeper_tick_interval = 5 seconds`. Combined with the fast-path detection of REQ-007, this bounds slow-path detection latency to:

`detection_latency ≤ sweeper_tick_interval + lease_overshoot ≤ 5s + (heartbeat_grace_period)`

For wedged-but-WS-alive agents, mean detection time is approximately 25 seconds (20s heartbeat cadence + 5s sweeper).

**Verification:** [[#TEST-011]]; [[#OBS-004]] tracks sweeper tick latency.

### NFR-004: Fast-path detection latency

When an agent's WebSocket process emits `'DOWN'`, the router SHALL complete the redispatch transaction within 100 milliseconds of the `'DOWN'` message arrival at the registry process under nominal load (< 80% of NFR-006 queue depth).

**Verification:** [[#TEST-008]]; [[#OBS-003]] (DOWN-to-redispatch histogram).

### NFR-005: Maximum redispatch count

Each receipt SHALL have `max_redispatch = 3`. After 3 redispatches (meaning 4 total dispatch attempts — initial plus three retries), the receipt transitions to `dead-letter`.

A dialect MAY declare a per-dialect override via the same SPEC-009 mechanism as `lease_duration_seconds`. Override values MUST satisfy `0 ≤ max_redispatch_override ≤ 10`. Values above 10 SHALL be rejected at teach time.

**Verification:** [[#TEST-012]]; [[#OBS-006]] (dead-letter rate by dialect).

### NFR-006: Per-dialect pending queue depth

`max_pending_per_dialect = 1000` rows in `state=pending` at any moment for any single dialect. Submissions that would exceed this trigger REQ-010 overflow.

**Verification:** [[#TEST-013]]; [[#OBS-001]] (per-dialect queue depth gauge).

### NFR-007: Per-(principal, dialect) pending queue depth

`max_pending_per_principal_per_dialect = 100` rows in `state=pending` for any single (principal, dialect) tuple. This bound prevents one tenant from saturating a dialect's queue and denying access to other tenants.

**Verification:** [[#TEST-014]]; [[#OBS-002]] (per-principal-per-dialect queue depth distribution).

### NFR-008: Default Retry-After value

The 429 responses generated by REQ-010 overflow SHALL include `Retry-After: 5` (5 seconds). This is a hint to the producer SDK; producers MAY honour or adjust based on local backoff policy.

**Verification:** [[#TEST-013]]; smoke test for header presence.

### NFR-009: Producer cache hint

The `Cache-Control` header in successful 202 responses (REQ-012) SHALL specify `private, max-age=86400` (24 hours). This is a hint that producer SDKs MAY cache the idempotency-key → receipt-id mapping locally for 24 hours, short-circuiting retry-storm wire traffic.

**Verification:** Smoke test for header presence; SDK documentation.

### NFR-010: State transition atomicity

Every receipt state transition (REQ-005's four permitted transitions) SHALL complete or fail atomically with respect to concurrent observers. No external observer (producer status query, agent dispatch attempt, operator metric collection) SHALL ever observe a partially-applied transition.

This is enforced by implementing every transition as a single Mnesia transaction. Verification is via property-based testing under concurrent load.

**Verification:** [[#TEST-019]] (property-based: no observer sees an intermediate state); [[#OBS-007]] (Mnesia transaction abort rate).

---

## Contracts

### CON-001: Ingress endpoint

**Endpoint:** `POST /ingress/v1/messages`

**Request headers:**
- `Authorization: Bearer <token>` (REQUIRED — per existing auth)
- `Content-Type: application/cbcl` (REQUIRED)
- `Idempotency-Key: <opaque-string>` (OPTIONAL but RECOMMENDED — see REQ-003)

**Request body:** Canonical CBCL bytes per [[SPEC-006]].

**Pre-conditions:**

- Authentication SHALL have succeeded (existing behaviour).
- Body SHALL parse as a well-formed CBCL message (existing behaviour).
- If `Idempotency-Key` is present, its value SHALL be a non-empty string of length ≤ 255 bytes; non-conforming values are rejected with 400 Bad Request before any state mutation.

**Post-conditions on 202 Accepted:**

- A receipt row exists in `state=pending` (new submission) or in any of the four states (idempotent replay), with `originating_principal = <authenticated principal>`.
- If `Idempotency-Key` was present, the row's `idempotency_key` field equals the header value.
- Response body contains `{receipt_id, status, capability, idempotent_replay, dispatched_to?}` per REQ-012. `dispatched_to` is present only if `state != pending` at response time.
- Response includes `Location: /receipts/v1/<receipt_id>` header.
- Response includes `Cache-Control: private, max-age=86400` header (NFR-009).

**Post-conditions on 409 Conflict:**

- An existing receipt row with the same `Idempotency-Key` exists with a different `originating_principal` (REQ-004).
- Response body is `{type: "https://cbcl.dev/problems/idempotency-key-conflict", status: 409, title: "idempotency-key-conflict"}`.
- No new receipt row was created; no state was mutated.

**Post-conditions on 429 Too Many Requests:**

- Submission would have exceeded either NFR-006 or NFR-007 pending-queue depth (REQ-010).
- Response body is `{type: "https://cbcl.dev/problems/pending-queue-full", status: 429, title: "pending-queue-full", retry_after_seconds: 5}`.
- Response includes `Retry-After: 5` header (NFR-008).
- No receipt row was created; no state was mutated.

**Implements:** [[#REQ-003]], [[#REQ-004]], [[#REQ-010]], [[#REQ-012]]

**Verified by:** [[#TEST-003]], [[#TEST-004]], [[#TEST-013]], [[#TEST-014]], [[#TEST-016]]

### CON-002: Ready frame

**Inbound CBCL frame:** `(meta (ready :dialects (D1 D2 ...))) `

**Pre-conditions:**

- The sending agent SHALL have completed `hello` and be registered in the [[Agent Registry]].
- `:dialects` SHALL be a list of zero or more dialect names. An empty list (or omitted) is interpreted as "all dialects the agent advertised at hello" (REQ-014).

**Post-conditions (no pending match):**

- The agent's `ready` attribute is set to `true` in the registry.
- No dispatch frame is sent.

**Post-conditions (pending match):**

- One pending receipt for one of the agent's declared dialects has transitioned `pending → leased` atomically with `ready=false` being written back to the agent.
- The router has sent the corresponding ask frame to the agent's WS pid.
- `lease_holder = {agent-id, ws-pid}`, `lease_expires_at = now + lease_duration_default` (or dialect override).

**Implements:** [[#REQ-001]], [[#REQ-002]], [[#REQ-014]]

**Verified by:** [[#TEST-001]], [[#TEST-002]], [[#TEST-018]]

### CON-003: Terminal frame with optional ready piggyback

**Inbound CBCL frame:** `(reply @<asker> "<status>" :thread "<receipt-id>" [:ready true])`  or  `(error @<asker> "<reason>" :thread "<receipt-id>" [:ready true])`

**Pre-conditions:**

- The sending agent SHALL be the current `lease_holder` of the receipt identified by `:thread`. Terminal frames from non-holders are persisted as audit but trigger no state transition (REQ-005a).

**Post-conditions:**

- Receipt transitions `leased → terminal`.
- `lease_holder` and `lease_expires_at` cleared.
- If `:ready true` is present: agent's `ready` attribute set to `true` atomically with the terminal transition. May immediately trigger a new dispatch if pending work matches.

**Implements:** [[#REQ-001]] (piggyback), [[#REQ-005]] (terminal transition), [[#REQ-005a]] (stale-sender guard)

**Verified by:** [[#TEST-001]], [[#TEST-005]], [[#TEST-006]]

### CON-004: Heartbeat frame

**Inbound CBCL frame:** `(meta (heartbeat :receipt "<receipt-id>"))`

**Pre-conditions:**

- The sending agent SHALL be the current `lease_holder` of the receipt. Heartbeats from non-holders are silently dropped (no audit, no state change — see REQ-006).

**Post-conditions:**

- `lease_expires_at` updated to `now + lease_duration_default` (or dialect override per REQ-013).
- No other state changes.

**Implements:** [[#REQ-006]]

**Verified by:** [[#TEST-007]]

### CON-005: Receipt resource

**Resource URI:** `/receipts/v1/<receipt_id>`

**Schema (Mnesia row):**

| Field | Type | Notes |
|-------|------|-------|
| `receipt_id` | binary (primary key) | Generated server-side, opaque |
| `idempotency_key` | binary nullable | Unique index when non-null |
| `originating_principal` | binary | Principal id at submission |
| `dialect` | binary | Dialect of the ask |
| `state` | enum (`pending`, `leased`, `terminal`, `dead-letter`) | See REQ-005 |
| `lease_holder` | tuple `{agent_id, pid}` nullable | Non-null iff `state=leased` |
| `lease_expires_at` | monotonic_time nullable | Non-null iff `state=leased` |
| `redispatch_count` | integer | Initial 0, incremented per REQ-009 |
| `dead_letter_reason` | binary nullable | Set iff `state=dead-letter` |
| `last_lease_holder_agent_id` | binary nullable | Updated on every `pending → leased`; never cleared. Used by REQ-015 thread-affinity. |
| `thread_parent` | binary nullable | Set iff the submission carried `:thread R`. Stores the parent receipt-id for affinity lookup and conversation-history reconstruction. |
| `created_at` | monotonic_time | Set once at row insertion |
| `body_bytes` | binary | Original CBCL bytes (per SPEC-041) |

**Indexes:**

- Primary: `receipt_id`
- Unique: `idempotency_key WHERE NOT NULL`
- Secondary: `(dialect, state, created_at)` for queue-head lookups
- Secondary: `(state, lease_expires_at)` for sweeper scans
- Secondary: `(lease_holder.pid)` for fast-path redispatch on `DOWN`
- Secondary: `last_lease_holder_agent_id` (lookup by agent-id for thread-affinity)

**GET response (JSON):**

```json
{
  "receipt_id": "rcp-...",
  "state": "leased",
  "dialect": "arena-v1",
  "lease_holder": {"agent_id": "...", "since": "<ISO 8601>"},
  "lease_expires_at": "<ISO 8601>",
  "redispatch_count": 0,
  "created_at": "<ISO 8601>"
}
```

**Implements:** [[#REQ-005]], [[#REQ-009]]

**Verified by:** [[#TEST-005]], [[#TEST-019]]

### CON-006: Receipt status endpoint

**Endpoint:** `GET /receipts/v1/:id`

**Pre-conditions:** Authenticated principal MAY query any receipt; visibility rules (e.g., only the originating principal sees full detail) are an authentication/authorization concern handled outside this spec.

**Post-conditions:** Returns 200 with the JSON shape in CON-005 if the receipt exists, 404 otherwise. For `dead-letter` state, the response includes `reason: <dead_letter_reason>` and `attempts: <redispatch_count + 1>`.

**Implements:** [[#REQ-009]], [[#REQ-012]]

**Verified by:** [[#TEST-012]], [[#TEST-016]]

---

## Test Specifications

Each REQ has at least one positive test, plus negative-input and negative-output tests where applicable, per [[PROTO-001]] Requirement-Targeted Test Decomposition.

### TEST-001: Pull-based dispatch happy path

**Validates:** [[#REQ-001]]

**Positive:** Agent A advertises dialect D and sends `(meta (ready :dialects (D)))`. Producer P submits a frame in dialect D. Router transitions the receipt `pending → leased`, sets A's `ready=false`, sends the ask to A's WS pid. Verified by inspecting receipt state via CON-006 and asserting A received exactly one ask frame.

**Negative-input:** Producer P submits in dialect D *before* any agent sends ready. Router persists the receipt in `state=pending`; no dispatch occurs; agent registry unchanged. Then agent A sends ready; dispatch then occurs. Order-independence verified.

**Negative-output:** Agent A sends ready, then router attempts to push a frame for dialect D' (not in A's advertised set). The push is rejected at the dispatcher (no agent matches); receipt remains `pending`; A's `ready` flag remains `true`.

### TEST-002: Atomic dispatch transition

**Validates:** [[#REQ-002]], [[#NFR-010]]

**Positive:** Concurrent ready frames from agents A and B both advertising dialect D, with one pending receipt in D. Exactly one of {A, B} receives the dispatch; exactly one ends with `ready=false`; the other's `ready` remains `true`; the receipt is `state=leased` with exactly one of {A, B} as `lease_holder`. Property-based: under N concurrent ready frames and M pending receipts, MIN(N, M) dispatches occur, each to a distinct (agent, receipt) pair.

**Negative-output:** Verify no scenario produces two dispatches of the same receipt.

### TEST-003: Idempotent retry returns same receipt

**Validates:** [[#REQ-003]]

**Positive:** Producer P submits with `Idempotency-Key: K`, receives `receipt_id = R`, `idempotent_replay = false`. Producer P re-submits identical payload with same `Idempotency-Key: K` from same principal. Response is 202 with `receipt_id = R` (same), `idempotent_replay = true`. The receipt row's `body_bytes` is unchanged from the first submission.

**Negative-input:** Submission with empty `Idempotency-Key` header → 400. Submission with key longer than 255 bytes → 400.

**Negative-output:** Verify no scenario produces a second receipt row for the same (key, principal) pair.

### TEST-004: Cross-principal collision returns 409

**Validates:** [[#REQ-004]]

**Positive:** Producer P1 submits with `Idempotency-Key: K`. Producer P2 (different principal) submits with same key. P2 receives 409 with the body specified in REQ-004. P1's receipt remains intact and accessible to P1.

**Negative-output:** Verify P2's 409 response body does NOT contain P1's receipt_id, principal, or any state information.

### TEST-005: Receipt state transitions are atomic

**Validates:** [[#REQ-005]], [[#NFR-010]]

**Positive:** Submit a receipt, observe `state=pending`. Dispatch, observe `state=leased`. Terminate, observe `state=terminal`. Property-based: under concurrent reads during transitions, every read observes exactly one of the four valid states.

**Negative-input:** Attempt direct state writes via a hypothetical admin endpoint (none exists; this verifies no such endpoint can be added without test failure). All four invalid transition pairs (e.g., `pending → terminal` without going through `leased`) are rejected at the storage layer.

### TEST-006: Stale-session terminal rejected

**Validates:** [[#REQ-005a]]

**Positive:** Agent A leases receipt R, then disconnects mid-conversation. Agent A reconnects with same `agent-id` but new WS pid (B-pid). The old A-pid is no longer the registry's pid for agent-id. R is redispatched to another agent or remains pending. A delayed terminal arriving from the dead A-pid for receipt R is rejected: receipt state unchanged. Verified by asserting receipt state after the rogue terminal equals state before.

**Negative-output:** Verify no scenario allows a non-holder terminal to transition the receipt's state.

### TEST-007: Heartbeat extends lease

**Validates:** [[#REQ-006]]

**Positive:** Agent leases receipt R with `lease_expires_at = T`. Agent sends heartbeat at `T - 30s`. New `lease_expires_at = (T - 30s) + 60s = T + 30s`. Verify the timestamp moved forward.

**Negative-input:** Heartbeat from a non-holder for R is silently dropped. R's `lease_expires_at` unchanged.

### TEST-008: Fast-path redispatch on agent disconnect

**Validates:** [[#REQ-007]], [[#NFR-004]]

**Positive:** Agent A leases receipt R. Kill A's WS process. Within 100ms, R transitions `leased → pending` and `redispatch_count` increments by 1. Verified by polling receipt state at 50ms intervals.

**Negative-output:** Killing an unrelated agent's process must NOT affect R's lease state.

### TEST-009: Fast-path respects max-redispatch

**Validates:** [[#REQ-007]], [[#REQ-009]], [[#NFR-005]]

**Positive:** Cycle a receipt through `max_redispatch` (NFR-005 default 3) agent failures. After the cap is exceeded, the receipt transitions `leased → dead-letter` instead of `leased → pending`. `dead_letter_reason = "max-redispatch-exceeded"`.

### TEST-010: Slow-path redispatch on lease expiry

**Validates:** [[#REQ-008]]

**Positive:** Agent A leases receipt R with `lease_duration = 5s` (test override). Agent A stops heartbeating but stays connected. Within `5s + sweeper_tick (5s) = 10s` worst case, R transitions `leased → pending`. Verified by polling receipt state.

**Negative-output:** A normally-heartbeating agent's lease is NOT swept. Receipts never spuriously transition out of `leased` while their holder is responsive.

### TEST-011: Sweeper recovers after restart

**Validates:** [[#REQ-008]]

**Positive:** Receipts in `state=leased` with `lease_expires_at < now` exist. Kill the sweeper process. Supervisor restarts. Within one tick interval after restart, all expired leases are swept. No data loss; no spurious transitions.

### TEST-012: Dead-letter terminal

**Validates:** [[#REQ-009]]

**Positive:** Drive a receipt to `state=dead-letter` via repeated redispatches. Subsequent agent ready frames do NOT pick it up. Subsequent ingress submissions with the same idempotency-key from the same principal return the existing receipt with `state=dead-letter` in the body. `GET /receipts/v1/<id>` returns the dead-letter shape from CON-006.

**Negative-output:** Verify no automatic mechanism transitions `dead-letter → pending`. (Manual operator retry is out of scope for V1 per Scope.)

### TEST-013: Per-dialect queue overflow

**Validates:** [[#REQ-010]], [[#NFR-006]], [[#NFR-008]]

**Positive:** Fill the pending queue for dialect D to `max_pending_per_dialect` (NFR-006 default 1000) with no agents available. Next submission for D returns 429 with the body specified in REQ-010 and `Retry-After: 5` header.

**Negative-input:** Submissions in dialect D' (≠ D) succeed regardless of D's queue depth.

### TEST-014: Per-(principal, dialect) overflow

**Validates:** [[#REQ-010]], [[#NFR-007]]

**Positive:** Producer P fills dialect D to `max_pending_per_principal_per_dialect` (NFR-007 default 100) with no agents available. P's next submission for D returns 429. Producer Q's submissions for D continue to succeed (up to the global per-dialect cap).

### TEST-015: Crash-resilience of dispatcher process

**Validates:** [[#REQ-011]]

**Positive:** While agents are connected with active leases and the queue contains pending items: kill the dispatcher gen_server. Supervisor restarts. Within one sweeper tick: heartbeats continue to extend leases, pending items dispatch to ready agents, in-flight conversations complete normally. No agent re-hello required, no producer re-submission required.

**Negative-output:** Verify no scenario where killing the dispatcher causes a producer-visible state change beyond the brief mailbox-empty window during restart.

### TEST-016: 202 response shape

**Validates:** [[#REQ-012]]

**Positive:** Successful submission returns 202 with all of: `Location` header, `Cache-Control: private, max-age=86400`, JSON body containing `receipt_id`, `status`, `capability`, `idempotent_replay`. Idempotent replay returns the same `receipt_id` with `idempotent_replay: true`.

### TEST-017: Dialect lease-duration override

**Validates:** [[#REQ-013]], [[#NFR-001a]]

**Positive:** Teach a dialect declaring `lease_duration_seconds: 120`. Submissions in this dialect have `lease_expires_at = now + 120s` instead of 60s.

**Negative-input:** Teach a dialect declaring `lease_duration_seconds: 600` (above NFR-001a cap of 300). Teach is rejected with an explicit error; no dialect row written.

### TEST-018: Multi-dialect readiness

**Validates:** [[#REQ-014]]

**Positive:** Agent advertises dialects (X, Y, Z) at hello. Agent sends `(meta (ready :dialects (X Y)))`. Pending receipts for X, Y, and Z exist. Router dispatches one receipt in X or Y (oldest matching), not Z.

### TEST-019: No intermediate states observable

**Validates:** [[#REQ-005]], [[#NFR-010]]

**Property-based:** Under N concurrent producers, M concurrent agents, K concurrent operators querying receipt status, no observer ever sees a receipt in an intermediate state. State transitions are observable as discrete jumps between the four valid states.

### TEST-020: Thread-affinity prefers previous lease holder

**Validates:** [[#REQ-015]]

**Positive:** Agents A and B both advertise dialect D. A sends ready first; producer submits ask in D; A receives it (becomes `last_lease_holder_agent_id`). A terminates. Both A and B send ready. Producer submits a follow-up frame in D carrying `:thread <R>` where R is the previous receipt. The new receipt is dispatched to A, not B, even though B is also ready.

**Positive (redispatch case):** A acquires lease on R, then A's WS dies. R redispatches to B. B terminates. A reconnects (same agent-id, new pid). A and B both ready. Follow-up frame with `:thread R` arrives. Dispatch goes to B (the most recent holder), not A (the original).

**Negative-output (affinity target unavailable):** A held R, A disconnects permanently. B is the only ready agent in D. Follow-up with `:thread R` arrives. Dispatch falls through to B without spurious delay.

**Negative-output (affinity target not yet ready):** A held R and is registered but not yet ready (currently in another conversation). B is ready. Follow-up with `:thread R` arrives. Dispatch goes to B; the system does NOT wait for A to become ready.

### TEST-021: Thread-affinity respects dialect boundary

**Validates:** [[#REQ-015]] scope constraint 2.

**Positive (existing test preserved):** Agent A advertises dialect-x only. Producer submits in dialect-x → R lands on A. Follow-up frame in dialect-y carrying `:thread R` arrives. A does NOT advertise dialect-y. If no other agent advertises dialect-y and is ready, the follow-up sits in `state=pending` for dialect-y; A is NOT dispatched the dialect-y work even though it holds R. If the per-dialect queue cap is hit, the standard pending-queue-full overflow applies.

**Negative-output:** Verify that under no circumstances does affinity force dispatch of dialect-y work to a dialect-x-only agent.

This test is the direct successor of `thread-affinity-does-not-cross-dialect-boundary` in `cbcl-dialect-distribution-tests.lfe:299-321`; the invariant is preserved across the architectural rewrite.

---

## Observability

### OBS-001: Pending queue depth per dialect

**Metric:** Gauge. `cbcl_router.pending_queue.depth{dialect=<name>}`

**Use:** Operator dashboards; alarm threshold at 80% of NFR-006.

**Trace:** [[#REQ-010]], [[#NFR-006]]

### OBS-002: Pending queue depth per (principal, dialect)

**Metric:** Distribution. `cbcl_router.pending_queue.depth_per_principal{dialect=<name>}`

**Use:** Identifying tenants approaching their per-principal cap; capacity planning.

**Trace:** [[#REQ-010]], [[#NFR-007]]

### OBS-003: Fast-path redispatch latency

**Metric:** Histogram. `cbcl_router.redispatch.fast_path_latency_ms` — time from `'DOWN'` arrival at the registry to receipt-row state transition complete.

**Use:** NFR-004 verification under load; regression detection.

**Trace:** [[#REQ-007]], [[#NFR-004]]

### OBS-004: Sweeper tick latency

**Metric:** Histogram. `cbcl_router.sweeper.tick_latency_ms`

**Use:** Detecting sweeper slowdown under large receipt-log size; capacity planning for table partitioning.

**Trace:** [[#REQ-008]], [[#NFR-003]]

### OBS-005: Lease lifetime distribution

**Metric:** Histogram. `cbcl_router.lease.duration_seconds{dialect=<name>, outcome=<terminal|expired|disconnect>}`

**Use:** Understanding actual conversation lengths per dialect; tuning lease-duration overrides.

**Trace:** [[#REQ-005]], [[#REQ-006]], [[#NFR-001]]

### OBS-006: Redispatch count distribution

**Metric:** Histogram. `cbcl_router.redispatch.count_per_receipt{dialect=<name>}`

**Use:** Detecting poison messages; tuning per-dialect `max_redispatch` overrides.

**Trace:** [[#REQ-009]], [[#NFR-005]]

### OBS-007: Mnesia transaction abort rate

**Metric:** Counter. `cbcl_router.mnesia.transaction_aborts_total{operation=<name>}`

**Use:** Detecting contention under load; regression detection.

**Trace:** [[#NFR-010]]

### OBS-008: Idempotency-key conflict rate

**Metric:** Counter. `cbcl_router.idempotency.conflicts_total{kind=<same_principal_replay|cross_principal>}`

**Use:** Detecting misbehaving producers using counter-style keys; security audit signal for potential key-guessing attempts.

**Trace:** [[#REQ-003]], [[#REQ-004]]

### OBS-009: Dead-letter rate

**Metric:** Counter. `cbcl_router.dead_letter.total{dialect=<name>, reason=<name>}`

**Use:** Production health indicator; alarm threshold at >1% of dispatches.

**Trace:** [[#REQ-009]]

### OBS-010: Thread-affinity hit rate

**Metric:** Counter pair. `cbcl_router.thread_affinity.{hits,misses}_total{dialect=<name>}`

A "hit" is recorded when a frame carrying `:thread R` is dispatched to the agent in `last_lease_holder_agent_id`. A "miss" is recorded when affinity falls through (target unavailable, target lacks the new dialect, target not ready). Threads where `:thread` references a never-leased receipt are recorded separately as `unmatched_thread`.

**Use:** Validates that affinity is doing useful work; a low hit rate suggests either heavy redispatch (agents crashing mid-conversation) or producer patterns that don't benefit from affinity.

**Trace:** [[#REQ-015]]

---

## Open Questions

### OQ-001: Manual dead-letter retry affordance

Should operators have an API for manually retrying dead-lettered receipts (e.g., after fixing a poison-message bug)? V1 says no; the receipt is queryable but never auto-redispatches. A follow-up specification could add `POST /receipts/v1/:id/retry` for operator-initiated requeue.

**Decision deferred to:** SPEC-010.1 or a follow-up specification.

### OQ-002: Heartbeat-via-progress-tell vs. explicit heartbeat frame

REQ-006 specifies both: any frame from the lease holder referencing the receipt extends the lease. An explicit `(meta (heartbeat :receipt R))` is documented for agents that don't naturally emit progress tells. Is this dual mechanism necessary, or should we require explicit heartbeats only?

**Recommendation:** Keep dual. Agents that DO emit progress naturally shouldn't have to also emit heartbeats; agents that do silent long-running work need an explicit mechanism. Cost is minimal — both paths use the same lease-extension primitive.

### OQ-003: Producer-initiated cancellation

Should producers be able to cancel a pending or leased receipt via `DELETE /receipts/v1/:id`? REST principles favour yes (the producer has the authoritative view of "do I still want this work done"). V1 does not include this; a follow-up specification could add it.

**Decision deferred to:** SPEC-010.1 or a follow-up specification.

### OQ-004: Per-dialect ready-set partitioning

If agent count per dialect grows to thousands, the secondary index `(state=ready, dialect=X)` scan becomes the bottleneck. Should the agent registry partition by dialect (one ETS table per dialect) for sub-linear lookup?

**Recommendation:** Defer until profiling shows it's needed. The current design scales to ~5-10k concurrent agents per the status.md estimate; partitioning is a follow-up optimisation.

### OQ-005: Federation between routers

The design is federation-ready by construction but unspecified. A downstream router could mirror Mnesia tables and become a puller against a primary; producers could submit to any router and have the request flow upstream. The protocol for this is an open question.

**Decision deferred to:** A future federation specification.

### OQ-006: Cross-principal threading authorization

REQ-015 routes follow-up frames with `:thread R` to R's last lease holder regardless of who submitted the follow-up. If producer P1 submits R, and producer P2 then submits a follow-up carrying `:thread R`, the new frame routes to R's handler. The current implementation (`cbcl-dispatcher.lfe:279-313`) has the same property — this spec preserves rather than changes behaviour.

Whether this is a security issue depends on the threat model. Thread-ids are 16-byte random tokens, so guessing them is computationally infeasible. But if a thread-id is logged, embedded in an error message, or otherwise leaked, an attacker could submit follow-ups in someone else's thread. The follow-up's work is still authenticated as P2's, but the agent receives a frame in a conversation context it associates with P1.

**Recommendation:** Defer. V1 preserves current behaviour. A follow-up specification could add a `thread_owner_principal_id` field, enforcing same-principal follow-ups by default with an opt-in flag for cross-principal threading.

**Decision deferred to:** A follow-up specification (likely paired with producer-initiated cancellation OQ-003, since both are about producer-receipt ownership).

---

## Migration Path

This specification is breaking with respect to the current dispatcher behaviour but does not affect the producer-facing HTTP API except in additive ways. The migration sequence:

1. **Prerequisite: SPEC-041 Mnesia backend.** Receipt log must move from ETS-only to a Mnesia backend implementing the SPEC-041 interface. This is independent work and is the only hard blocker for this specification.

2. **Add ready-frame handling to `cbcl-agent-ws`.** The handler currently routes meta-messages to the dispatcher; add a fast-path that handles `(meta (ready ...))` by updating the agent registry directly. Non-breaking for agents that don't send ready frames (they continue to receive pushed dispatches under the old code path).

3. **Add lease fields to receipt rows.** SPEC-041 schema gains `lease_holder`, `lease_expires_at`, `redispatch_count`, `dead_letter_reason`. Default values let existing rows remain valid.

4. **Implement the sweeper.** Supervised under `cbcl-router-sup`. Initially no-op until lease writes begin.

5. **Switch dispatcher to pull-based.** The current `submit/4` becomes "persist in `state=pending`, then attempt immediate dispatch if a ready agent matches." Push-on-arrival becomes the optimisation rather than the only path.

6. **Wire idempotency-key through.** Ingress reads it (already does); dispatcher uses it for the dedup lookup.

7. **Preserve thread-affinity under the new model.** Port the current thread-affinity routing (`cbcl-dispatcher.lfe:279-313`) to query `last_lease_holder_agent_id` from Mnesia rather than `cbcl-inflight` ETS, including the dialect-scope guard tested in `cbcl-dialect-distribution-tests.lfe:299-321`. This is the smallest distinct unit of work and can ship alongside step 5.

8. **Deprecate the old push-based path.** Once all producer SDKs and agent SDKs support the pull-based protocol, the push-only code can be removed. A grace period is needed because agent SDKs in the field must be updated. Coordinate with [[hark]] release cadence — hark is the canonical agent client and its update completes the producer-side rollout.

Each step is independently shippable and testable. Steps 1-4 introduce no behaviour change to producers or existing agents. Step 5 is the protocol change. Step 6 wires the missing idempotency. Step 7 is cleanup.
