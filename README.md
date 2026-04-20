# cbcl-lfe-router

**Skeleton port of [cbcl-router](../cbcl-router) to Lisp Flavoured Erlang (LFE) on the BEAM.**

This is a weekend evaluation — a minimum viable skeleton to answer the question
*"does OTP fit this problem?"* in practice rather than in theory. It is **not**
feature-complete; see [Status](#status).

## Why this port exists

`cbcl-router` in Rust re-implements OTP primitives by hand: supervision trees,
per-connection processes, heartbeats, visibility deadlines, distribution for
SPEC-003. The architecture is OTP-shaped; OTP is the native implementation
language for that shape. The CBCL wire format is an S-expression grammar that
maps directly onto BEAM terms, eliminating the parse-into-struct marshalling
layer.

This skeleton exists to verify those claims hold in code before committing to a
full port.

See `../cbcl-router/docs/` (comparison tables, rationale).

## Architecture

```
  ┌──────────────────────────────────────────────────────────┐
  │  cbcl-router-app  (OTP application)                      │
  │                                                          │
  │  ┌────────────────────────────────────────────────────┐  │
  │  │  cbcl-router-sup  (one_for_one supervisor)         │  │
  │  │                                                    │  │
  │  │   ├── cbcl-agent-registry  (gen_server + ETS)      │  │
  │  │   ├── cbcl-dispatcher      (gen_server per cap)    │  │
  │  │   ├── cbcl-storage         (ETS for now; mnesia)   │  │
  │  │   └── cbcl-http-listener   (cowboy supervisor)     │  │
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

Every agent connection is one BEAM process (~4 KB). A WebSocket disconnect kills
that process; the supervisor handles the dispatcher's awareness via ETS
registry. No hand-rolled "supervisor" module — OTP does this natively.

## Layout

```
cbcl-lfe-router/
├── rebar.config                          Project + dependency manifest
├── apps/cbcl_router/
│   ├── src/
│   │   ├── cbcl_router.app.src           OTP application manifest
│   │   ├── cbcl-router-app.lfe           application behaviour
│   │   ├── cbcl-router-sup.lfe           top-level supervisor
│   │   ├── cbcl-parser.lfe               CBCL parser (minimal skeleton)
│   │   ├── cbcl-ingress-handler.lfe      HTTP POST /ingress/v1/messages
│   │   ├── cbcl-agent-ws.lfe             WebSocket /agent/v1
│   │   ├── cbcl-dispatcher.lfe           capability → agent routing
│   │   ├── cbcl-agent-registry.lfe       connected-agent tracking
│   │   ├── cbcl-storage.lfe              receipt log (ETS for now)
│   │   ├── cbcl-auth.lfe                 shared-secret auth stub
│   │   └── cbcl-health-handler.lfe       /healthz + /readyz
│   └── test/
│       └── cbcl-parser-tests.lfe         parser differential tests
├── config/
│   └── sys.config                        runtime config
└── scripts/
    └── keygen.sh                         shared-secret generator (stub)
```

## Building

Requires Erlang/OTP 26+, rebar3, and rebar3_lfe plugin.

```bash
rebar3 compile                    # compile LFE + Erlang
rebar3 shell                      # interactive development
rebar3 eunit                      # run unit tests
rebar3 as prod release            # production release
```

## Status

This is a **skeleton**. What works:

- [x] OTP supervision topology
- [x] HTTP ingress endpoint accepting CBCL bytes
- [x] WebSocket agent connection (hello + basic message routing)
- [x] Minimum CBCL parser (hand-written, recursive descent; covers
      `(lang dialect (performative @recipient content :kw val ...))`)
- [x] ETS-backed receipt log with `(receipt_id, seq)` keys
- [x] Shared-secret auth stub (accepts `Bearer shr_<key>.<secret>`)
- [x] Dispatcher with capability-keyed in-memory queue

What's stubbed or missing:

- [ ] Full CBCL grammar coverage (currently handles Layer 1 + basic Layer 2)
- [ ] Differential testing harness against `cbcl-rs` Lean reference
- [ ] R1–R3 formal resource bounds enforcement
- [ ] R5 shape + causal verification (SPEC-002)
- [ ] Supervision policies (fail_stop, redispatch) per SPEC-001 REQ-011
- [ ] RFC 9421 webhook signing
- [ ] JWT authenticator (SPEC-004 REQ-402)
- [ ] DID authenticator (SPEC-004 REQ-403)
- [ ] Argon2id for shared-secret verification (currently constant-time eq on plaintext)
- [ ] Firehose subscription endpoint
- [ ] Dialect gossip
- [ ] Prometheus metrics
- [ ] Mnesia substrate (currently ETS; lost on restart)

## Evaluation checklist

After the skeleton compiles and the `rebar3 shell` demo runs, judge on:

1. **Does the parser feel right?** Pattern matching on S-expressions as BEAM
   terms versus struct field access in Rust.
2. **Does supervision feel right?** A `supervisor` child spec versus ~500
   LOC of custom supervision logic.
3. **Does the per-connection-process model feel right?** Each WebSocket is its
   own gen_server; crashes isolated; scaling is process count.
4. **Does the language-for-the-problem match feel right?** LFE for lisp wire
   format, OTP for supervised long-lived connection management.

If yes on all four: commit to the full port. If no on any: document what felt
wrong and decide.

## License

Apache-2.0.
