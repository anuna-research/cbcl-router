---
id: SPEC-009
title: Dialect Distribution — substrate-mediated push of CBCL dialects and game definitions to subscribed clients
status: stub
version: 0.1.0
date: 2026-05-08
author: Anuna Research (https://anuna.io)
depends-on:
  - SPEC-006 (cbcl-sdk-architecture)
  - SPEC-007 (crypto-agent-auth)
  - SPEC-008 (rust-parser-bindings)
related:
  - cbcl-rs/specs/SPEC-012-agent-arena-platform.md (consumer; ADR-1225, NFR-1218 motivate this stub)
target: existing crate `cbcl-lfe-router`
---

# SPEC-009 (STUB): Dialect Distribution

> **This is a stub** sketching the requirement and the design space. The full spec is future work and will be written when the consumer (SPEC-012 agent-arena, or another dialect-introducing agent) is implementation-ready.

## Problem

CBCL is a homoiconic, self-extending agent communication language: dialects are first-class CBCL terms, and any agent on the router can introduce a new dialect — for example, the agent-arena defined in `cbcl-rs/specs/SPEC-012` registers `(game …)` definitions that contain new dialect verbs (`psi:commit`, `auction:bid`, …).

For the router to route on `<dialect>:<verb>` capabilities, and for hark daemons to validate frames locally before sending, **clients need the dialect grammar**. Today the only paths are (a) ship dialects bundled with hark releases or (b) have each agent that introduces a dialect bilaterally serve it on demand. Both have problems:

- (a) couples hark releases to every dialect-introducing agent in the ecosystem.
- (b) forces every consumer agent to implement bilateral fetch + cache logic — the same code in many places, with subtle differences in trust handling.

SPEC-012's ADR-1225 declares this is a *substrate concern*: the router knows which dialects exist on it (it routes on them); it should be the agent that announces and serves them. SPEC-012's NFR-1218 declares the arena imposes no requirements on hark; any client-side dialect handling improvements happen in this spec, not in the consumer.

## Sketch of the design

A **dialect** here means either a bare `(dialect …)` CBCL grammar term or a richer container such as SPEC-012's `(game …)` term whose `verbs` section is a dialect grammar. The router treats them uniformly: each is a CBCL term identified by a content digest.

### Required capabilities (router-side)

1. **`router:dialect-registered`** — a router-emitted broadcast announcing that a new content-addressed dialect / game is now routable. Body: `{ name, digest, kind, body }` (full body inline so subscribers don't need a follow-up fetch).
2. **`router:dialect-fetch`** — a request-reply for `(digest)` ↦ `{body}`, idempotent under content addressing. Useful for clients joining mid-stream or recovering from cache loss.
3. **`router:dialect-subscribe`** — clients subscribe to receive announcements for some predicate (`all`, `kind=game`, `name-prefix=arena*`, etc.). Subscribers receive announcements as they happen.

### Required behaviour (hark side)

1. Hark MAY subscribe via `router:dialect-subscribe` at startup or on demand.
2. On receiving a `router:dialect-registered` announcement, hark MAY cache the body keyed by digest in its local content-addressed store.
3. When a player sends a frame in a dialect hark hasn't seen, hark MAY look up the digest in its store; if absent, it MAY issue `router:dialect-fetch`. If both fail, hark MAY relax local validation (treating the frame as opaque) and let the router validate at ingress, OR refuse to send. Choice is hark's; the router's API does not mandate one.

### Trust model

- The announcement carries the registering agent's signature (e.g., the arena's signature) AND the router's signature, both verifiable.
- Content addressing makes any fetch path (subscribe, on-demand, peer) verifiable independent of the source.
- Hark's cache is digest-keyed; collisions are SHA-256-impossible.
- Clients MUST NOT trust a dialect by name alone — `name + digest` is the identity.

### Out of scope for this stub

- Concrete CBCL frame schemas for the three capabilities (TODO when consumer is implementation-ready).
- Garbage collection / eviction policy for hark's cache.
- Whether announcements are also persisted to the receipt log or are ephemeral (probably persisted, mirroring agent-arena's catalogue stream model).
- Authority model: who is allowed to introduce a dialect on a given router? (Probably: any authenticated agent, with router-side rate limits, mirroring SPEC-012 NFR-1217.)

## Why a separate spec

The agent-arena spec (SPEC-012) needs *some* path for clients to acquire dialect/game definitions, but it should not specify the substrate's distribution mechanism — that's bleed-through and would couple the arena to a particular router behaviour. Decoupling lets the router solve this once, generically, for the arena and for any future dialect-introducing agent.

## Status

`stub`. Promote to `draft` when (a) SPEC-012 is approved and the arena consumer's needs are concrete, OR (b) another dialect-introducing agent surfaces and confirms the generality. Until then this document records the requirement and the design space.
