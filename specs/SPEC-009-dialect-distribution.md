---
id: SPEC-009
title: Dialect Distribution — substrate-mediated push of CBCL dialects and game definitions to subscribed clients
status: draft (slices 1 + 2 implemented; persistence + canonicaliser still open)
version: 0.3.0
date: 2026-05-11
author: Anuna Research (https://anuna.io)
depends-on:
  - SPEC-006 (cbcl-sdk-architecture)
  - SPEC-007 (crypto-agent-auth)
  - SPEC-008 (rust-parser-bindings)
related:
  - cbcl-rs/specs/SPEC-012-agent-arena-platform.md (consumer; ADR-1225, NFR-1218 motivate this spec)
  - cbcl-rs/specs/SPEC-002-structural-contracts.md (meta-teach / meta-query grammar definitions)
target: existing crate `cbcl-router`
---

# SPEC-009: Dialect Distribution

> **Status:** Slices 1 (pull) and 2 (push + subscribe) are implemented and tested end-to-end against the canonical cbcl-rs meta grammar. Open work is persistence (ETS → Mnesia), the canonical SExpr serializer (currently LFE-side; should move to cbcl-erl), and authority gating (currently any authenticated principal can teach).

## Problem

CBCL is a homoiconic, self-extending agent communication language: dialects are first-class CBCL terms, and any agent on the router can introduce a new dialect — for example, the agent-arena defined in `cbcl-rs/specs/SPEC-012` registers `(game …)` definitions that contain new dialect verbs (`psi:commit`, `auction:bid`, …).

For the router to route on `<dialect>:<verb>` capabilities, and for hark daemons to validate frames locally before sending, **clients need the dialect grammar**. Today the only paths are (a) ship dialects bundled with hark releases or (b) have each agent that introduces a dialect bilaterally serve it on demand. Both have problems:

- (a) couples hark releases to every dialect-introducing agent in the ecosystem.
- (b) forces every consumer agent to implement bilateral fetch + cache logic — the same code in many places, with subtle differences in trust handling.

SPEC-012's ADR-1225 declares this is a *substrate concern*: the router knows which dialects exist on it (it routes on them); it should be the agent that announces and serves them. SPEC-012's NFR-1218 declares the arena imposes no requirements on hark; any client-side dialect handling improvements happen in this spec, not in the consumer.

## Design

A **dialect** here means either a bare `(define …)` CBCL grammar term or a richer container such as SPEC-012's `(game …)` term whose `verbs` section is a dialect grammar. The router treats them uniformly: each is the inner form of a `(meta (teach @router (define …)))` message, identified by the SHA-256 content digest of its canonical rendering.

### Wire grammar (canonical, from cbcl-rs)

The substrate reuses the meta-message primitives already defined in `cbcl-rs/specs/SPEC-002-structural-contracts.md` (REQ-208, REQ-210). No router-namespaced verbs are introduced.

| Direction        | Frame                                                                 | Effect                                                                                              |
| ---------------- | --------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| Producer → router | `(meta (teach @router (define <name> <ancestors> <author> …)))`       | Router stores the inner define keyed by content digest; reply carries `:digest`, `:name`; subscribers fanned out. |
| Consumer → router | `(meta (query (speak? <name>)))`                                      | Router replies with `(meta (teach @<consumer> (define <name> …)))` if it has the dialect, else error. |
| Agent → router   | `(meta (subscribe (speak? <pattern>)))`                               | Subscribes the agent's WebSocket pid for push of any future teach whose dialect name matches. Pattern is exact or `<prefix>*` or `*`. |
| Router → agent   | `(meta (teach @<agent> (define …)))`                                  | Push announcement: a subscribed dialect was just taught to the router.                              |
| Producer → agent | `(meta (teach @<other-agent> (define …)))`                            | Substrate-proxied peer-to-peer teach (stub: returns `agent-teach-proxy-not-implemented` until wired). |

The query reply is itself a `teach` — answering "do you speak X?" by teaching X back is the natural one-round-trip shape and reuses existing primitives. `subscribe` is an LFE-facade extension; cbcl-rs accepts any meta operation as a generic meta form, so the grammar is unchanged upstream. A future cbcl-rs amendment may formalise it.

### Consumer flow — pull (on-demand learning)

A fresh agent looking up a specific dialect from the router:

1. Connect (WebSocket `/agent/v1`, hello with current capabilities).
2. Discover: send `(meta (query (speak? <name>)))`. If the router knows it, the reply parses as `#{kind=>meta-message, operation=>teach, dialect_name=>name, inner=>sexpr}`.
3. Install: interpret the inner `(define …)` — load whatever skills/code the workflow requires. (Outside the router's concern; the substrate doesn't run code on the agent's behalf.)
4. Re-register hello (or upgrade) with `dialects` now listing the new dialect name. Subsequent frames in that dialect dispatch to the agent.

### Consumer flow — push (continuous interest)

A fresh agent declaring forward-looking interest:

1. Connect via WebSocket.
2. Subscribe: send `(meta (subscribe (speak? <pattern>)))`. Pattern is exact (`arena-v1`), prefix (`arena-*`), or wildcard (`*`). The router pins the subscription to the WebSocket pid; disconnection cleans it up automatically via process monitor.
3. Whenever a matching teach arrives at the router, the agent receives a `(meta (teach @<agent> (define …)))` frame on its WebSocket.
4. Install and re-advertise as in the pull flow.

Subscription is itself a capability declaration of intent — "I'd like to become capable of any future dialect matching this pattern". Capability (now) and subscription (future) sit alongside each other on the agent's identity.

### Trust model

- **Identity is `name + digest`.** Clients MUST NOT trust a dialect by name alone — name uniqueness is not enforced across versions, only the digest is.
- **Content addressing.** The digest is computed over a canonical rendering of the inner `(define …)` form. Identical defines produce identical digests, independent of source whitespace or which producer taught them.
- **Authorisation to teach the router.** Currently: any authenticated principal (per `cbcl-auth:authenticate`) may teach. The stored row records the teaching principal so audit/review can attribute claims. Tighter gating — capability-scope (`dialect:publish` issued via `cbcl-auth-shell-capability`) or author-signature requirements — is straightforward to add in the dispatcher and is deferred until policy is set.
- **R1–R5 validation.** The cbcl-rs parser pipeline rejects malformed defines before they reach the router (REQ-208 / REQ-210). The router does not re-validate; defines that pass parsing have already passed structural verification.

### Implementation pointers

| Concern                                                  | Module                                                                |
| -------------------------------------------------------- | --------------------------------------------------------------------- |
| Meta-grammar shape translation (NIF → LFE map)           | `cbcl-parser.lfe` — `nif->lfe-meta`, adds `teach`, `subscribe`, `unsubscribe`, and `query list` clauses |
| Meta dispatch (`teach` to `@router`, `query`)            | `cbcl-dispatcher.lfe` — `handle-meta`, `handle-teach`, `handle-query` |
| Subscribe / unsubscribe handling (needs WS pid)          | `cbcl-agent-ws.lfe` — `handle-meta`, `handle-subscribe`, `handle-unsubscribe` + `push-teach` info clause |
| Content-addressed store                                  | `cbcl-dialect-store.lfe` — `teach/3`, `fetch/1`, `resolve-name/1`, `list-all/0` |
| Subscription registry                                    | `cbcl-subscription-store.lfe` — `subscribe/3`, `unsubscribe/2`, `matching/1`, process-monitor cleanup |
| Push fan-out on teach                                    | `cbcl-dispatcher.lfe` — `announce-to-subscribers`, `push-teach-to-subscriber` |
| Canonical render for digest stability                    | `cbcl-sexpr-render.lfe` — stop-gap until cbcl-erl exposes a serializer |
| Registry collapse (capability ≡ dialect)                 | `cbcl-agent-registry.lfe` — `register/4` drops separate `capabilities` field |
| End-to-end tests                                         | `cbcl-dialect-distribution-tests.lfe`                                 |

The previous `capabilities` field on agent registration is gone: an agent declares the **dialects** it can perform, and the dispatcher routes by dialect identity. SPEC-001's `<dialect>:<verb>` capability string is still synthesised for the response payload, but is no longer used for routing.

### Open for follow-up work

- **Persistence.** Dialect store and subscription store are ETS-only, in-memory. Lost on restart. Promotion to Mnesia mirrors `cbcl-storage`.
- **Garbage collection / eviction.** Not modelled; both stores grow monotonically.
- **Canonical serializer in cbcl-erl.** The LFE-side `cbcl-sexpr-render` is a temporary; when cbcl-erl exposes a serializer the digest computation should switch to it.
- **Authority model.** See trust-model note above — capability gating against `cbcl-auth-shell-capability` is one dispatcher change away.
- **Versioned routing.** `resolve-name/1` returns the latest teach for a name (latest-write-wins). Routing on `name@digest` (multi-version coexistence) is future work.
- **Peer-to-peer teach forwarding.** `(meta (teach @<other-agent> …))` returns `agent-teach-proxy-not-implemented`; needs to push through the recipient's WebSocket the same way subscription push does.
- **Subscribe upstream.** `(meta (subscribe …))` rides cbcl-rs's open meta-operation slot. If the primitive proves load-bearing, an upstream cbcl-rs amendment to formalise it would clean up the grammar story.

## Why a separate spec

The agent-arena spec (SPEC-012) needs *some* path for clients to acquire dialect/game definitions, but it should not specify the substrate's distribution mechanism — that's bleed-through and would couple the arena to a particular router behaviour. Decoupling lets the router solve this once, generically, for the arena and for any future dialect-introducing agent.
