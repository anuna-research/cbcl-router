---
id: SPEC-008
title: Rust Parser Adoption — Replace LFE Parser with `cbcl-erl` NIF
status: implementing
version: 0.3.0
audience: router-maintainers, deploy-operators
created: 2026-04-29
source-protocol: ../../handbook/engineering/usdd-agent-protocol.md
related:
  - ./SPEC-007-crypto-agent-auth.md
  - ../../cbcl-rs/specs/SPEC-009-erlang-binding.md  # upstream binding crate spec — REQUIRED reading
  - ../../cbcl-rs/specs/SPEC-002-structural-contracts.md
  - ../../cbcl-rs/specs/SPEC-003-verification-lattice.md
  - ../plans/parser-parity.spl
  - ../plans/parser-correctness.spl
  - ../plans/parser-compliance.spl
license: CC BY 4.0
---

# SPEC-008: Rust Parser Adoption — Replace LFE Parser with `cbcl-erl` NIF

## Information Table

| Field | Value |
| --- | --- |
| Document ID | SPEC-008 |
| Title | Rust Parser Adoption — Replace LFE Parser with `cbcl-erl` NIF |
| Status | implementing |
| Version | 0.3.0 |
| Date | 2026-04-29 |
| Owners | Anuna Research |
| Primary audience | Router maintainers, deploy operators |
| Coordination plan | TBD — `../plans/rust-parser-bindings.spl` |
| Source protocol | `../../handbook/engineering/usdd-agent-protocol.md` |
| AI Trust tier | Tier 2 — protocol parsing at trust boundary; cross-model review + human review required |
| Depends on | `cbcl-rs/specs/SPEC-009-erlang-binding.md` (upstream binding crate definition) |
| Successor (planned) | SPEC-011 — structural contract enforcement (deferred until cbcl-rs SPEC-002 leaves `draft`) |

---

## 0. Implementation Notes (v0.3.0, 2026-04-29)

The router has no production users at this point. The originally planned soak window (REQ-003 default `parser_backend=lfe` for one release; REQ-006 LFE parser removal ≥ 14 days post production cutover) is therefore unnecessary and has been collapsed: the LFE parser, the feature flag, the `both` mode, the disagreement counter, and the rollback runbook are all gone. The cbcl-erl NIF is the only parser path. Sections below preserve the historical motivation; the deltas:

- **REQ-003 (feature-flagged cutover) — superseded.** No flag, no fallback. The `parser_backend` config key, the `CBCL_PARSER_BACKEND` env var override, and the `both` dispatch mode have been removed.
- **REQ-006 (LFE parser removal) — done early.** `apps/cbcl_router/src/cbcl-parser.lfe` is now ~250 lines: thin facade + NIF-shape-to-LFE-shape translator + strict-mode post-validation. The hand-rolled grammar and AST machinery (parse, parse-expr, parse-list, parse-string, parse-keyword, parse-number, parse-recipient, parse-symbol, ast→message, ast→simple-message-strict, ast→simple-message-lax, ast→wrapped-*, ast→meta-*, params→map, skip-ws, take-symbol-chars, take-digits, escape-char, to-canonical, etc.) are deleted. `parse/1` and `to-canonical/1` exports are dropped.
- **`cbcl-vector-diff.lfe` reduced.** The sexpr / dialects / r1-r4 / pipeline suites depended on the LFE parser's AST surface and have been removed (~1500 lines deleted). Only `run-nif-conformance` survives, walking the message-shape JSON files (simple, lang, meta, wrapped, invalid). `strings.json` and `canonicalization.json` are left to cbcl-rs's own conformance suite — they test the parser's sexpr-level / canonical-encoding behaviour, which the BEAM binding does not expose.
- **OBS-001 + OBS-002 lost the `backend` label.** With one backend, the label is uninformative. Counter is now `cbcl_router_parse_total{outcome}`; histogram `cbcl_router_parse_duration_seconds` (no labels). The disagreement counter `cbcl_router_parse_disagree_total` is removed.
- **`docs/PARSER-ROLLBACK.md` deleted.** No fallback exists; the runbook documented a path that no longer applies.
- **Test surface shrank.** `cbcl-parser-tests.lfe` was rewritten to exercise only the public facade (10 tests covering simple/lang/meta/wrapped + strict-mode rejections). `cbcl-parser-dispatcher-tests.lfe` deleted (no dispatcher to test).

Verification at the cutover point:

- `rebar3 eunit` — 193 → **186** tests pass (the dispatcher test suite is gone; the new facade tests replace it).
- `cbcl-vector-diff:run-nif-conformance` against the 5 binding-applicable JSON files — **31/31** vectors pass.

The historical body below is preserved for context and audit; treat the bullets above as authoritative for current behaviour.

---

## 1. Purpose

The router currently ships a hand-rolled CBCL parser in LFE (`apps/cbcl_router/src/cbcl-parser.lfe`, 454 lines) that runs alongside the canonical Rust parser in `cbcl-rs`. Two parsers means two grammars to keep in sync; the differential test harness (`cbcl-vector-diff.lfe`, 1500+ lines) exists precisely to catch divergence. As `cbcl-rs` adds protocol-level structural contracts (SPEC-002, SPEC-003), the cost of maintaining a parallel LFE implementation grows from a parser to a parser-plus-lattice.

This specification defines the router's **adoption** of the `cbcl-erl` Erlang binding crate — pinning, build wiring, LFE facade preservation, feature-flagged cutover, vector-diff harness repurposing, and LFE parser removal. The binding crate itself — its API surface, term mapping, error taxonomy, fuzz baseline, conformance obligations — is specified upstream in `cbcl-rs/SPEC-009`. SPEC-008 describes only how this router consumes that crate.

The scope is bounded to **message parsing** and **dialect verification**. Structural contract enforcement (SPEC-002) is deferred to SPEC-011 because building bindings against a `draft` upstream specification creates churn.

The design is motivated by four properties:

1. **Single source of truth for the grammar.** One parser implementation (cbcl-rs), exercised by the router via the upstream `cbcl-erl` binding. Differential drift becomes impossible by construction.
2. **Reuse of upstream verification work.** Dialect verification (R1/R2/R3 rules) already exists in `cbcl-core`. Re-implementing it in LFE is duplicated effort.
3. **Operational reversibility.** The cutover happens behind a config flag with the LFE parser retained as fallback for at least one release. The vector-diff harness is repurposed from divergence detection to binding-conformance testing.
4. **Forward compatibility with structural contracts.** Once cbcl-rs SPEC-002 ratifies, SPEC-011 binds those types into `cbcl-erl` and the router consumes them with no second integration project.

---

## 2. Scope

**In scope:**

- Pinning a specific `cbcl-rs` revision and reproducing it in CI and Docker builds.
- The rebar3 build hook that produces `libcbcl_erl.{so,dylib}` in `apps/cbcl_router/priv/`.
- Preserving the existing `cbcl-parser` LFE module name and signatures so call sites in `cbcl-ingress-handler.lfe`, `cbcl-agent-ws.lfe`, and `cbcl-dispatcher.lfe` are unmodified.
- The runtime feature flag (`parser_backend = nif | lfe | both`) that gates the cutover.
- Repurposing `cbcl-vector-diff.lfe` from LFE-vs-Rust divergence detection to NIF-binding conformance.
- The LFE parser removal timeline.

**Out of scope (specified upstream in `cbcl-rs/SPEC-009`):**

- The `cbcl-erl` crate's existence, API surface, term mapping, error taxonomy.
- The crate's fuzz resilience baseline and crash-containment guarantees.
- Cross-binding conformance suite participation.

**Out of scope (deferred to future specs):**

- Structural contract enforcement (SPEC-002 / SPEC-003) — SPEC-011.
- The CSEXP receipt parser (`cbcl-csexp.lfe`) — small, router-internal, no upstream equivalent today.
- The `cbcl_ristretto` libsodium NIF — separate concern, unaffected.

---

## 3. User Profiles

### 3.1 Router Maintainer

Goals: edit LFE handler code without learning Rust; trust that "the parser" is the parser; have a single place to file parser bugs (upstream cbcl-rs).

### 3.2 Deploy Operator

Goals: reproducible Docker builds; known build-time and image-size impact; a clear rollback path if the NIF misbehaves in production.

---

## 4. Functional Requirements

### REQ-001: LFE Facade Preservation

The LFE module `cbcl-parser` SHALL remain at its current path with its public function signatures unchanged. Internally the implementation SHALL delegate to the NIF module `cbcl_erl` (specified in `cbcl-rs/SPEC-009/CON-001`). Call sites in `cbcl-ingress-handler.lfe`, `cbcl-agent-ws.lfe`, and `cbcl-dispatcher.lfe` SHALL NOT be modified by this specification.

**Rationale:** Minimises blast radius; isolates the swap to one module.

**Trace:**
- TEST-001

### REQ-002: Vector-Diff Harness Repurposing

The differential test harness `cbcl-vector-diff.lfe` SHALL be retained and reconfigured to compare the NIF output against the canonical JSON vectors in `cbcl-rs/test-vectors/` directly, rather than against the LFE parser. The harness SHALL run in CI on every change to either the cbcl-rs SHA pin or the LFE facade.

**Rationale:** With one parser shared by Rust and BEAM, the harness's original job (catching LFE/Rust divergence) disappears. It is repurposed as a router-side conformance gate complementing the upstream gate in `cbcl-rs/SPEC-009/REQ-006`.

**Trace:**
- TEST-002

### REQ-003: Feature-Flagged Cutover

The LFE facade SHALL support a runtime configuration flag (`cbcl_router, parser_backend`) accepting values `nif | lfe | both`. Under `both`, every parse request SHALL run against both implementations and log discrepancies via telemetry. The default SHALL be `lfe` for one release after the NIF lands, then `nif` thereafter.

**Trace:**
- TEST-003
- OBS-001

### REQ-004: cbcl-rs Revision Pinning

The router build SHALL pin a specific cbcl-rs git revision via the mechanism declared in ADR-001. The pinned revision SHALL be identical across local development, CI, and the production Dockerfile. A CI check SHALL fail the build on disagreement between the pin locations.

**Trace:**
- TEST-004
- ADR-001

### REQ-005: Build Integration

After `rebar3 compile`, `apps/cbcl_router/priv/libcbcl_erl.{so,dylib}` SHALL exist and export the symbols declared by `cbcl-rs/SPEC-009/CON-001` and `CON-002`. The build SHALL fail with a clear error if cargo or the cbcl-rs source tree is unavailable.

**Trace:**
- TEST-005
- CON-001

### REQ-006: LFE Parser Removal Timeline

The LFE parser implementation in `apps/cbcl_router/src/cbcl-parser.lfe` SHALL be removed no earlier than 14 days after the `nif` backend has been the default in production. The facade module SHALL remain (with NIF-only delegation). This requirement is satisfied by a tombstone commit referencing the production cutover date.

**Rationale:** Buffer for production rollback. The LFE parser is small (454 lines) and adds little maintenance burden during the buffer period.

**Trace:**
- TEST-006 (audit)

---

## 5. Non-Functional Requirements

### NFR-001: Parse Latency Non-Regression

The NIF-backed parse path SHALL achieve p50 latency ≤ the current LFE parser's p50 and p99 latency ≤ 1.2× the current LFE parser's p99, measured against the production message size distribution at 1000 RPS sustained load.

**Why this bound:** The NIF crosses a BEAM boundary (term encoding cost) where the LFE parser does not. A small p99 regression is acceptable; a p50 regression indicates a binding misuse (wrong scheduler class, allocation pathology) and is a release blocker.

**Concrete numbers:** Replace the relative bound with absolute μs values measured from production before promoting this spec to `approved`. See Open Question 1.

**Trace:**
- TEST-NFR-001
- OBS-002

### NFR-002: Build-Time Impact

A clean `rebar3 compile` SHALL complete within 1.5× the pre-NIF baseline on the reference CI runner. Incremental rebuilds (no Rust source changes) SHALL be unaffected (cargo's own incremental cache).

**Trace:**
- TEST-NFR-002

### NFR-003: Docker Image Size Delta

The router's Docker image size SHALL grow by ≤ 12 MB vs. the pre-NIF baseline.

**Trace:**
- TEST-NFR-003

---

## 6. Architecture Decisions

### ADR-001: cbcl-rs Revision Pinning Mechanism

**Decision:** Pin the cbcl-rs revision via a SHA in the Dockerfile and a top-level `cbcl-rs.sha` text file at the router repo root. CI and Docker clone cbcl-rs at the pinned SHA. Local development uses the existing sibling checkout at `../cbcl-rs/` without a submodule.

**Alternatives considered:**

- **Git submodule at `vendor/cbcl-rs/`** — pin lives in `.gitmodules`. Rejected: contributors forget `--recursive`, and submodule SHA bumps are noisy in PR diffs.
- **Pre-built artifact published from cbcl-rs CI** — decouples builds entirely. Rejected as overkill until there is a second BEAM consumer; revisit when SPEC-010 establishes a distribution matrix.
- **Cargo git dep with `rev = "..."`** — does not apply because the router is not a Cargo project; cbcl-erl is built as a side-effect of `rebar3 compile`, not as a Cargo dependency of the router.

**Tradeoff accepted:** SHA bumps require a commit in this repo (touching `cbcl-rs.sha` and the Dockerfile). The pin lives in two places; a CI check (REQ-004) enforces agreement.

**Migration trigger:** When `cbcl-rs/SPEC-010` ratifies a SemVer policy and `cbcl-core` is published to crates.io, this ADR is superseded by a follow-up that switches the router to a published-artifact dependency. SHA pinning is a single-consumer optimisation; do not let it ossify.

### ADR-002: Adopt the NIF Binding Rather Than Running cbcl-cli as a Port

**Decision:** The router consumes `cbcl-erl` in-process as a NIF rather than running `cbcl-cli` (or any other Rust binary) as an external Erlang port.

**Rationale:** The upstream `cbcl-rs/SPEC-009/ADR-001` already chose NIF over port for the binding crate's design. This downstream ADR records that the router accepts that decision rather than building a separate port-based integration to wrap `cbcl-cli`.

**Alternatives considered:**

- **External port executable** — safer scheduler isolation (a port crash does not kill the BEAM) but adds 50–200 μs of IPC per parse on the ingress hot path. Rejected on NFR-001 grounds. Revisit if upstream fuzz testing (`cbcl-rs/SPEC-009/NFR-002`) reveals unfixable robustness issues.
- **Skip the swap entirely; keep the LFE parser** — viable today, but compounds technical debt as cbcl-rs adds SPEC-002 contract enforcement. Rejected on the maintenance argument in §1.

**Tradeoff accepted:** A panic in `cbcl-erl` crashes the router's BEAM scheduler. The router relies on upstream's hardening commitments (`cbcl-rs/SPEC-009/REQ-005` and `NFR-002`). A router-side fuzz harness running production traffic samples through the NIF complements upstream's fuzzing without duplicating it.

---

## 7. Contracts

### CON-001: Build Integration Contract

**Pre-conditions:**
- `cbcl-rs.sha` exists at the router repo root and contains a 40-character SHA-1 hex string.
- The Rust toolchain available at build time satisfies `cbcl-rs`'s `rust-toolchain.toml` minimum.
- The cbcl-rs source tree is reachable (sibling checkout in dev, fresh clone in CI/Docker).

**Post-conditions:**
- After `rebar3 compile`, `apps/cbcl_router/priv/libcbcl_erl.{so,dylib}` exists.
- The artefact's SONAME / install_name is consistent with the symbol expectations declared by the `cbcl_erl` Erlang module.
- A boot-time log line records the cbcl-rs SHA baked into the artefact (per `cbcl-rs/SPEC-009/OBS-001`).

**Failure model:** Missing cargo, missing cbcl-rs source, or a failing cbcl-erl `cargo build` SHALL fail `rebar3 compile` with a clear error citing `cbcl-rs.sha` and the Dockerfile pin.

**Implements:** REQ-004, REQ-005.

### CON-002: LFE Facade Surface (External API)

The `cbcl-parser` LFE module SHALL continue to export:

```
parse-message/1 :: bytes() -> #(ok message()) | #(error reason())
parse-message-lax/1 :: bytes() -> #(ok message()) | #(error reason())
parse/1 :: bytes() -> #(ok ast()) | #(error reason())
to-canonical/1 :: ast() -> bytes()
```

The internal AST representation MAY change as a result of NIF delegation; downstream consumers SHALL treat the `ast()` return value as opaque (existing call sites do).

**Implements:** REQ-001.

---

## 8. Test Specifications

| ID | Description | Technique | Tier |
|---|---|---|---|
| TEST-001 | Existing handler tests pass with NIF facade in `nif` mode | Integration | 3 |
| TEST-002 | Vector-diff harness reconfigured against NIF; runs in router CI | Integration | 2 |
| TEST-003 | Feature flag toggles backend; `both` mode logs discrepancies via OBS-001 | Integration | 3 |
| TEST-004 | CI check: `cbcl-rs.sha` and Dockerfile pin agree | Build-system | 4 |
| TEST-005 | Clean `rebar3 compile` produces `priv/libcbcl_erl.{so,dylib}` on Linux + macOS | Build-system | 4 |
| TEST-006 | Audit: LFE parser removal commit references the production cutover date | Process | 4 |
| TEST-NFR-001..003 | Non-functional requirement verification per §5 | Benchmark | 3 |

**Verification techniques selected** (per USDD §Verification): example-based for the existing handler suite, build-system tests for the cargo/rebar3 integration, benchmark-driven NFR verification against production traffic samples. The fuzzing baseline is owned upstream (`cbcl-rs/SPEC-009/NFR-002`); the router does not duplicate it but MAY add a harness that replays production traffic samples through the NIF as a smoke test.

---

## 9. Purity Boundary Map

### Pure Core (no I/O, no shared state, deterministic)
- `cbcl-core` and `cbcl-parser` (upstream Rust) — owned by `cbcl-rs/SPEC-009/§9`.

### Effectful Shell (orchestrates I/O, calls pure core)
- `cbcl_erl` NIF — owned by `cbcl-rs/SPEC-009`.
- `cbcl-parser.lfe` (LFE facade) — receives binaries from Cowboy/WS handlers, returns tuples to the dispatcher.
- Cowboy ingress and WebSocket handlers — I/O at the network boundary.

### Boundary Contracts
- Cowboy/WS handler ↔ LFE facade: `binary()` (request body) → `#(ok message()) | #(error reason())`.
- LFE facade ↔ `cbcl_erl` NIF: see `cbcl-rs/SPEC-009/CON-001`.

### Dependency Rule
Dependencies point inward: handlers → LFE facade → `cbcl_erl` → `cbcl-parser`/`cbcl-core` (pure). The pure core MUST NOT call back into the BEAM (statically guaranteed by rustler).

### Enforcement
- Existing `scripts/check-boundary.escript` is extended to assert that `cbcl-parser.lfe` calls only `cbcl_erl:*` and not raw `erlang:*` parsing primitives once REQ-001 is satisfied.
- Upstream enforcement of the Rust side is the responsibility of `cbcl-rs/SPEC-009/§9`.

---

## 10. Observability

### OBS-001: Parser Backend Metric

A counter `cbcl_router_parse_total{backend="nif|lfe", outcome="ok|error"}` SHALL be exposed at `/metrics`. Under `parser_backend=both`, a separate counter `cbcl_router_parse_disagree_total` SHALL be incremented on each output-shape disagreement.

### OBS-002: Parse Latency Histogram

A histogram `cbcl_router_parse_duration_seconds{backend}` SHALL track per-call duration with buckets aligned to NFR-001's measurement grain.

### OBS-003: NIF Load Status

A boot-time log line at `info` level SHALL record the cbcl-rs SHA baked into `libcbcl_erl`, the cbcl-core version constant (per `cbcl-rs/SPEC-009/OBS-001`), and the NIF binary's SHA-256.

---

## 11. Open Questions

The following are explicitly unresolved and SHOULD be answered before promoting status from `draft` to `approved`:

1. **NFR-001 absolute numbers.** The current bound is relative ("≤ current LFE p50"). USDD §Ambiguity Resolution flags relative-only metrics as draft-only. Replace with absolute μs values measured from production p50/p99 baselines before approval.
2. **`cbcl-csexp.lfe` co-migration.** Out of scope here, but the receipt parser is a candidate for a future SPEC if cbcl-rs grows a canonical CSEXP module.
3. **Production smoke harness scope.** TEST-005 currently asserts the artefact exists; a stronger smoke test would replay 24h of anonymised production messages through the NIF as part of the staging gate. Decide whether that lives in this SPEC or in a deployment-specific process doc.
4. **SPEC-011 readiness.** SPEC-011 (structural contract enforcement) blocks on cbcl-rs SPEC-002 leaving `draft`. Confirm with cbcl-rs maintainers when that is expected and whether SPEC-008 ships before, alongside, or after SPEC-011 is opened.
5. ~~**Rollback runbook.** The feature flag defaults to `lfe` for one release, then flips. Document the explicit rollback procedure (env var override, redeploy steps, observability signals to monitor) before the flag-flip release.~~ **Resolved** by `docs/PARSER-ROLLBACK.md`.

Open questions covering the binding crate itself (scheduler class, error categorisation granularity, conformance schema versioning, threading audit) are tracked in `cbcl-rs/SPEC-009/§11` and are not duplicated here.

---

## 12. Status and Review

This specification is `draft`. Per USDD Constitutional Principle 12 (Adversarial Review), no implementation work begins until:

- Cross-model adversarial review of this document from a clean session.
- Human review by router maintainer.
- `cbcl-rs/SPEC-009` has reached `approved` (SPEC-008 cannot be implemented against a `draft` upstream).
- Stakeholder validation of NFR-001's latency budget against current production p50/p99 (Open Question 1).
- Resolution of all items in §11.

On promotion to `approved`, status moves to `implementing` and the coordination plan at `../plans/rust-parser-bindings.spl` becomes the source of truth for sequencing.

---

**END OF SPECIFICATION**
