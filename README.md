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

### System view — what sits around the router

```
 PRODUCERS (anywhere)                                        CONSUMERS (anywhere)
 ─────────────────────                                       ─────────────────────
                                                                                 
 Slack slash / DM ─────┐                                                         
                       │                                                         
 elf-slack-bridge ─────┤                                                         
 (see ../elf-slack-    │                                                         
  bridge)              │                                                         
                       │    HTTPS                                 WSS            
 CLI agent ────────────┤   POST /ingress/v1/messages    /agent/v1                
 (claude code, etc.)   │   Authorization: Bearer shr_*                           
                       │                                                         
 webhooks / cron ──────┤   ┌───────────────────────┐                             
                       │   │                       │                             
 other bridges ────────┼──▶│  cbcl-lfe-router      │◀──────── hello-elf agent    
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

The router is the **security + routing boundary**: producers authenticate once
over HTTPS, consumers register a capability over WSS, the router fans the
messages between them and persists receipts. Add/remove agents without touching
producers; add/remove producers without touching agents.

### CBCL as a security boundary between systems

CBCL is more than a wire format — paired with the router it acts as a DMZ
between untrusted systems (Slack, webhooks, CLI tools, third-party integrations)
and trusted internal agents (calendar, tickets, HR, whatever).

The strength of that boundary rests on a deliberate choice of language-theoretic
complexity class. Per the LangSec tradition, the *computational complexity class
of an input language* determines the *category of bugs* its parsers can exhibit.
KQML and FIPA-ACL (CFG) admit stack-based weird machines. MCP and unstructured
LLM-agent tool-calls (Turing-complete inputs) make validity undecidable. CBCL
is pinned to **DCFL** — the minimal class that supports nested structure while
guaranteeing every conformant parser produces the *same* parse tree for every
input. Parser differential attacks are ruled out by construction, and
self-extension via dialects stays inside DCFL because dialect definitions are
themselves valid CBCL messages.

Three safety invariants are machine-checked in Lean 4 and enforced in the Rust
reference (`../cbcl-rs`), also surfaced here in the LFE port:

- **R1 (No Recursion)** — dialect templates are purely declarative.
  No cycles, iteration, or reflection.
- **R2 (Resource Bounds)** — every dialect declares static depth,
  expansion-size, and verification-time caps, enforced at definition *and*
  runtime.
- **R3 (Core Preservation)** — the eight core performatives (`tell`, `ask`,
  `reply`, `hello`, `bye`, `ok`, `error`, `cancel`) cannot be redefined.

Published as O'Connor, "CBCL: Safe Self-Extending Agent Communication"
([arXiv:2604.14512](https://arxiv.org/abs/2604.14512)) for the 2026
LangSec workshop. The paper's closing line frames the stakes: *"formally
bounding what agents can express to each other is a precondition for
oversight."*

Every message crossing the boundary is:

- **Authenticated** — bearer tokens at `/ingress/v1/messages` and `/agent/v1`.
  No anonymous traffic reaches agents.
- **Canonicalised** — the parser rejects malformed CBCL and rewrites every
  accepted message into a canonical byte form. No "smuggle an interpretation
  difference past the parser" attacks.
- **Capability-scoped** — producers submit asks to a `<dialect>:<verb>`
  capability; the router routes to whichever agent claimed that capability.
  Producers can't address a specific agent by name, and agents only see
  messages for capabilities they explicitly registered. Adding a new producer
  doesn't grant new agent access; adding a new agent doesn't widen the
  producer's reach.
- **Audited** — every ask and reply is appended to a per-receipt log
  (`GET /receipts/:id`). Attribution (who submitted, which agent replied,
  when) is built in.
- **Resource-bounded** — R1–R3 invariants (depth, expansion size,
  verification time) cap how much work any single message can force from
  an agent's process. Currently stubbed in the LFE skeleton; enforced in
  the Rust reference.
- **Shape-validated** — R5 (planned) checks that messages conform to their
  declared dialect before dispatch, rejecting schema mismatches at the
  boundary rather than inside agent code.

Practical consequence: a Slack bridge can accept arbitrary user input
without granting Slack users the ability to inject arbitrary operations
into your internal systems. The bridge builds a CBCL ask; the router
authenticates it; the agent decides whether to act on it. Same model for
any other external ingress: webhooks, chat, email, CLI agents.

### Internal OTP supervision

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

Every agent connection is one BEAM process (~4 KB). A WebSocket disconnect
kills that process; the dispatcher learns via registry monitor. No hand-rolled
"supervisor" module — OTP does this natively.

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

The `/ingress/v1/messages` POST returns **immediately** after dispatch — the
agent's reply is asynchronous, retrieved via `GET /receipts/:id`. For slow
producers like Slack slash commands, the bridge polls the receipt endpoint
inside its reply window.

### Deployment (today)

```
Fly.io, region: sin (Singapore)

  ┌─────────────────────────────┐      ┌─────────────────────────────┐
  │   cbcl-lfe-router (this)    │◀────▶│   cbcl-slack-bridge         │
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
Scale:   1 machine per app (HA pair needs SPEC-003 clustering)
```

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
