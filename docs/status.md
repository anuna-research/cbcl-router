# Status

Working substrate. The router parses, dispatches, distributes dialects, stays up under supervision, and dedupes producer retries via the standard Idempotency-Key header (SPEC-011). The SPEC-011 work added 35 new tests verified locally (31 idempotency + 4 HTTP wire); the pre-existing parser, dispatcher, and dialect-distribution suites all stay green (~55 tests passing in the SPEC-011-touched modules). The full ~230-test run including the crypto/auth-shell suites is gated on a working `enacl` NIF build, which has a pre-existing OTP compatibility issue tracked separately.

## Implemented

- [x] OTP supervision topology
- [x] HTTP ingress endpoint accepting CBCL bytes
- [x] WebSocket agent connection (hello, message routing, meta-frame forwarding)
- [x] Full CBCL grammar: Layer 1 (S-expr + CSEXP), Layer 2 (simple / meta / wrapped messages), Layer 3 (dialect definitions), canonical serialiser
- [x] Differential testing against the Lean-derived oracle from [cbcl-rs](https://codeberg.org/anuna/cbcl-rs) — **156/156** vectors green, plus `fuzz_against_lean.py` driving the live Lean binary (see [PARSER-STATUS.md](PARSER-STATUS.md))
- [x] R1–R4 safety-constraint verification: no-recursion, resource bounds, core preservation, Ed25519 signatures
- [x] ETS-backed receipt log with `(receipt_id, seq)` keys
- [x] Shared-secret bearer for producer ingress (`Authorization: Bearer shr_<key>.<secret>` against the configured allow-list)
- [x] SPEC-007 cryptographic agent auth — SPAKE2 onboarding over WebSocket using BIP39 3-word mnemonics, Ed25519 challenge/response, JWT issuance for subsequent API calls, admin endpoints for mnemonic issuance and revocation. Operator walkthrough in [AGENT-AUTH.md](AGENT-AUTH.md); protocol reference in [../specs/SPEC-007-crypto-agent-auth.md](../specs/SPEC-007-crypto-agent-auth.md). Not yet through Tier-1 adversarial review.
- [x] Dispatcher with dialect-keyed routing — least-loaded + thread-affinity selection (SPEC-001 REQ-008): a frame in dialect X goes to the agent advertising X with the lowest in-flight count; a follow-up carrying `:thread R` whose original handler still owns the work routes back there. Affinity is scoped to dialect — a thread can't smuggle dialect-Y work to an X-only agent.
- [x] Dialect distribution (SPEC-009) slices 1 + 2 + 3 — `(meta (teach …))` registration with content-addressed (SHA-256) digest, `(meta (query (speak? …)))` discovery, `(meta (query (list)))` enumeration, `(meta (subscribe …))` push fan-out to subscribed agents on new teach (exact / prefix / wildcard patterns), `(meta (unsubscribe))` explicit leave scoped to the current WebSocket pid
- [x] Idempotent producer submission (SPEC-011) — `Idempotency-Key` header on `POST /ingress/v1/messages` is validated (1–255 bytes printable ASCII), persisted alongside the receipt, and looked up on retry. Same-principal retries collapse to the existing receipt with `idempotent_replay: true` and the receipt's actual current state; cross-principal collisions return 409 with a byte-exact constant body that discloses nothing about the original receipt. Meta requests are explicitly out of scope (content-idempotent at the protocol layer). V1 retention is until-router-restart under the in-memory substrate; durable retention follows the SPEC-041 follow-up.

## Stubbed or missing

- [ ] R5 shape + causal verification
- [ ] Supervision policies (fail_stop, redispatch)
- [ ] RFC 9421 webhook signing
- [ ] External JWT / OIDC authenticator (in-tree JWT issuance after SPEC-007 challenge is implemented; this entry is about accepting third-party-issued tokens)
- [ ] DID authenticator
- [ ] Argon2id for shared-secret verification (currently constant-time eq on plaintext)
- [ ] Firehose subscription endpoint
- [ ] Peer-to-peer `(meta (teach @<other-agent> …))` forwarding — SPEC-009 follow-up; the recipient resolves correctly but the proxy returns `agent-teach-proxy-not-implemented` until the WS push is wired
- [ ] Authority gating for SPEC-009 teaches (currently any authenticated principal; teaching principal is recorded for audit)
- [ ] Prometheus metrics
- [ ] Mnesia substrate — dialect store, subscription store, and receipt log are ETS-only; lost on restart

## Capacity (estimated, not benchmarked)

From code inspection on the current Fly target (shared-cpu-1x, 512 MB): every ingress message serialises through a single `cbcl-dispatcher` gen_server, and agent selection does an `ets:tab2list` scan of the registry — so throughput sits around **a few hundred to ~2k msg/sec sustained**, and **~5–10k concurrent agent WebSockets** before selection latency dominates. Cowboy `max_connections` and BEAM scheduler flags (`+K`, `+sbt`) are untuned and would need raising to push past that. No load harness has been run; these are architectural ceilings, not measurements.
