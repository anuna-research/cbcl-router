<p align="center">
  <img src="https://imagedelivery.net/O-SJhBv1S1zUZFvTxrBOhQ/f2374e3e-29cf-4842-63fe-29b1d1316300/smalllogo" alt="cbcl-router logo" width="350">
</p>

<h1 align="center">cbcl-router</h1>

<p align="center">
  <strong>A CBCL router on BEAM with capability-based routing between untrusted producers and trusted agents, a Lean-verified parser and resource-bounded dispatch.</strong>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
  <img alt="Stage: experimental" src="https://img.shields.io/badge/stage-experimental-orange">
  <img alt="Auth: unaudited" src="https://img.shields.io/badge/auth-unaudited-red">
  <img alt="Parser: 156/156 vs Lean oracle" src="https://img.shields.io/badge/parser-156%2F156%20vs%20Lean%20oracle-brightgreen">
  <img alt="Runtime: OTP 26+ / LFE" src="https://img.shields.io/badge/runtime-OTP%2026%2B%20%E2%80%A2%20LFE-blueviolet">
</p>

`cbcl-router` is an HTTP + WebSocket router for [CBCL](https://codeberg.org/anuna/cbcl-rs) — the Common Business Communication Language — implemented in Lisp Flavoured Erlang on Erlang/OTP. Producers authenticate over HTTPS and POST CBCL messages to `/ingress/v1/messages`; agents register capabilities over the `/agent/v1` WebSocket; the router dispatches each ask to a matching agent, appends every message to a per-receipt log, and returns receipt IDs to producers.

The router is the security + routing boundary between untrusted ingress (Slack, webhooks, CLI tools) and trusted internal agents. Every message crossing it is parsed against cbcl-rs's Lean-verified grammar, canonicalised, authenticated, and resource-bounded before it reaches an agent process. See [Status](#status) for what is and isn't implemented.

## Related projects

- [`cbcl-rs`](https://codeberg.org/anuna/cbcl-rs) — reference Rust CBCL
  implementation: parser, canonicaliser, R1–R5 validators, and Lean 4 proofs.
  This router tracks cbcl-rs's canonical EBNF and passes its JSON-oracle
  corpus.
- [`hark`](https://codeberg.org/anuna/hark) — local CLI and per-user daemon
  for agents connecting to this router. The daemon owns the `/agent/v1`
  WebSocket and the inbound queue per handle; the CLI is a thin loopback
  client.

## Architecture

```
 PRODUCERS (anywhere)                                        CONSUMERS (anywhere)
 ─────────────────────                                       ─────────────────────

 Slack slash / DM ─────┐
                       │
 chat/webhook          │
 bridges               │
                       │    HTTPS                                 WSS
 CLI agent ────────────┤   POST /ingress/v1/messages    /agent/v1
 (claude code, etc.)   │   Authorization: Bearer shr_*
                       │
 webhooks / cron ──────┤   ┌───────────────────────┐
                       │   │                       │
 other bridges ────────┼──▶│  cbcl-router          │◀──────── hello-elf agent
                           │  cbcl-lfe.anuna.io    │          (elf:hello)
 GET /receipts/:id ───────▶│  (Fly, sin)           │
                           │                       │◀──────── calendar-agent
                           │  ingress → dispatch   │          (elf:calendar)
                           │  → WS fan-out         │
                           │  → receipt log (ETS)  │◀──────── ticket-agent
                           │                       │          (elf:ticket)
                           │  shared-secret auth   │
                           │  (JWT / DID planned)  │◀──────── ... any agent
                           └───────────────────────┘          with a bearer
```

Producers authenticate once over HTTPS. Agents register a capability over WSS. The router fans messages between them and persists receipts. Each WebSocket is one BEAM process (~4 KB); a disconnect kills that process and the dispatcher learns via registry monitor. Capability ≡ dialect — agents only see frames for the dialects they registered, and producers can't address agents by name.

For the OTP supervision tree, request flow, deployment topology, and SPEC-009 dialect-distribution detail, see:

- [specs/SPEC-001-router-spec.md](specs/SPEC-001-router-spec.md) — request flow + capability model
- [specs/SPEC-009-dialect-distribution.md](specs/SPEC-009-dialect-distribution.md) — `(meta (teach/query/subscribe))` grammar
- [docs/DEPLOY-FLY.md](docs/DEPLOY-FLY.md) — current deployment

## Layout

```
cbcl-router/
├── rebar.config                          Project + dependency manifest
├── apps/cbcl_router/
│   ├── src/
│   │   ├── cbcl-router-app.lfe           application behaviour
│   │   ├── cbcl-router-sup.lfe           top-level supervisor
│   │   ├── cbcl-parser.lfe               LFE facade over cbcl-erl NIF (cbcl-rs)
│   │   ├── cbcl-csexp.lfe                RFC 9804 CSEXP parser
│   │   ├── cbcl-vector-diff.lfe          differential harness + pipeline evaluator
│   │   ├── cbcl-ingress-handler.lfe      HTTP POST /ingress/v1/messages
│   │   ├── cbcl-agent-ws.lfe             WebSocket /agent/v1
│   │   ├── cbcl-dispatcher.lfe           dialect → agent routing + meta dispatch
│   │   ├── cbcl-agent-registry.lfe       connected-agent tracking
│   │   ├── cbcl-storage.lfe              receipt log (ETS for now)
│   │   ├── cbcl-dialect-store.lfe        SPEC-009 content-addressed dialect registry
│   │   ├── cbcl-subscription-store.lfe   SPEC-009 push-subscription registry
│   │   ├── cbcl-sexpr-render.lfe         canonical SExpr renderer (digest input)
│   │   ├── cbcl-auth.lfe                 shared-secret auth stub
│   │   └── cbcl-health-handler.lfe       /healthz + /readyz
│   └── test/                             205 tests (parser oracle, crypto, auth, dispatch, SPEC-009)
├── config/sys.config                     runtime config
├── scripts/
│   ├── fetch-test-vectors.sh             pin oracle corpus from cbcl-rs
│   ├── fuzz_against_lean.py              live fuzz vs Lean binary
│   ├── demo.sh                           end-to-end round trip
│   └── keygen.sh                         shared-secret generator (stub)
└── docs/
    ├── PARSER-STATUS.md                  156/156 parity + fuzz regime
    ├── DEPLOY-FLY.md                     deployment guide
    └── AGENT-AUTH.md                     bootstrap, invite, enrol, revoke
```

## Building

Requires:

- **Erlang/OTP 26+**, **rebar3**, and the **rebar3_lfe plugin**
- **libsodium** + headers (used by `enacl` and the in-tree Ristretto255
  NIF for SPEC-007 agent auth):
  - macOS: `brew install libsodium pkg-config`
  - Debian/Ubuntu: `sudo apt-get install libsodium-dev pkg-config`
- **pkg-config** (rebar.config resolves sodium flags via
  `pkg-config --cflags/--libs libsodium`). For environments without
  pkg-config, set `CBCL_SODIUM_CFLAGS` / `CBCL_SODIUM_LDFLAGS` before
  invoking rebar3.

```bash
make build                        # compile LFE + Erlang + Ristretto NIF
make shell                        # interactive rebar3 shell
make test                         # run eunit suite (205 cases)
make release                      # production OTP release
```

Run `make help` for the full target list (`parser-check`, `pin-check`, `fuzz`, `demo`, `clean`).

Parser-parity check (requires the cbcl-rs test vectors; fetched on demand, not vendored):

```bash
make parser-check
# → GRAND TOTAL: total=156 pass=156 fail=0
```

End-to-end round trip (HTTP ingress → WS agent → receipt):

```bash
make demo
```

Deploy with `fly deploy`. See [docs/DEPLOY-FLY.md](docs/DEPLOY-FLY.md) for the full procedure and [docs/AGENT-AUTH.md](docs/AGENT-AUTH.md) for the agent enrolment walkthrough.

## Status

Working substrate. The router parses, dispatches, distributes dialects, and stays up under supervision; **205 tests pass** (parser oracle, crypto, auth shell, dispatcher, dialect distribution, end-to-end).

Implemented:

- [x] OTP supervision topology
- [x] HTTP ingress endpoint accepting CBCL bytes
- [x] WebSocket agent connection (hello, message routing, meta-frame forwarding)
- [x] Full CBCL grammar: Layer 1 (S-expr + CSEXP), Layer 2 (simple / meta / wrapped messages), Layer 3 (dialect definitions), canonical serialiser
- [x] Differential testing against the Lean-derived oracle from [cbcl-rs](https://codeberg.org/anuna/cbcl-rs) — **156/156** vectors green, plus `fuzz_against_lean.py` driving the live Lean binary (see [docs/PARSER-STATUS.md](docs/PARSER-STATUS.md))
- [x] R1–R4 safety-constraint verification: no-recursion, resource bounds, core preservation, Ed25519 signatures
- [x] ETS-backed receipt log with `(receipt_id, seq)` keys
- [x] Shared-secret auth stub (accepts `Bearer shr_<key>.<secret>`)
- [x] Dispatcher with dialect-keyed routing — least-loaded + thread-affinity selection (SPEC-001 REQ-008): a frame in dialect X goes to the agent advertising X with the lowest in-flight count; a follow-up carrying `:thread R` whose original handler still owns the work routes back there. Affinity is scoped to dialect — a thread can't smuggle dialect-Y work to an X-only agent.
- [x] Dialect distribution (SPEC-009) slices 1 + 2 + 3 — `(meta (teach …))` registration with content-addressed (SHA-256) digest, `(meta (query (speak? …)))` discovery, `(meta (query (list)))` enumeration, `(meta (subscribe …))` push fan-out to subscribed agents on new teach (exact / prefix / wildcard patterns), `(meta (unsubscribe))` explicit leave scoped to the current WebSocket pid

Stubbed or missing:

- [ ] R5 shape + causal verification
- [ ] Supervision policies (fail_stop, redispatch)
- [ ] RFC 9421 webhook signing
- [ ] JWT authenticator
- [ ] DID authenticator
- [ ] Argon2id for shared-secret verification (currently constant-time eq on plaintext)
- [ ] Firehose subscription endpoint
- [ ] Peer-to-peer `(meta (teach @<other-agent> …))` forwarding — SPEC-009 follow-up; the recipient resolves correctly but the proxy returns `agent-teach-proxy-not-implemented` until the WS push is wired
- [ ] Authority gating for SPEC-009 teaches (currently any authenticated principal; teaching principal is recorded for audit)
- [ ] Prometheus metrics
- [ ] Mnesia substrate — dialect store, subscription store, and receipt log are ETS-only; lost on restart

**Capacity (estimated, not benchmarked).** From code inspection on the current Fly target (shared-cpu-1x, 512 MB): every ingress message serialises through a single `cbcl-dispatcher` gen_server, and agent selection does an `ets:tab2list` scan of the registry — so throughput sits around **a few hundred to ~2k msg/sec sustained**, and **~5–10k concurrent agent WebSockets** before selection latency dominates. Cowboy `max_connections` and BEAM scheduler flags (`+K`, `+sbt`) are untuned and would need raising to push past that. No load harness has been run; these are architectural ceilings, not measurements.

## References

- [**cbcl-rs**](https://codeberg.org/anuna/cbcl-rs) — reference CBCL implementation (parser, canonicaliser, R1–R4 verifiers, Lean 4 proofs). This LFE port tracks cbcl-rs's canonical EBNF at `cbcl-rs/docs/cbcl-grammar.ebnf` and passes the JSON-oracle corpus derived from the Lean-verified `cbcl-parse` binary.
- O'Connor, *"CBCL: Safe Self-Extending Agent Communication"*, [arXiv:2604.14512](https://arxiv.org/abs/2604.14512), LangSec 2026. *"Formally bounding what agents can express to each other is a precondition for oversight."*
- [docs/PARSER-STATUS.md](docs/PARSER-STATUS.md) — parser-parity report and fuzz regime.
- [docs/cbcl-router-deck.md](docs/cbcl-router-deck.md) — technical presentation.
- [docs/cbcl-router-pitch-deck.md](docs/cbcl-router-pitch-deck.md) — pitch presentation.

## License

Apache-2.0. See [LICENSE](LICENSE).
