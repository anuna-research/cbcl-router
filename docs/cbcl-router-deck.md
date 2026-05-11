---
marp: true
theme: default
paginate: true
header: 'cbcl-router'
style: |
  section { font-size: 26px; }
  h1 { color: #1a5490; }
  h2 { color: #1a5490; border-bottom: 2px solid #1a5490; padding-bottom: 6px; }
  code { background: #f4f4f4; padding: 2px 6px; border-radius: 3px; }
  pre { font-size: 16px; line-height: 1.25; }
  pre code { background: transparent; padding: 0; }
  table { font-size: 22px; }
  blockquote { border-left: 4px solid #1a5490; padding-left: 16px; color: #444; font-style: italic; }
  .lead { font-size: 44px; font-weight: 600; line-height: 1.25; }
  .sub  { font-size: 28px; color: #555; }
  .claim { font-size: 28px; font-weight: 600; color: #1a5490; margin-top: 0.3em; }
---

<!-- _class: lead -->
<!-- _paginate: false -->

# cbcl-router

<div class="lead">Does OTP fit the problem?</div>

<br/>

<div class="sub">A weekend skeleton port of cbcl-router to LFE on the BEAM.<br/>Full parser parity · R1–R4 verified · still asking questions.</div>

<br/>

Apache-2.0 · codeberg.org/anuna/cbcl-router

---

## The question

`cbcl-router` in Rust re-implements OTP primitives by hand:

- supervision trees
- per-connection processes
- heartbeats + visibility deadlines
- distribution (SPEC-003)

The architecture is OTP-shaped. **OTP is the native implementation language for that shape.**

CBCL is an S-expression grammar that maps directly onto BEAM terms — no parse-into-struct marshalling layer.

This skeleton exists to verify those claims hold in code, before committing to a full port.

---

## What OTP gives for free

| | **Rust reference** | **LFE / OTP** |
|---|---|---|
| Supervision | ~500 LOC custom | `supervisor` child spec |
| Process-per-connection | async task + manual cleanup | 4 KB `gen_server`; OS-level isolation |
| Heartbeats + timeouts | hand-rolled | `erlang:monitor`, `gen_server:call` timeouts |
| Distribution | planned (SPEC-003) | `net_kernel`, `global`, `pg` — shipped 1996 |
| Hot code reload | not attempted | routine |
| Wire format | serde → struct → serde → wire | parse → BEAM term (identical) |

OTP ships these; we don't write them. **The experiment is whether "don't write them" survives contact with the full spec.**

---

## Built on [cbcl-rs](https://codeberg.org/anuna/cbcl-rs)

CBCL — Common Business Communication Language — occupies the **Goldilocks zone** for agent message formats:

| Protocol | Complexity | Extensible? | Verifiable? | Weird machines? |
|---|---|---|---|---|
| KQML / FIPA-ACL | CFG | ✗ | partial | stack-based |
| MCP / raw JSON | unrestricted | ✓ | ✗ | Turing-complete |
| LLM natural language | unrestricted | ✓ | ✗ | Turing-complete |
| **CBCL** | **DCFL** | **✓** | **✓** | **none (by construction)** |

Deterministic context-free. Parser equivalence. R1–R3 formally verified in **Lean 4**. Homoiconic self-extension via content-hashed dialects.

Published: O'Connor, *"CBCL: Safe Self-Extending Agent Communication"* ([arXiv:2604.14512](https://arxiv.org/abs/2604.14512), LangSec 2026).

---

<!-- _class: lead -->
<!-- _paginate: false -->

# Where the boundary can sit

---

## Not a stronger boundary — a relocatable one

Today "expose an agent API" is reckless:

- prompt injection on the LLM → RCE-equivalent
- MCP / free-form tool-calls: validity undecidable
- the parser *is* the attack surface

CBCL collapses this:

- verified **DCFL** parser + **R1–R3** bounds
- every accepted message: canonical bytes, bounded expansion, no recursion, core semantics preserved, optionally Ed25519-signed

<div class="claim">The attack surface moves past the parser — exactly where you want it.</div>

---

## Placements that weren't previously defensible

| Before | Now |
|---|---|
| Boundary after human review | Boundary at the parser — LLM tool-calls become CBCL asks |
| Transport auth + trust the peer | Cross-org federation with R1–R3 ceilings |
| Per-tenant review / sandbox | Shared router; bounds declared per-dialect |
| Manual approval on low-trust ingress | Direct route: Slack / webhooks / email → internal agents |

**Capability-based computing, at the wire.** What E, KeyKOS, Pony, Cap'n'Proto gave you *inside a runtime*, CBCL gives you *across the network* — with a machine-checked spec.

---

## Honest scope

CBCL proves: **well-formed, cost-bounded, non-core-redefining, optionally signed.**

It does **not** prove:

- **Transport-level DoS** — rate limits still live at the listener.
- **Authorization** — should you *act* on this? Still up to the agent (bearer / JWT / DID).
- **Agent soundness** — your handler still has to correctly process bounded-but-adversarial content.

<div class="claim">"Here's my CPU — open a port for CBCL messages" is defensible. "Here's my CPU — no auth needed" is not.</div>

---

<!-- _class: lead -->
<!-- _paginate: false -->

# Parser parity

---

## 156/156 against the Lean reference

Every vector is a JSON oracle derived from the Lean-verified `cbcl-parse` binary.

```
messages/    48/48   simple · meta · wrapped · canonical · strict rejection
sexpr/       31/31   RFC 9804 CSEXP: parse · serialize · round-trip · errors
dialects/    20/20   Layer 3 dialect-definition grammar + verification
r1-r4/       32/32   no-recursion · resource bounds · core preservation · Ed25519
pipeline/    25/25   template expansion + pattern matching
─────────
EVERYTHING  156/156 = 100%
```

One parser, one canonical serialiser, one CSEXP module. Full dispatch through a differential harness that diffs each vector shape against the oracle.

---

## Fuzz against the live Lean binary

`scripts/fuzz_against_lean.py` — three modes running LFE parser + Lean binary in lockstep, diffing structurally:

```
grammar   count=200  seed=1    ACCEPT=200   divergences=0  ★
random    count=50   seed=42   REJECT=50    divergences=0  ★
mutate    count=200  seed=1    divergences=25 (documented drift)
```

Every grammar change runs through it. Any new divergence is either a bug to fix or a deliberate spec difference to document. Reproducible per seed; seeds are the bug report.

See `docs/PARSER-STATUS.md` for the `@-prefix recipient` oracle-vs-binary drift currently under triage.

---

## OTP supervision topology

```
cbcl-router-app  (OTP application)
  └─ cbcl-router-sup  (one_for_one)
       ├── cbcl-agent-registry   (gen_server + ETS)
       ├── cbcl-dispatcher       (gen_server per capability)
       ├── cbcl-storage          (ETS — mnesia on roadmap)
       └── cbcl-http-listener    (Cowboy supervisor)
            ├── /ingress/v1/messages     → cbcl-ingress-handler
            ├── /agent/v1  (WebSocket)   → cbcl-agent-ws  (one proc per conn)
            └── /healthz  /readyz        → cbcl-health-handler
```

Every agent connection is one BEAM process (~4 KB). A WebSocket disconnect kills that process; the dispatcher learns via registry `monitor`. **No hand-rolled supervision code.**

---

## Request flow — one ingress POST

```
 producer           router                            agent (WSS)
    │                  │                                 │
    │─POST ingress────▶│ auth (shared-secret bearer)     │
    │                  │ cbcl-parser:parse-message       │
    │                  │ cbcl-parser:to-canonical        │
    │                  │ derive  <dialect>:<verb>        │
    │                  │ cbcl-storage:append-ask         │
    │                  │ cbcl-agent-registry:select      │
    │◀─202 receipt_id──│ send {dispatch-ask, ...} ──────▶│ work
    │                  │◀──────── reply frame ───────────│
    │                  │ cbcl-storage:append-reply       │
    │─GET receipt─────▶│                                 │
    │◀─ask + reply────│                                 │
```

POST returns **immediately** after dispatch. Reply is asynchronous, retrieved via `GET /receipts/:id`.

---

## What works today

- [x] OTP supervision topology — native
- [x] HTTP ingress + WebSocket agent connection
- [x] **Full CBCL grammar** — Layer 1 (S-expr + CSEXP), Layer 2, Layer 3, canonical serialiser
- [x] **156/156 against the Lean reference** + fuzz harness against the live binary
- [x] **R1–R4 safety-constraint verification** — no-recursion, resource bounds, core preservation, Ed25519 signatures
- [x] ETS-backed receipt log, shared-secret auth, dialect-keyed dispatch with least-loaded + thread-affinity selection (SPEC-001 REQ-008)
- [x] **Dialect distribution (SPEC-009)** — `(meta (teach @router …))` registers, `(meta (query (speak? X)))` discovers, `(meta (subscribe …))` pushes new teaches to subscribed agents
- [x] Deployed on Fly.io (`cbcl-lfe.anuna.io`)

Commits tell the story: `3c12a34` CSEXP · `36f2d8e` dialects · `f65b386` R1–R4 · `1c76951` pipeline · `22fb92c` fuzz.

---

## What's stubbed or missing

- [ ] R5 shape + causal contracts (SPEC-002)
- [ ] `SupervisionPolicy` behaviour — fail_stop · redispatch · circuit · compensate (SPEC-005)
- [ ] RFC 9421 webhook signing
- [ ] JWT + DID authenticators (SPEC-004)
- [ ] Argon2id for shared-secret verification
- [ ] Firehose subscription endpoint
- [ ] Peer-to-peer `(meta (teach @<other-agent> …))` forwarding (SPEC-009 slice 3)
- [ ] Prometheus metrics
- [ ] Mnesia substrate (currently ETS; lost on restart)

Nothing blocks the evaluation. All reachable without reinventing OTP primitives.

---

## Deployment (today)

```
Fly.io, region: sin (Singapore)

  cbcl-router  cbcl-lfe.anuna.io  (shared-cpu-1x / 512 MB)
         │ WSS
         ▼
  cbcl-hello-agent     capability: elf:hello     (shared-cpu-1x / 256 MB)

DNS:     anuna.io zone (Cloudflare, DNS-only) → CNAME *.fly.dev
Secrets: Fly encrypted store (CBCL_SECRETS_JSON, AGENT_SECRET, ...)
State:   ETS (ephemeral, wiped on redeploy; mnesia+volume on roadmap)
Scale:   1 machine per app — HA pair needs SPEC-003 clustering
```

Peered with `elf-slack-bridge` at `elf.anuna.io` for a live Slack → CBCL → agent → receipt path.

---

## The evaluation

Four questions to judge the port:

1. Does the **parser** feel right? Pattern-matching on S-expressions as BEAM terms vs struct-field access in Rust.
2. Does **supervision** feel right? A `supervisor` child spec vs ~500 LOC of custom supervision logic.
3. Does the **per-connection-process model** feel right? Each WebSocket is its own `gen_server`; crashes isolated; scaling is process count.
4. Does the **language-for-the-problem** match feel right? LFE for the Lisp wire format, OTP for supervised long-lived connection management.

If yes on all four: commit to the full port. If no on any: document what felt wrong and decide.

---

## Why LFE for the router?

The Rust implementation (`cbcl-router-experimental`) was the starting point — it
proved the wire format and the differential oracle. The production router is
LFE/OTP because long-lived agent connections want the primitives Erlang already
ships: per-connection supervised processes, mailbox-based dispatch, transparent
distribution, hot-code paths for evolving the router under live load.

| | **cbcl-router-experimental (Rust)** | **cbcl-router (LFE/OTP)** |
|---|---|---|
| Reference implementation | ✓ | — |
| Production deploy target | — | ✓ |
| Supervision primitives | hand-rolled on tokio | native OTP |
| Parser lineage | Lean 4 → Rust translation | hand-rolled, diffed against Lean oracle |
| Wire → term conversion | serde struct intermediate | direct BEAM term |
| Differential oracle | is the oracle | consumer of the oracle |

**Two implementations, one spec, one proof.** The Rust router stays as the oracle; the LFE router is what runs. If the LFE port passes 156/156 + fuzz, the spec is well-defined enough to port; if it diverges, we learn where the spec is under-specified.

---

## Layout

```
cbcl-router/
├── rebar.config                           project + deps (LFE plugin)
├── apps/cbcl_router/src/
│   ├── cbcl-router-app.lfe                application behaviour
│   ├── cbcl-router-sup.lfe                top-level supervisor
│   ├── cbcl-parser.lfe                    Layer 1/2/3 + canonical serialiser
│   ├── cbcl-csexp.lfe                     RFC 9804 CSEXP parse + serialize
│   ├── cbcl-vector-diff.lfe               differential harness + pipeline eval
│   ├── cbcl-ingress-handler.lfe           POST /ingress/v1/messages
│   ├── cbcl-agent-ws.lfe                  WebSocket /agent/v1
│   ├── cbcl-dispatcher.lfe                capability → agent routing
│   ├── cbcl-agent-registry.lfe            connected-agent tracking
│   ├── cbcl-storage.lfe                   receipt log (ETS)
│   ├── cbcl-auth.lfe                      shared-secret auth stub
│   └── cbcl-health-handler.lfe            /healthz + /readyz
└── scripts/
    ├── fetch-test-vectors.sh              pin oracle corpus from cbcl-rs
    ├── fuzz_against_lean.py               live fuzz vs Lean binary
    └── demo.sh                            end-to-end round trip
```

---

## Quickstart

```bash
# Requires Erlang/OTP 26+, rebar3, rebar3_lfe plugin
rebar3 compile                    # compile LFE + Erlang
rebar3 shell                      # interactive development
rebar3 eunit                      # run unit tests
rebar3 as prod release            # production release
```

```bash
# Parser-parity sanity check
./scripts/fetch-test-vectors.sh
echo '(cbcl-vector-diff:run-everything)' | rebar3 lfe repl
# → GRAND TOTAL: total=156 pass=156 fail=0

# End-to-end round trip
./scripts/demo.sh
```

Deploy: `fly deploy` (see `docs/DEPLOY-FLY.md`).

---

<!-- _class: lead -->
<!-- _paginate: false -->

# Does OTP fit?

<div class="lead">So far: yes.</div>

<br/>

<div class="sub">
Parser matches the Lean reference at 156/156.<br/>
Supervision, dispatch, per-connection processes — all native.<br/>
The rest of the spec is reachable without reinventing OTP primitives.
</div>

<br/>

<div class="sub">
codeberg.org/anuna/cbcl-router · cbcl-lfe.anuna.io<br/>
docs/PARSER-STATUS.md · docs/DEPLOY-FLY.md<br/>
arXiv:2604.14512 (LangSec 2026)
</div>

<br/>

Questions?
