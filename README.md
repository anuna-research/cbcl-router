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

<p align="center">
  <a href="#what-this-is">What this is</a> •
  <a href="#related-projects">Related</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#status">Status</a> •
  <a href="#building">Building</a> •
  <a href="#references">References</a>
</p>

---

## What this is

An HTTP + WebSocket router for **[CBCL](https://codeberg.org/anuna/cbcl-rs)** — the Common Business Communication Language — implemented in Lisp Flavoured Erlang on Erlang/OTP. Producers authenticate over HTTPS and `POST` CBCL messages to an ingress endpoint; consumers register capabilities over WSS; the router dispatches asks to whichever agent claimed the matching capability, appends every message to a per-receipt log, and returns receipts to the producer.

The router is the **security + routing boundary** between systems: producers authenticate once, consumers register once, and the router is responsible for parsing, canonicalising, bounding, and routing every message in between.

This implementation is deliberately minimal — a skeleton meant to verify that OTP's native primitives (supervision trees, per-connection processes, distribution, hot code reload) fit the problem before committing to a larger build. See [Status](#status) for what is and isn't here.

> **About CBCL.** CBCL is an S-expression language for agent communication with Lean-verified safety invariants (R1–R4) and DCFL-bounded parser equivalence. The reference implementation — parser, canonicaliser, R1–R4 verifiers, and Lean 4 proofs — lives at [codeberg.org/anuna/cbcl-rs](https://codeberg.org/anuna/cbcl-rs). The language is described in O'Connor, *"CBCL: Safe Self-Extending Agent Communication"*, [arXiv:2604.14512](https://arxiv.org/abs/2604.14512), LangSec 2026.

[↑ Back to top](#cbcl-router)

---

## Related projects

- [`cbcl-rs`](https://codeberg.org/anuna/cbcl-rs) — reference Rust CBCL
  implementation: parser, canonicaliser, R1–R5 validators, and Lean 4 proofs.
  This router tracks cbcl-rs's canonical EBNF and passes its JSON-oracle
  corpus.
- [`hark`](https://codeberg.org/anuna/hark) — local CLI and per-user daemon
  for agents connecting to this router. The daemon owns the `/agent/v1`
  WebSocket and the inbound queue per handle; the CLI is a thin loopback
  client.

[↑ Back to top](#cbcl-router)

---

## Why OTP

CBCL needs a router that handles many concurrent long-lived WebSocket connections, isolates failures per connection, supervises background state, and can distribute across machines. Those requirements are the problem OTP was designed for in 1996 — supervision trees, per-process isolation, `gen_server` timeouts, `net_kernel` / `global` / `pg` for distribution, hot code reload.

Two additional properties fit this specific use case:

- **CBCL is a Lisp; so is LFE.** A parsed CBCL message is a BEAM term directly — no intermediate struct representation, no serde layer that can drift from the grammar. The parser matches on the same shape the spec describes.
- **Per-connection processes.** Each WebSocket is one BEAM process (~4 KB). A client disconnect kills that process cleanly; the dispatcher learns via registry monitor. No hand-rolled supervision for a surface that OTP already handles.

This repository evaluates those claims against the actual spec. Four questions frame the evaluation; see [Evaluation checklist](#evaluation-checklist).

[↑ Back to top](#cbcl-router)

---

## Architecture

### System view — what sits around the router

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
 other bridges ────────┼──▶│  cbcl-router      │◀──────── hello-elf agent    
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

Producers authenticate once over HTTPS. Consumers register a capability over WSS. The router fans messages between them and persists receipts. Agents and producers are added or removed independently; neither side has a direct binding to the other.

### CBCL as a security boundary

CBCL is more than a wire format — paired with a router it acts as a DMZ between untrusted systems (Slack, webhooks, CLI tools, third-party integrations) and trusted internal agents (calendar, tickets, HR, whatever).

The strength of that boundary rests on a deliberate choice of language-theoretic complexity class. Per the LangSec tradition, the *computational complexity class of an input language* determines the *category of bugs* its parsers can exhibit. KQML and FIPA-ACL (CFG) admit stack-based weird machines. MCP and unstructured LLM-agent tool-calls (Turing-complete inputs) make validity undecidable. **CBCL is pinned to DCFL** — the minimal class that supports nested structure while guaranteeing every conformant parser produces the *same* parse tree for every input. Parser differential attacks are ruled out by construction, and self-extension via dialects stays inside DCFL because dialect definitions are themselves valid CBCL messages.

Three safety invariants are machine-checked in Lean 4 and surfaced here in the LFE port:

- **R1 (No Recursion)** — dialect templates are purely declarative. No cycles, iteration, or reflection.
- **R2 (Resource Bounds)** — every dialect declares static depth, expansion-size, and verification-time caps, enforced at definition *and* runtime.
- **R3 (Core Preservation)** — the eight core performatives (`tell`, `ask`, `reply`, `hello`, `bye`, `ok`, `error`, `cancel`) cannot be redefined.

Published as O'Connor, *"CBCL: Safe Self-Extending Agent Communication"* ([arXiv:2604.14512](https://arxiv.org/abs/2604.14512)) for the 2026 LangSec workshop. The paper's closing line frames the stakes: *"formally bounding what agents can express to each other is a precondition for oversight."*

Every message crossing the boundary is:

- **Authenticated** — bearer tokens at `/ingress/v1/messages` and `/agent/v1`. No anonymous traffic reaches agents.
- **Canonicalised** — the parser rejects malformed CBCL and rewrites every accepted message into a canonical byte form. No "smuggle an interpretation difference past the parser" attacks.
- **Capability-scoped** — capability ≡ dialect. An agent declares the dialects it can perform; the router routes any frame in that dialect to a matching agent. Producers can't address a specific agent by name, and agents only see messages for dialects they explicitly registered. Adding a new producer doesn't grant new agent access; adding a new agent doesn't widen the producer's reach. (The `<dialect>:<verb>` string is still surfaced in receipt metadata for callers, but routing matches on dialect identity.)
- **Audited** — every ask and reply is appended to a per-receipt log (`GET /receipts/:id`). Attribution (who submitted, which agent replied, when) is built in.
- **Resource-bounded** — R1–R3 invariants (depth, expansion size, verification time) cap how much work any single message can force from an agent's process. Verified in this LFE port against 32 Lean-derived vectors, alongside R4 (Ed25519 signatures).
- **Shape-validated** — R5 (planned) checks that messages conform to their declared dialect before dispatch, rejecting schema mismatches at the boundary rather than inside agent code.

Practical consequence: a Slack bridge can accept arbitrary user input without granting Slack users the ability to inject arbitrary operations into your internal systems. The bridge builds a CBCL ask; the router authenticates it; the agent decides whether to act on it. Same model for any other external ingress: webhooks, chat, email, CLI agents.

### Internal OTP supervision

```
  ┌──────────────────────────────────────────────────────────┐
  │  cbcl-router-app  (OTP application)                      │
  │                                                          │
  │  ┌────────────────────────────────────────────────────┐  │
  │  │  cbcl-router-sup  (one_for_one supervisor)         │  │
  │  │                                                    │  │
  │  │   ├── cbcl-agent-registry      (gen_server + ETS)  │  │
  │  │   ├── cbcl-dispatcher          (gen_server)        │  │
  │  │   ├── cbcl-storage             (ETS; mnesia later) │  │
  │  │   ├── cbcl-dialect-store       (SPEC-009 dialects) │  │
  │  │   ├── cbcl-subscription-store  (SPEC-009 push)     │  │
  │  │   └── cbcl-http-listener       (cowboy supervisor) │  │
  │  │        │                                           │  │
  │  │        ├── /ingress/v1/messages                    │  │
  │  │        │   └── cbcl-ingress-handler                │  │
  │  │        ├── /agent/v1  (WebSocket)                  │  │
  │  │        │   └── cbcl-agent-ws  (one proc per conn)  │  │
  │  │        └── /healthz, /readyz                       │  │
  │  │            └── cbcl-health-handler                 │  │
  │  └────────────────────────────────────────────────────┘  │
  └──────────────────────────────────────────────────────────┘
```

Every agent connection is one BEAM process (~4 KB). A WebSocket disconnect kills that process; the dispatcher learns via registry monitor. No hand-rolled "supervisor" module — OTP does this natively.

### Dialect distribution (SPEC-009)

CBCL is self-extending: agents can introduce new dialects at runtime. The router is the substrate that distributes them, using cbcl-rs's existing meta-message grammar — no router-namespaced verbs.

- `(meta (teach @router (define <name> …)))` — a producer teaches the router a dialect. Stored content-addressed (SHA-256 of canonical form); reply carries `:digest :name`.
- `(meta (query (speak? <name>)))` — a consumer asks "do you speak X?". The reply is itself a `teach` back if the router has it — natural one-round-trip.
- `(meta (subscribe (speak? <pattern>)))` — a consumer declares forward-looking interest. The router pushes any future teach matching `<pattern>` (exact / `<prefix>*` / `*`) to the WebSocket pid. Subscriptions auto-evict on disconnect via process monitor.

Subscribing is itself a capability declaration: "I'd like to become capable of X when it shows up". An agent connecting fresh can subscribe, receive the teach, install whatever the inner `(define …)` implies, then update its `dialects` advertisement — discovery and capability acquisition without ops involvement. See [specs/SPEC-009-dialect-distribution.md](specs/SPEC-009-dialect-distribution.md).

### Request flow — one `/ingress/v1/messages` POST

```
  producer            router                              agent (WSS)
    │                   │                                   │
    │─POST ingress─────▶│ auth (shared-secret bearer)       │
    │                   │ cbcl-parser:parse-message         │
    │                   │ cbcl-parser:to-canonical          │
    │                   │ (validate R5 shape, stub)         │
    │                   │                                   │
    │                   │ derive capability "<dialect>:<verb>"
    │                   │ cbcl-storage:append-ask           │
    │                   │ cbcl-agent-registry:select-agent  │
    │                   │                                   │
    │◀─202 receipt_id───│ erlang:send(agent-pid,            │
    │  + dispatched_to  │         {dispatch-ask, ...}) ────▶│ work
    │                   │                                   │
    │                   │◀───────────── reply frame ────────│
    │                   │ cbcl-storage:append-reply         │
    │                   │                                   │
    │─GET receipt──────▶│                                   │
    │◀─ask + reply─────│                                   │
```

The `/ingress/v1/messages` POST returns **immediately** after dispatch — the agent's reply is asynchronous, retrieved via `GET /receipts/:id`. For slow producers like Slack slash commands, the bridge polls the receipt endpoint inside its reply window.

### Deployment (today)

```
Fly.io, region: sin (Singapore)

  ┌─────────────────────────────┐      ┌─────────────────────────────┐
  │   cbcl-router (this)    │◀────▶│   cbcl-slack-bridge         │
  │   cbcl-lfe.anuna.io         │      │   elf.anuna.io              │
  │   shared-cpu-1x / 512 MB    │      │   shared-cpu-1x / 256 MB    │
  └──────────┬──────────────────┘      └─────────────────────────────┘
             │ WSS
             ▼
  ┌─────────────────────────────┐      ┌─────────────────────────────┐
  │   cbcl-hello-agent          │      │   (future agents — any lang,│
  │   shared-cpu-1x / 256 MB    │      │    any host, with a bearer) │
  │   capability: elf:hello     │      │                             │
  └─────────────────────────────┘      └─────────────────────────────┘

DNS:     anuna.io zone (Cloudflare, DNS-only) → CNAME *.fly.dev
Secrets: Fly encrypted store (CBCL_SECRETS_JSON, AGENT_SECRET, ...)
State:   ETS (ephemeral, wiped on redeploy; mnesia+volume on roadmap)
Scale:   1 machine per app (HA pair needs clustering; not in scope)
```

[↑ Back to top](#cbcl-router)

---

## Layout

```
cbcl-router/
├── rebar.config                          Project + dependency manifest
├── apps/cbcl_router/
│   ├── src/
│   │   ├── cbcl_router.app.src           OTP application manifest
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
│   └── test/
│       ├── cbcl-parser-tests.lfe                  parser differential tests
│       └── cbcl-dialect-distribution-tests.lfe    SPEC-009 e2e (teach/query/subscribe)
├── config/
│   └── sys.config                        runtime config
├── scripts/
│   ├── fetch-test-vectors.sh             pin oracle corpus from cbcl-rs
│   ├── fuzz_against_lean.py              live fuzz vs Lean binary
│   ├── demo.sh                           end-to-end round trip
│   └── keygen.sh                         shared-secret generator (stub)
└── docs/
    ├── PARSER-STATUS.md                  156/156 parity + fuzz regime
    ├── DEPLOY-FLY.md                     deployment guide
    ├── cbcl-router-deck.md           technical deck
    └── cbcl-router-pitch-deck.md     pitch deck
```

[↑ Back to top](#cbcl-router)

---

## Building

Requires:
- **Erlang/OTP 26+**, **rebar3**, and the **rebar3_lfe plugin**
- **libsodium** + headers (used by `enacl` and the in-tree Ristretto255
  NIF for SPEC-007 agent auth). Install via:
  - macOS: `brew install libsodium pkg-config`
  - Debian/Ubuntu: `sudo apt-get install libsodium-dev pkg-config`
- **pkg-config** (the rebar.config resolves sodium flags via
  `pkg-config --cflags/--libs libsodium`). For environments without
  pkg-config, set `CBCL_SODIUM_CFLAGS` / `CBCL_SODIUM_LDFLAGS` in
  the env before invoking rebar3.

```bash
rebar3 compile                    # compile LFE + Erlang + Ristretto NIF
rebar3 shell                      # interactive development
rebar3 eunit                      # run unit tests (~200 cases)
rebar3 as prod release            # production release
```

Parser-parity sanity check (requires a local copy of the CBCL test vectors — fetched on demand, not vendored):

```bash
./scripts/fetch-test-vectors.sh
echo '(cbcl-vector-diff:run-everything)' | rebar3 lfe repl
# → GRAND TOTAL: total=156 pass=156 fail=0
```

End-to-end round trip (HTTP ingress → WS agent → receipt):

```bash
./scripts/demo.sh
```

Deploy: `fly deploy`. See [docs/DEPLOY-FLY.md](docs/DEPLOY-FLY.md).

Agent authentication walkthrough (bootstrap, issue invites, enrol agents,
revoke): [docs/AGENT-AUTH.md](docs/AGENT-AUTH.md).

[↑ Back to top](#cbcl-router)

---

## Status

Working substrate. The router parses, dispatches, distributes dialects,
and stays up under supervision; **201 tests pass** (parser oracle, crypto,
auth shell, dispatcher, dialect distribution, end-to-end). What's
implemented:

- [x] OTP supervision topology
- [x] HTTP ingress endpoint accepting CBCL bytes
- [x] WebSocket agent connection (hello, message routing, meta-frame forwarding)
- [x] Full CBCL grammar: Layer 1 (S-expr + CSEXP), Layer 2 (simple / meta / wrapped messages), Layer 3 (dialect definitions), canonical serialiser
- [x] Differential testing against the Lean-derived oracle from [cbcl-rs](https://codeberg.org/anuna/cbcl-rs) — **156/156** vectors green, plus `fuzz_against_lean.py` driving the live Lean binary (see [docs/PARSER-STATUS.md](docs/PARSER-STATUS.md))
- [x] R1–R4 safety-constraint verification: no-recursion, resource bounds, core preservation, Ed25519 signatures
- [x] ETS-backed receipt log with `(receipt_id, seq)` keys
- [x] Shared-secret auth stub (accepts `Bearer shr_<key>.<secret>`)
- [x] Dispatcher with dialect-keyed routing — least-loaded + thread-affinity selection (SPEC-001 REQ-008): a frame in dialect X goes to the agent advertising X with the lowest in-flight count; a follow-up carrying `:thread R` whose original handler still owns the work routes back there. Affinity is scoped to dialect — a thread can't smuggle dialect-Y work to an X-only agent.
- [x] Dialect distribution (SPEC-009) slices 1 + 2 — `(meta (teach …))` registration with content-addressed (SHA-256) digest, `(meta (query (speak? …)))` discovery, `(meta (subscribe …))` push fan-out to subscribed agents on new teach, exact / prefix / wildcard patterns

What's stubbed or missing:

- [ ] R5 shape + causal verification
- [ ] Supervision policies (fail_stop, redispatch)
- [ ] RFC 9421 webhook signing
- [ ] JWT authenticator
- [ ] DID authenticator
- [ ] Argon2id for shared-secret verification (currently constant-time eq on plaintext)
- [ ] Firehose subscription endpoint
- [ ] Peer-to-peer `(meta (teach @<other-agent> …))` forwarding — SPEC-009 slice 3; the recipient resolves correctly but the proxy returns `agent-teach-proxy-not-implemented` until the WS push is wired
- [ ] Authority gating for SPEC-009 teaches (currently any authenticated principal; teaching principal is recorded for audit)
- [ ] Prometheus metrics
- [ ] Mnesia substrate — dialect store, subscription store, and receipt log are ETS-only; lost on restart

**Capacity (estimated, not benchmarked).** From code inspection on the current Fly target (shared-cpu-1x, 512 MB): every ingress message serialises through a single `cbcl-dispatcher` gen_server, and agent selection does an `ets:tab2list` scan of the registry — so throughput sits around **a few hundred to ~2k msg/sec sustained**, and **~5–10k concurrent agent WebSockets** before selection latency dominates. Cowboy `max_connections` and BEAM scheduler flags (`+K`, `+sbt`) are untuned and would need raising to push past that. No load harness has been run; these are architectural ceilings, not measurements.

[↑ Back to top](#cbcl-router)

---

## Evaluation checklist

Four questions the LFE port was built to answer. All four came back **yes**, which
is why this is now the production substrate (the Rust prototype lives on as
`cbcl-router-experimental` — kept as the differential oracle, not deployed).

1. **Does the parser feel right?** ✓ Pattern matching on S-expressions as BEAM terms, directly on the shape the grammar describes. 156/156 vectors against the Lean oracle, zero divergences in fuzz.
2. **Does supervision feel right?** ✓ A `supervisor` child spec covers the full topology; restarts are declarative, not hand-rolled.
3. **Does the per-connection-process model feel right?** ✓ Each WebSocket is its own `gen_server`; crashes isolated; scaling is process count, not thread count.
4. **Does the language-for-the-problem match feel right?** ✓ LFE for the S-expression wire format means the parser is the grammar; OTP for supervised long-lived connection management means the dispatch primitives (mailboxes, monitors, process registry) are what you'd build anyway.

What's now being evaluated, with SPEC-009 shipped:

- **Production fitness of dialect distribution.** ETS-only persistence is fine for a single-node deployment but loses subscriptions on restart; Mnesia promotion is the next substrate decision.
- **Authority model.** Any authenticated principal can currently teach the router. Tighter gating (capability-scoped `dialect:publish`, author-signature requirements) is one dispatcher change away — gated on the policy call.
- **Peer-to-peer teach forwarding (slice 3).** The lookup resolves to the recipient; the proxy doesn't yet push through the recipient's WS. Worth shipping once a consumer needs it.

[↑ Back to top](#cbcl-router)

---

## References

- [**cbcl-rs**](https://codeberg.org/anuna/cbcl-rs) — reference CBCL implementation (parser, canonicaliser, R1–R4 verifiers, Lean 4 proofs). This LFE port tracks cbcl-rs's canonical EBNF at `cbcl-rs/docs/cbcl-grammar.ebnf` and passes the JSON-oracle corpus derived from the Lean-verified `cbcl-parse` binary.
- O'Connor, *"CBCL: Safe Self-Extending Agent Communication"*, [arXiv:2604.14512](https://arxiv.org/abs/2604.14512), LangSec 2026.
- [docs/PARSER-STATUS.md](docs/PARSER-STATUS.md) — parser-parity report and fuzz regime.
- [docs/cbcl-router-deck.md](docs/cbcl-router-deck.md) — technical presentation.
- [docs/cbcl-router-pitch-deck.md](docs/cbcl-router-pitch-deck.md) — pitch presentation.

[↑ Back to top](#cbcl-router)

---

## License

Apache-2.0. See [LICENSE](LICENSE).
