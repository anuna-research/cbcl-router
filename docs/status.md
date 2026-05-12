# Status

Working substrate. The router parses, dispatches, distributes dialects, and stays up under supervision; **205 tests pass** (parser oracle, crypto, auth shell, dispatcher, dialect distribution, end-to-end).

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
