---
id: SPEC-041
title: Message Persistence — pluggable storage backends for CBCL router receipts
status: draft
version: 0.1.0
date: 2026-05-13
author: Anuna Research (https://anuna.io)
depends-on:
  - SPEC-006 (cbcl-sdk-architecture)
  - SPEC-009 (dialect-distribution)
related:
  - PROTO-001 (USDD agent protocol)
  - cbcl-rs/specs/SPEC-002-structural-contracts.md (canonical message grammar)
target: existing crate `cbcl-router`
---

# SPEC-041: Message Persistence

> **Status:** Draft. Current implementation in `apps/cbcl_router/src/cbcl-storage.lfe` is [[ETS]]-only, in-memory, lost on restart (file header comment lines 1–3). This specification defines the pluggable storage interface and the requirements every backend implementation must meet.

## Problem

The [[CBCL Router]] currently persists [[Receipt]] records — the per-message audit log returned to producers and queryable at `GET /receipts/:id` — in a single [[ETS]] table allocated at startup. The table is in-memory, process-owned, and lost on every router restart.

The current shape has two consequences that have surfaced in external review:

1. **Producers receive a `receipt_id` that the router cannot honour across a restart.** The ack at `/ingress/v1/messages` is currently a promise the router cannot keep. From the producer's perspective, the receipt is a durable claim on work that has been accepted; from the router's perspective, it is an in-memory handle that vanishes if the BEAM crashes or is redeployed. The two interpretations diverge silently.
2. **The same storage primitive is overloaded for two workloads with different durability requirements.** The [[Dialect Store]] (per [[SPEC-009-dialect-distribution]]) is also ETS-only, but loss-on-restart is recoverable there via re-teach: any producer holding a dialect digest can re-publish, and the substrate's epidemic propagation refills the table. Receipts have no equivalent recovery mechanism. Conflating them under one storage assumption hides the asymmetry.

This specification separates the two stores, defines a pluggable backend interface for receipts, and pins the durability requirements every backend must meet. Dialect-store persistence is explicitly out of scope; it remains in-memory by design.

## Scope

**In scope:**

- The storage-backend interface ([[Erlang Behaviour]]) for the [[Receipt Log]].
- Append-only semantics, idempotency, and crash safety guarantees.
- Durability, latency, and recovery non-functional requirements.
- A default backend implementation built on [[disk_log]] for single-node deployments.
- A grammar specification for the on-disk record format ([[LangSec]] obligation, [[PROTO-001]] Constitutional Principle 14).
- Migration from the current ETS-only state.

**Out of scope:**

- The [[Dialect Store]] (remains in-memory; see [[SPEC-009-dialect-distribution]] §Open for follow-up work).
- Multi-node replication. The interface is designed to support it (see [[#ADR-003]]); concrete replicated backends are deferred to a follow-up specification.
- Storage of in-flight conversation state (out of scope per the architectural property that the router is a stateless courier — see [[SPEC-006-cbcl-sdk-architecture]]).
- Retention and garbage collection of old receipts (deferred to a follow-up; see [[#Open Questions]]).

## Users and use cases

This spec has two consumer profiles:

### Operator

**Goals:** Deploy the router with durability properties matching the deployment's risk tolerance. Single-node Fly.io machine wants disk-backed receipts surviving restart. Multi-node future deployment wants replicated receipts surviving node loss. Test environment wants fast ephemeral ETS.

**Constraint:** Backend selection happens at startup via configuration, not via code change.

### Producer (external agent)

**Goals:** Treat a returned `receipt_id` as a durable handle. Be able to `GET /receipts/:id` after a router restart and retrieve the full message sequence. Detect through the protocol when a receipt has been written but the body is partially persisted (rather than silently observing missing entries).

**Constraint:** The producer never observes the storage backend directly. The interface contract is uniform across backends.

---

## Requirements

### REQ-001: Durable persistence of acknowledged receipts

The router SHALL persist every receipt entry to its configured storage backend BEFORE returning the `receipt_id` to the producer in the ingress response, such that the entry is recoverable after a process restart.

Trace:
- [[#TEST-001]]
- [[#CON-001]]
- [[#OBS-001]]

### REQ-002: Append-only semantics

The storage backend SHALL accept only append operations on receipt sequences. Mutation or deletion of previously-written entries is forbidden at the interface level. Implementations MAY perform compaction or retention-driven eviction, but no operation exposed to callers shall alter the content of a stored entry.

Trace:
- [[#TEST-002]]
- [[#CON-001]]

### REQ-003: Sequence-preserving retrieval

`get_receipt(receipt_id)` SHALL return all entries associated with that `receipt_id` in the order they were written, with no gaps, duplicates, or reordering. If any write within the sequence fails, retrieval MUST signal the partial state explicitly (see [[#REQ-007]]).

Trace:
- [[#TEST-003]]
- [[#CON-001]]

### REQ-004: Backend pluggability

The storage layer SHALL implement an [[Erlang Behaviour]] with a fixed callback signature. Any module implementing this behaviour SHALL be selectable as the active backend through application configuration, with no changes to caller code.

Trace:
- [[#TEST-004]]
- [[#CON-001]]
- [[#ADR-001]]

### REQ-005: Idempotent writes

A write of an entry whose content hash matches an already-stored entry under the same `(receipt_id, seq)` key SHALL be a no-op. The interface MUST NOT raise on duplicate writes provided the content is byte-identical. Conflicting writes — same key, different content — MUST raise a `conflict` error and MUST NOT overwrite.

Trace:
- [[#TEST-005]]
- [[#CON-001]]

### REQ-006: Schema versioning

Persisted entries SHALL carry a schema-version tag. Backend implementations SHALL be capable of reading entries written under any schema version they have explicitly declared support for, and SHALL refuse to load entries under unsupported versions rather than silently corrupting state. Schema upgrades are handled by an out-of-band migration tool, not by silent in-place rewrites.

Trace:
- [[#TEST-006]]
- [[#CON-001]]
- [[#ADR-005]]

### REQ-007: Crash-safe write ordering

A receipt entry SHALL be visible to readers ONLY after its content has been durably committed to the backend. Partial writes following a crash MUST NOT be visible. The interface contract is: a write either succeeds (fully durable) or fails (no visible state change).

Trace:
- [[#TEST-007]]
- [[#CON-001]]

### REQ-008: Dialect store separation

The [[Dialect Store]] (per [[SPEC-009-dialect-distribution]]) SHALL NOT use the receipt-log storage interface. It remains an in-memory store with its own lifecycle and recovery model (re-teach). The two stores MUST be configured, monitored, and observed independently.

Trace:
- [[#TEST-008]]
- [[#ADR-002]]

### REQ-009: Recognised input format on read

Entries read from the storage backend SHALL be parsed against the canonical CBCL grammar ([[cbcl-rs/specs/SPEC-002-structural-contracts.md|cbcl-rs SPEC-002]]) before being returned to the caller. The router MUST NOT serve untyped bytes from storage to a CBCL consumer.

This is a [[LangSec]] obligation: storage is a [[Trust Boundary]] (entries written by an earlier process generation are inputs to the current one), and full recognition is required before any semantic action ([[PROTO-001]] Constitutional Principle 14, Principle 2 of [[LangSec]]).

Trace:
- [[#TEST-009]]
- [[#CON-001]]

### REQ-010: Backend health surfaces in readiness

The active backend's health (writable, readable, replication-current-if-applicable) SHALL be reflected in the router's `/readyz` endpoint. A degraded backend SHALL cause `/readyz` to return a non-200 status, taking the instance out of load-balancer rotation.

Trace:
- [[#TEST-010]]
- [[#CON-001]]
- [[#OBS-003]]

---

## Non-functional requirements

### NFR-001: Write latency

Receipt write latency from `append/4` call entry to durable commit SHALL be ≤ 10 ms at the 95th percentile and ≤ 50 ms at the 99th percentile, measured at 1000 writes/second sustained load, for the default ([[disk_log]]) backend.

Trace:
- [[#TEST-101]]
- [[#OBS-001]]

### NFR-002: Read latency

`get_receipt/1` for a receipt of up to 64 KB total bytes SHALL return in ≤ 20 ms at the 95th percentile and ≤ 100 ms at the 99th percentile, for the default backend.

Trace:
- [[#TEST-102]]
- [[#OBS-004]]

### NFR-003: Recovery time

After a clean restart, the router SHALL be ready to serve `GET /receipts/:id` requests with full historical receipts available within 5 seconds at the 95th percentile, for a backend containing up to 1 million entries.

Trace:
- [[#TEST-103]]
- [[#OBS-005]]

### NFR-004: Recovery point objective

For the default backend, the recovery point objective (data loss window) SHALL be 0 ms for any write that has returned successfully to its caller. Writes in flight at the time of crash MAY be lost; writes acknowledged MAY NOT.

Trace:
- [[#TEST-104]]
- [[#ADR-004]]

### NFR-005: Storage growth observability

Storage growth (entries/second, bytes/second, total size) SHALL be exposed as Prometheus metrics. Operators MUST be able to project storage exhaustion timelines from observed growth rates.

Trace:
- [[#OBS-002]]

---

## Architecture decisions

### ADR-001: Pluggable backend via Erlang behaviour

**Context.** Storage requirements vary by deployment: a Fly.io single-node deployment wants on-disk receipts surviving restart; a future multi-node deployment wants replicated durability; a test environment wants fast in-memory; a regulated deployment may require an external store (PostgreSQL, S3) for compliance reasons. Hardcoding a single backend forecloses these choices.

**Decision.** Define `cbcl_storage_backend` as an [[Erlang Behaviour]] with the callback signature in [[#CON-001]]. The active backend module is selected at application start via `application:get_env(cbcl_router, storage_backend, ...)`.

**Alternatives considered.**

- *Single hardcoded backend.* Rejected: deployment heterogeneity is a real constraint, not a hypothetical.
- *Backend as a parameterised module / first-class function.* Rejected: Erlang behaviours have stronger tooling support (dialyzer, edoc), and the dispatcher-side cost of a behaviour callback is well below the actual storage write cost.
- *Backend selection per-request (e.g., domain-tiered storage).* Rejected as YAGNI — no observed requirement, and it can be layered on top of a single-backend interface later via a routing backend.

**Consequences.**

- The interface contract is the load-bearing API surface; backend implementations are interchangeable below it.
- Backend authors must implement the full behaviour; partial implementations are caught by dialyzer at build time.
- Configuration error (e.g., missing backend module at startup) is fail-loud; the router refuses to start rather than silently falling back.

Trace:
- Implements: [[#REQ-004]]

### ADR-002: Two-store separation

**Context.** The [[Dialect Store]] and the [[Receipt Log]] currently share an [[ETS]]-based storage assumption. Their durability requirements differ (dialect store: recoverable via re-teach; receipt log: no equivalent recovery). Their access patterns differ (dialect store: small, mostly-read; receipt log: append-heavy, occasionally-read). Their growth patterns differ (dialect store: bounded by published dialects; receipt log: unbounded with traffic).

**Decision.** Keep the two stores logically and physically separate. The dialect store remains in-memory ([[SPEC-009-dialect-distribution]] is unaffected). The receipt log uses the new pluggable backend defined here. The two SHALL NOT share a storage backend instance.

**Consequences.**

- The two stores can evolve independently. Future changes to dialect-store persistence (e.g., snapshot-and-rejoin for faster cold starts) do not impact receipts and vice versa.
- Operators see two independent health surfaces, two growth curves, two recovery models. This is honest about the underlying asymmetry rather than hiding it.

Trace:
- Implements: [[#REQ-008]]

### ADR-003: Default backend is `disk_log`

**Context.** The router currently deploys as a single-node service (Fly.io machine). Multi-node replication is on the roadmap but not present. The default backend SHOULD match current deployment needs without requiring external infrastructure.

**Decision.** Default the active backend to [[disk_log]] — Erlang/OTP's built-in append-only on-disk log with fsync-on-write semantics. Provide an in-memory [[ETS]] backend for tests and ephemeral environments. [[Mnesia]] and external-store backends are deferred to follow-up specifications.

**Alternatives considered.**

- *DETS.* Rejected: poor write performance, weak crash semantics relative to disk_log, no append-only first-class support.
- *Mnesia (single-node disc_copies).* Considered. Better integration with future replication, but heavier startup, larger operational surface, and harder to reason about for an append-only workload. Deferred until multi-node is on the immediate roadmap.
- *Embedded RocksDB (via NIF).* Rejected for default: introduces a non-Erlang dependency and a new operational surface. Could be a future backend implementation if the workload outgrows disk_log.

**Consequences.**

- Single-node deployments get durability with no infrastructure additions.
- Multi-node deployments must select a different backend at configuration time. The default does not silently degrade.

Trace:
- Implements: [[#REQ-001]], [[#NFR-001]]

### ADR-004: Write ordering — durable-then-ack

**Context.** [[REQ-007]] requires that partial post-crash writes not be visible. There are two natural points to acknowledge a write: (a) after the call into the backend returns (write may still be buffered), or (b) after the backend has fsynced the entry.

**Decision.** Acknowledge to the caller only after fsync (option b). The cost is per-write latency (visible in [[#NFR-001]]); the benefit is the [[#NFR-004]] RPO=0 guarantee.

**Alternatives considered.**

- *Buffered writes with periodic fsync.* Rejected: would silently weaken the producer-receipt contract. If a deployment accepts a lossier RPO for higher throughput, that should be an explicit backend choice, not the default.
- *Two-stage ack (best-effort then durable).* Rejected as out of scope: would require protocol-level changes to the ingress API.

**Consequences.**

- Each write pays an fsync cost. On modern SSDs this is typically under 1 ms; on slower storage it dominates. Operators selecting non-default backends can trade this if appropriate.

Trace:
- Implements: [[#REQ-007]], [[#NFR-004]]

### ADR-005: On-disk format is canonical CBCL S-expression

**Context.** The router persists CBCL messages. Two candidate on-disk formats: (i) the canonical S-expression form already used on the wire, (ii) a binary encoding such as [[CBOR]] or Erlang's [[term_to_binary]].

**Decision.** Store entries in canonical CBCL S-expression form (UTF-8 text), framed by length-prefixed records as required by [[disk_log]]'s `internal` format. The on-disk format is parser-equivalent to the wire format.

**Rationale.**

- One parser, one grammar. The router already has a Lean-verified CBCL parser ([[cbcl-rs]]); reusing it for storage reads satisfies [[#REQ-009]] without introducing a second recogniser. [[LangSec]] Principle 5 ("one parser per language") is honoured.
- Wire format is canonical because the content hash is computed over it. Storing in the same form means the content hash is verifiable directly from disk, without re-canonicalisation.
- Human-readable. Operational debugging (`cat`, `grep`, parsing tools) works on the store directly.

**Alternatives considered.**

- *Erlang `term_to_binary`.* Rejected: introduces a second on-disk format whose grammar is not Lean-verified, and which cannot round-trip through the canonical-hash check without re-serialising. Performance gain is marginal versus the safety loss.
- *CBOR.* Rejected for the same reason as `term_to_binary` plus an additional parser surface.
- *Custom binary format.* Rejected — proliferates parsers.

**Consequences.**

- Storage size is larger than a binary encoding (estimated 2–3× for typical CBCL messages). Acceptable given message sizes are dominated by payload content, not framing.
- Read path runs the canonical parser. Read latency [[#NFR-002]] budget accounts for this.

Trace:
- Implements: [[#REQ-006]], [[#REQ-009]]
- Implicates: [[#NFR-002]]

---

## Contracts

### CON-001: `cbcl_storage_backend` Erlang behaviour

The storage interface is an [[Erlang Behaviour]] with the following callbacks. Backends MUST implement all of them.

**Grammar.** Inputs to every callback are CBCL atoms, binaries, or non-negative integers; outputs are `{ok, ...}` or `{error, Reason}` tuples. The grammar is specified in [[#REQ-009]] terms: the canonical S-expression grammar from [[cbcl-rs/specs/SPEC-002-structural-contracts.md]].

```erlang
-module(cbcl_storage_backend).

%% Lifecycle.
-callback init(Config :: map()) -> {ok, State :: term()} | {error, Reason :: term()}.
-callback terminate(State :: term()) -> ok.

%% Append a single entry to a receipt sequence.
%%
%%   ReceiptId :: binary()           %% UTF-8, well-formed receipt-id
%%   Seq       :: non_neg_integer()  %% monotonic per ReceiptId
%%   Entry     :: #{kind   := atom(),     %% ask|tell|reply|...
%%                  bytes  := binary(),   %% canonical S-expr form
%%                  hash   := <<_:256>>,  %% SHA-256 of bytes
%%                  ts_ms  := integer(),  %% wall clock at write
%%                  sender := atom() | undefined}
%%
%% Pre:  Entry.bytes parses against the canonical CBCL grammar (REQ-009).
%% Post (success): the entry is durable; subsequent get_receipt/2 returns it
%%                 at position Seq (REQ-001, REQ-007).
%% Post (idempotent): a second append with byte-identical Entry returns {ok, idempotent}
%%                    (REQ-005).
%% Post (conflict): a second append with same (ReceiptId, Seq) and different bytes
%%                  returns {error, conflict} and does not mutate state (REQ-002, REQ-005).
-callback append(ReceiptId, Seq, Entry, State) ->
    {ok, NewState} | {ok, idempotent, NewState} | {error, Reason}.

%% Retrieve the full receipt sequence.
%%
%% Post: returned entries are in monotonic Seq order, no gaps, no duplicates (REQ-003).
%% Post: if the underlying store contains entries that fail parsing, return
%%       {error, {corrupt, Seq}} rather than silently skipping (REQ-009).
-callback get_receipt(ReceiptId, State) ->
    {ok, [Entry]} | {error, not_found} | {error, Reason}.

%% Health.
%%
%% Returns the backend's current readiness for writes and reads. Surfaced via
%% /readyz (REQ-010).
-callback health(State) -> #{writable := boolean(),
                             readable := boolean(),
                             lag_ms   := non_neg_integer() | undefined,
                             notes    := [binary()]}.
```

**Concurrency model.** The backend is called from a single `gen_server` (the storage process). Implementations MAY assume serial calls and MUST NOT introduce silent re-entrancy.

**Schema-version handling.** The `Entry` map is the v1 shape. New fields MAY be added in future versions; backends MUST refuse to load entries whose version they do not declare support for ([[#REQ-006]]).

Implements:
- [[#REQ-001]]
- [[#REQ-002]]
- [[#REQ-003]]
- [[#REQ-004]]
- [[#REQ-005]]
- [[#REQ-006]]
- [[#REQ-007]]
- [[#REQ-009]]
- [[#REQ-010]]

Verified by:
- [[#TEST-001]]
- [[#TEST-002]]
- [[#TEST-003]]
- [[#TEST-004]]
- [[#TEST-005]]
- [[#TEST-006]]
- [[#TEST-007]]
- [[#TEST-009]]
- [[#TEST-010]]

---

## Purity Boundary Map

### Pure Core (no I/O, no shared state, deterministic)

- `cbcl_storage_entry:from_bytes/1` — parse a binary into the `Entry` map; returns `{ok, Entry} | {error, Reason}`. No effects.
- `cbcl_storage_entry:to_bytes/1` — serialise an `Entry` into canonical bytes for storage. No effects.
- `cbcl_storage_entry:validate_seq/2` — verify monotonic sequence-number invariant on an in-memory receipt sequence. No effects.

### Effectful Shell (orchestrates I/O, calls pure core)

- `cbcl_storage` (gen_server) — orchestrates calls, holds backend state.
- `cbcl_storage_disk_log` — disk_log backend implementation. Writes, fsyncs, reads.
- `cbcl_storage_ets` — ETS backend implementation. In-memory, ephemeral.
- (future) `cbcl_storage_mnesia`, `cbcl_storage_external_*` — adapter shells.

### Boundary Contracts (data types crossing the boundary)

- `#cbcl_entry{}` record — message + metadata, validated on read and write.
- Backend behaviour callbacks — see [[#CON-001]].

### Dependency Rule

Backend implementations depend on `cbcl_storage_entry` for parsing/serialisation. `cbcl_storage_entry` MUST NOT depend on any backend module. Enforced by build configuration and by review.

### Enforcement

- `xref` checks at build time enforce the no-shell-import-into-core rule for `cbcl_storage_entry`.
- A `dialyzer` contract spec is maintained for every callback in [[#CON-001]].

---

## Tests

### TEST-001: Durable write before ack

**Type:** Positive.

**Scenario.** Submit a receipt write. Kill the BEAM (`kill -9`) after the write returns but before any further work. Restart. Read the receipt. The entry SHALL be present.

**Setup.** disk_log backend on tmpfs to reproduce, then on a real disk to verify.

Validates: [[#REQ-001]]

### TEST-002: Append-only enforcement

**Type:** Negative-input.

**Scenario.** Attempt to call any mutating operation on a stored entry. The interface SHALL expose no such operation. Static check via dialyzer of every implementer.

Validates: [[#REQ-002]]

### TEST-003: Sequence-preserving retrieval

**Type:** Positive + negative-output.

**Positive.** Write entries in order for a single receipt. Read back. Order matches.

**Negative-output.** Write entries out-of-Seq order (e.g., Seq=2 before Seq=1). Read back. Either retrieval blocks until the gap fills, OR returns `{error, {gap, 1}}`. Reading SHALL NOT silently elide the gap or reorder.

Validates: [[#REQ-003]]

### TEST-004: Backend swap

**Type:** Positive.

**Scenario.** Configure ETS backend in test env. Configure disk_log backend in dev env. Same test suite passes against both with no code changes outside config.

Validates: [[#REQ-004]]

### TEST-005: Idempotent and conflicting writes

**Type:** Positive + negative-output.

**Positive.** Write entry E at (R, 1). Write byte-identical E at (R, 1). Second call returns `{ok, idempotent}`; state unchanged.

**Negative-output.** Write entry E at (R, 1). Write E' (different bytes) at (R, 1). Second call returns `{error, conflict}`; state unchanged (original E recoverable).

Validates: [[#REQ-005]]

### TEST-006: Schema-version refusal

**Type:** Negative-input.

**Scenario.** Construct a directory containing an entry with schema-version `v2` (unknown to the current backend). Start the router. Reads of that receipt SHALL return `{error, {unsupported_version, v2}}`. Writes of new entries SHALL succeed.

Validates: [[#REQ-006]]

### TEST-007: Crash mid-write

**Type:** Property + adversarial.

**Property.** For all sequences of writes interrupted by simulated crashes, recovery yields a prefix of the writes that completed before the crash. No partial entry is ever visible.

**Implementation.** Use a fault-injection harness wrapping the backend's write path; simulate crash at every internal step.

Validates: [[#REQ-007]]

### TEST-008: Dialect store independence

**Type:** Positive.

**Scenario.** Configure receipt-log backend as disk_log. Configure dialect-store as ETS. Cycle the dialect store (clear and refill via re-teach). Receipt log unaffected.

Validates: [[#REQ-008]]

### TEST-009: Grammar enforcement on read

**Type:** Negative-input.

**Scenario.** Plant a corrupted entry in the on-disk format (e.g., truncated S-expression). Read the receipt. SHALL return `{error, {corrupt, Seq}}`, not parse-and-pass.

**Adversarial.** Fuzz the on-disk byte stream (see also [[#Verification Strategy]]). No fuzzed input causes a read to return success with malformed content.

Validates: [[#REQ-009]]

### TEST-010: Health affects readyz

**Type:** Positive + negative-output.

**Positive.** Healthy backend → `/readyz` returns 200.

**Negative-output.** Stop the disk_log writer (simulated I/O error). `/readyz` returns non-200 within one health-check interval.

Validates: [[#REQ-010]]

### TEST-101: Write latency under load

**Type:** Property (statistical).

**Scenario.** Sustained 1000 writes/sec for 60 seconds on disk_log backend. Measure write latency distribution. p95 ≤ 10 ms, p99 ≤ 50 ms.

Validates: [[#NFR-001]]

### TEST-102: Read latency

**Type:** Property (statistical).

**Scenario.** Pre-load 100k receipts of typical (~2 KB) size. Sample 1000 reads. p95 ≤ 20 ms, p99 ≤ 100 ms.

Validates: [[#NFR-002]]

### TEST-103: Recovery time

**Type:** Positive.

**Scenario.** Load 1M entries. Restart router. Time from BEAM start to first successful `/receipts/:id` read returning a known entry. p95 ≤ 5 s.

Validates: [[#NFR-003]]

### TEST-104: RPO=0 verification

**Type:** Property + adversarial.

**Scenario.** Producer submits N writes. Kill BEAM at random intervals. After restart, all writes that received a successful ingress response (HTTP 200 with `receipt_id`) SHALL be retrievable. No false acks.

Validates: [[#NFR-004]]

### Verification Strategy

Per [[PROTO-001]] [[#Verification and Testing Techniques]]:

- **Example-based** for [[#TEST-001]], [[#TEST-004]], [[#TEST-008]], [[#TEST-010]] — discrete behaviour checks.
- **Property-based** for [[#TEST-003]], [[#TEST-005]], [[#TEST-007]], [[#TEST-101]]–[[#TEST-104]] — invariants over input sequences.
- **Fuzzing** for [[#TEST-009]] — on-disk byte stream is a trust boundary per [[LangSec]] obligations; required by [[PROTO-001]].
- **Mutation testing** REQUIRED for `cbcl_storage_entry` (pure core) before declaring the spec implemented. Per [[PROTO-001]] this catches tautological tests in the parse/serialise round-trip.
- **Adversarial testing** REQUIRED before declaring convergence: a fresh-context agent attempts to find backend-specific behaviours that violate the interface contract.

The storage backend sits at a trust boundary (Tier 2 per [[PROTO-001]] tier system: core business logic + APIs). Cross-model review of the interface contract and at least one backend implementation is required before merge.

---

## Observability

### OBS-001: Write throughput and latency

Prometheus metrics:

- `cbcl_storage_writes_total{backend=...,result=...}` — counter.
- `cbcl_storage_write_duration_seconds{backend=...}` — histogram with buckets covering 1 ms to 1 s.

Trace:
- [[#NFR-001]]

### OBS-002: Storage growth

- `cbcl_storage_entries_total{backend=...}` — gauge.
- `cbcl_storage_bytes_total{backend=...}` — gauge.

Trace:
- [[#NFR-005]]

### OBS-003: Backend health

- `cbcl_storage_writable{backend=...}` — gauge (0|1).
- `cbcl_storage_readable{backend=...}` — gauge (0|1).
- `cbcl_storage_replication_lag_ms{backend=...}` — gauge (where applicable).

Trace:
- [[#REQ-010]]

### OBS-004: Read latency

- `cbcl_storage_read_duration_seconds{backend=...}` — histogram.
- `cbcl_storage_reads_total{backend=...,result=...}` — counter (result ∈ {ok, not_found, corrupt, error}).

Trace:
- [[#NFR-002]]

### OBS-005: Recovery telemetry

On startup, emit:

- `cbcl_storage_recovery_duration_seconds{backend=...}` — gauge for the most recent startup.
- `cbcl_storage_recovery_entries_scanned{backend=...}` — gauge.

Trace:
- [[#NFR-003]]

---

## LangSec considerations

The on-disk store is a [[Trust Boundary]] — entries written by an earlier process generation are inputs to the current one. [[LangSec]] obligations from [[PROTO-001]] Constitutional Principle 14 apply.

| Obligation | How this spec satisfies it |
| --- | --- |
| Define the input language formally | [[#ADR-005]] pins the on-disk format as canonical CBCL S-expression, whose grammar is in [[cbcl-rs/specs/SPEC-002-structural-contracts.md]] |
| Recognise before acting | [[#REQ-009]] mandates parsing before returning to caller |
| No ad-hoc parsers | The Lean-verified CBCL parser is the recogniser ([[#ADR-005]]) |
| Be conservative on read | [[#REQ-006]] refuses unknown schema versions; [[#TEST-009]] verifies refusal of malformed input |
| One parser per language | The canonical CBCL parser serves both wire and disk |
| Minimise grammatical power | No new grammar introduced; storage format is the wire grammar restricted to entries (no streaming meta-syntax) |
| Separate recognition from interpretation | The pure-core parse step ([[#Purity Boundary Map]]) returns a typed `#cbcl_entry{}`; the effectful shell consumes only typed records |

---

## Migration

Current `cbcl-storage.lfe` is a single ETS table managed by a `gen_server`. Migration path:

1. **Slice 1 (in this spec).** Refactor `cbcl-storage.lfe` to call out to a behaviour-conformant module. Initial behaviour implementation is `cbcl_storage_ets` (preserves current behaviour exactly).
2. **Slice 2.** Implement `cbcl_storage_disk_log`. Default selection moves to disk_log in production configuration. ETS remains the default in test environments.
3. **Slice 3.** Implement migration tool for in-memory state preservation across upgrade (operational nicety; not load-bearing because the current state is anyway lost on restart).
4. **Slice 4** (out of scope for this spec). Mnesia and external-store adapters.

Slices 1–3 are sized for the implementation plan referenced in [[plans/message-persistence-impl.spl]].

---

## Open questions

- **Retention policy.** This spec does not specify how old receipts are aged out. For Fly.io single-node deployments, disk is bounded; some retention is needed. Open: do we expose retention as a backend-level configuration (per-backend) or as an orthogonal concern (a separate retention process)? Recommended: orthogonal, so retention is independently configurable and observable.
- **Receipt sharding.** Receipts grow unbounded with traffic. At scale, a single disk_log file becomes a bottleneck. Open: when does sharding become necessary, and how is it surfaced (transparent inside the backend, or visible at the interface)?
- **Cross-node replication.** Once multi-node is on the roadmap, do we adopt a replicated backend (Mnesia, RAFT-on-disk) or layer replication above the backend interface (e.g., write-fanout in `cbcl_storage`)? Decision deferred until the multi-node deployment story is concrete.
- **Encryption at rest.** Some deployments require disk encryption for the receipt log. Open: backend-level (each backend implements its own) or shell-level (`cbcl_storage` encrypts before calling `append`, decrypts after `get_receipt`). Shell-level is simpler but couples key management to the router; backend-level is more flexible but multiplies the audit surface.

---

## Why a separate spec

The receipt-log persistence problem is named in [[SPEC-009-dialect-distribution]] as an "open follow-up" but conflated there with the dialect store, which has different durability requirements. This spec isolates the receipt-log concerns, defines the interface formally, and pins the requirements every backend must meet. Future backend-specific work (Mnesia, external stores) will be implementation specs ([[IMPL-###]]) referencing this one.
