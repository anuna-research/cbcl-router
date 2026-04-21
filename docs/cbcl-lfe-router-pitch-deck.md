---
marp: true
theme: default
paginate: true
header: 'cbcl-lfe-router · pitch'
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

# Your agents are talking to each other.

<div class="lead">The messages between them are the attack surface.</div>

<br/>

<div class="sub">cbcl-lfe-router — an agent boundary you can actually defend.</div>

<br/>

Apache-2.0 · codeberg.org/anuna/cbcl-lfe-router · cbcl-lfe.anuna.io

---

## You've been told the answer is one of these

- **MCP / free-form tool calls** — Turing-complete inputs; validity undecidable
- **Custom REST + JSON APIs** — you wrote the parser; you own the CVEs
- **LLM-to-LLM natural language** — weird machines all the way down
- **Human-in-the-loop review** — the actual throttle; it doesn't scale

Every one of these leaves **the parser as the attack surface**. Every one forces you to manually reason about *"can this message cause harm?"*

That reasoning scales with agent count. Your agent count is going up.

---

## One class of bug, three names

- **Parser differentials** — two implementations, same bytes, different parse trees. (The entire CVE history of ASN.1, XML, JSON parsers.)
- **Unbounded expansion** — one message forces arbitrary work. (Billion-laughs, zip-bombs, prompt-injected agent loops.)
- **Weird machines** — input triggers state transitions nobody meant to expose. (Smuggling past a CFG parser; Turing-completeness via template languages.)

All three are **language-theoretic problems.** All three have language-theoretic solutions.

The agent ecosystem has been ignoring 20 years of LangSec research and paying the tuition over and over.

---

<!-- _class: lead -->
<!-- _paginate: false -->

# Trust in the data.

<div class="lead">Not the deployment.</div>

---

## CBCL sits at DCFL

Deterministic context-free language — the minimal class that:

- supports **nested structure** (you need this for messages)
- guarantees **every conformant parser produces the same parse tree** (you *really* need this)
- keeps **self-extension inside the class** (dialects are themselves valid CBCL messages)

| Above DCFL (CFG, Turing-complete) | Below DCFL (regular) | **DCFL** |
|---|---|---|
| Weird machines inevitable | Can't express agent messages | Parser equivalence by construction |

**DCFL is the choice that makes formal verification tractable.** It's why CBCL can be proved safe and JSON can't.

---

## R1–R4, machine-checked

| | What it forbids | How |
|---|---|---|
| **R1** | Recursive template definitions | Static graph-cycle check · Lean-proven |
| **R2** | Unbounded resource use | Declared `:max-depth`, `:max-expansion`, `:verification-time` · Lean-proven |
| **R3** | Redefining core semantics | Reserved performatives cannot be shadowed · Lean-proven |
| **R4** | Tampered or unsigned dialects | Ed25519 over canonical bytes · runtime-verified |

R1–R3 proved in **Lean 4** on the reference parser. Every conformant implementation inherits the proof. R4 is a standard signature check over canonical bytes.

Paper: [arXiv:2604.14512](https://arxiv.org/abs/2604.14512) — LangSec 2026.

---

## The boundary moves

Today: **after human review**, because the parser can't characterize input safety.

With CBCL: **at the parser**, because the parser characterized safety for you.

| Before | Now |
|---|---|
| Slack user → manual approval → agent | Slack user → CBCL ask → agent |
| Cross-org only via shared IdP | Cross-org via DID + R1–R3 ceilings |
| Per-tenant sandbox / VM | Shared router; bounds declared per-dialect |
| LLM output walled behind a firewall | LLM output → CBCL → internal system |

<div class="claim">You're not strengthening the boundary. You're putting it somewhere it couldn't live before.</div>

---

## "Here's my CPU — open a port for CBCL"

What capability-based computing (E, KeyKOS, Pony, Cap'n'Proto) gave you **inside a runtime**, CBCL gives you **across the network** — at wire level, with a Lean-verified spec.

Register a capability. Listen on a port. An untrusted caller's message reaches your handler only if it:

- parsed as CBCL
- stayed within R1–R3 bounds
- authenticated as a known principal
- matched a capability you chose to register

**The personal-server vision — actually defensible.**

---

## Honest scope

CBCL proves: well-formed · cost-bounded · non-core-redefining · optionally signed.

It does **not** prove:

- **Transport-level DoS** — rate limits still live at the listener.
- **Authorization** — *should* you act on this? (Bearer / JWT / DID — not the parser's job.)
- **Agent soundness** — your handler still has to correctly process bounded-but-adversarial content.

"Open a port for CBCL" is defensible. "Open a port with no auth" is not.

<div class="claim">Parser-level guarantees move the bar. They don't replace the stack.</div>

---

<!-- _class: lead -->
<!-- _paginate: false -->

# Why the LFE port

<div class="sub">The router is plumbing. OTP already wrote it.</div>

---

## OTP shipped this in 1996

A routing fabric needs: supervision, per-connection processes, heartbeats, distribution, fault isolation, hot code reload. Telecom switches have been running this on BEAM for 30 years.

| | **Rewrite from scratch** | **LFE / OTP** |
|---|---|---|
| Supervision | ~500 LOC custom | `supervisor` child spec |
| Per-connection process | async task + manual cleanup | 4 KB `gen_server` |
| Heartbeats + timeouts | hand-rolled | `erlang:monitor`, gen_server timeouts |
| Distribution | 2+ year project | `net_kernel`, `global`, `pg` |
| Hot code reload | ✗ | routine |

**We didn't reinvent the router. We ported the novel parts.**

---

## CBCL is a Lisp. So is LFE.

```
(ask @calendar "book"                    (LFE term after parsing)
  :when "2026-05-01T10:00Z"       =      [ask, '@calendar', <<"book">>,
  :attendees (@alice @bob))                  {keyword, ':when', ...}, ...]
```

Zero `serde`. Zero struct marshalling. Parse once, pattern-match forever.

Router handlers read messages the way the *spec* reads them. That's not a performance claim — **it's a correctness claim.** The intermediate representation that bugs historically hide in doesn't exist here.

---

## What we shipped

- **156/156** against the Lean-verified oracle
  `messages · sexpr · dialects · R1–R4 · pipeline` — one weekend, three ports of the parser
- **Fuzz harness** driving the live Lean binary — grammar / mutate / random modes; every divergence triaged
- **Deployed** on Fly.io at `cbcl-lfe.anuna.io` — one HTTPS + WSS endpoint, live today
- **Full OTP topology** running — supervisor, dispatcher, agent registry, ingress, WS handler
- **End-to-end demo** — Slack slash command → bridge → CBCL ask → agent → receipt, byte-identical

Full status: `docs/PARSER-STATUS.md`.

---

## Three implementations, one proof

```
              Lean 4 spec
               │ (proves R1–R3)
               ▼
         cbcl-parse binary   ←──────→   oracle JSON corpus
                                              │
               ┌──── cbcl-rs (Rust reference) ─────────→  156/156 ✓
               └──── cbcl-lfe-router (this)    ─────────→  156/156 ✓
```

Two ports, one spec, one proof. Every CBCL-speaking peer can cross-verify against every other.

**Parser-differential attacks aren't mitigated — they're ruled out by construction.**

---

## Who this is for

- **Personal-node / sovereign-compute agents** — your laptop, your DID, your capability registry
- **Untrusted-ingress → trusted-agent bridges** — Slack, email, webhooks, CLI tools
- **Cross-org agent federation** — supply chain, partner networks, multi-party workflows
- **Safety-critical agent systems** — regulated industries, autonomy, defence, medical
- **BEAM / OTP evaluation teams** — this is the port that answers "does OTP fit agent infra?"

## Who this isn't for

- You need DAG workflows **today** → Hatchet / Temporal
- You need TS / Python SDKs **today** → the Rust reference (`cbcl-rs`)
- One agent, three messages a day → cron + curl

---

## The precedent

| What | Shifted trust from | Shifted trust to |
|---|---|---|
| **Git** | a central Subversion server | content-addressed commits |
| **IPFS** | hostname → content | hash → content |
| **Nostr** | platform-owned identity | self-certifying keypairs |
| **Matrix** | single-provider chat | federated, eventually consistent |
| **Certificate Transparency** | CA institutional trust | Merkle-signed public logs |
| **CBCL** | *"the parser / LLM / reviewer says it's fine"* | the data itself, verifiable offline |

cbcl-lfe-router brings this pattern to **agent messaging, on BEAM.**

Not as features. As the foundation.

---

## The category claim

Not "MCP with better auth."
Not "a message bus for LLMs."
Not "Hatchet for Lisp people."

**Infrastructure for agent systems whose trust model is the data, not the deployment.**

The parser is Lean-verified. The protocol is DCFL. The router is OTP.
The boundary can sit wherever the parser can — which now includes places humans used to have to sit.

<div class="claim">Every message that reaches your handler has already proven its shape, its cost ceiling, and its provenance — before your code runs.</div>

---

## Where to go next

```bash
# Try it locally
git clone https://codeberg.org/anuna/cbcl-lfe-router
cd cbcl-lfe-router
rebar3 shell
./scripts/demo.sh                         # HTTP ingress → WSS agent → receipt

# Parser-parity sanity check
./scripts/fetch-test-vectors.sh
echo '(cbcl-vector-diff:run-everything)' | rebar3 lfe repl
# → GRAND TOTAL: total=156 pass=156 fail=0

# Fuzz against the live Lean binary
./scripts/fuzz_against_lean.py --mode grammar --count 1000
```

Talk to the live instance: `cbcl-lfe.anuna.io` (bearer auth; see README).

---

<!-- _class: lead -->
<!-- _paginate: false -->

# Trust in the data.

<div class="lead">Not the deployment.</div>

<br/>

<div class="sub">
codeberg.org/anuna/cbcl-lfe-router · cbcl-lfe.anuna.io<br/>
codeberg.org/anuna/cbcl-rs · arXiv:2604.14512 (LangSec 2026)<br/>
docs/PARSER-STATUS.md · docs/cbcl-lfe-router-deck.md (technical deck)
</div>

<br/>

Questions?
