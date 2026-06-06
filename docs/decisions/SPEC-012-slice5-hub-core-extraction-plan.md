# SPEC-012 Slice-5 — `hub_core` extraction + chat/router consolidation (plan)

Status: **scoping** (cross-repo: `cbcl-router` + `cbcl-chat` → one umbrella). This
is the plan for ADR-004 (consolidate into `hub_core` + `chat` + `router` apps) and
the part of REQ-008/REQ-010 that needs the chat app. Tier-1 (it unifies the
auth-core wire across both hubs). Companion to the slices-0–4 work now in PR #9.

## 0. Inputs (from mapping both repos)

- `cbcl-chat` is the same stack (LFE umbrella `apps/cbcl_chat`, cowboy, enacl,
  `cbcl_erl` NIF from the shared `cbcl-rs` pin). It has a clean **pure core**
  (`cbcl-core-{frame,msg,wire,cap,dialect,poll,history}`) behind a `check-boundary`
  xref gate, a stateful chat shell (`cbcl-chat-{session-ws,room,rooms,store,
  mnesia,roomcfg,invite,members,keypkg,dialects,...}`), and a **browser web
  client** at `apps/cbcl_chat/priv/web/` (`app.js` + lit-html + OpenMLS wasm,
  served over cowboy at `/chat/v1`).
- **Wire-format divergence (the crux).**
  - `cbcl-chat` signs the **bare canonical payload**: frame `len(4) ‖ payload ‖
    sig(64)`, `sig = Ed25519(sk, payload)` (`cbcl-core-frame` + `cbcl-crypto-
    ed25519`; the JS client signs the same in `app.js`). No seq / conn_nonce /
    hub_id / audience / DS_TAG.
  - `cbcl-router` (slices 0–4) signs the **v0.5.2 domain-separated envelope**:
    frame `len(4) ‖ seq(8) ‖ payload ‖ sig(64)`, `sig = Ed25519(sk, DS_TAG ‖
    hub_id ‖ audience ‖ seq ‖ conn_nonce ‖ canonical_payload)` (`cbcl-signed-
    frame` + `cbcl-frame-verify`).
  - The bare-payload form is precisely the **replay regression** that the 3-round
    adversarial design review removed (amendment A, v0.5.2). So consolidation
    **must unify on the envelope**, not keep the bare signature. `cbcl-chat`'s
    wire and its JS client get a Tier-1 upgrade. This resolves the long-standing
    "inherited CON-006 format" caveat: the envelope must be **added** in `hub_core`.
- Duplication to collapse: each repo carries its own `cbcl_erl`, `cbcl-parser`,
  `cbcl-crypto-ed25519`, `scripts/build-cbcl-erl.sh`, `check-boundary.escript`,
  and the macOS-arm64 enacl build fix (only `cbcl-router` has the latter — carry
  it into the umbrella).

## 1. Target architecture (ADR-004 / OQ-005)

One rebar3 umbrella (proposed name **`cbcl-hub`**), three apps:

- **`hub_core`** — the shared, transport-agnostic foundation:
  - the **v0.5.2 signed envelope + codec** (`cbcl-signed-frame`) and the **pure
    per-frame verification policy** (`cbcl-frame-verify`) — seeded from
    `cbcl-router`'s reviewed implementation (NOT cbcl-chat's bare-payload one);
  - `cbcl_erl` + `cbcl-parser` + `cbcl-crypto-ed25519` (one canonical build);
  - the genuinely-shared pure cores from chat (`cbcl-core-{msg,wire,cap,dialect}`)
    re-pointed at the envelope codec;
  - identity (hello key-binding, connect-PoP) and `cbcl-authz`;
  - the shared build (`build-cbcl-erl.sh`, the enacl override, `check-boundary`).
- **`chat`** — rooms, presence, membership, E2EE/MLS (`cbcl-chat-*`), the web
  client (`priv/web`), Mnesia store. A *fanning* hub on `hub_core`.
- **`router`** — dispatch, lease/exactly-once, authz, rate-limit, HTTP ingress,
  webhook (slices 0–4). A *routing* hub on `hub_core`.

"Fan vs route" and "WS vs HTTP" become which apps are deployed (OQ-005: decide
whether chat/router can also deploy independently from the umbrella).

## 2. Migration steps (each ships + is verified independently)

> Order matters: unify the wire FIRST (Tier-1, security-sensitive), then physically
> move code. Do it under the same adversarial-review discipline as slices 0–4.

1. **Bring `cbcl-chat` onto the v0.5.2 envelope** (Tier-1, in `cbcl-chat`, before any
   repo merge). Replace bare-payload sign/verify in `cbcl-core-frame` +
   `cbcl-chat-session-ws` + `cbcl-crypto` path with the envelope (`seq`,
   server-issued `conn_nonce`, `hub_id`, `audience`=recipient, DS_TAG; verify-
   exact-bytes; connect-PoP). Port `cbcl-router`'s `cbcl-signed-frame` /
   `cbcl-frame-verify` as the implementation. **This is the load-bearing,
   highest-risk step** — gets its own cross-model + human security review.
   - Includes upgrading the **JS web client** (`app.js`) to build the envelope
     (it currently signs the bare payload via WebCrypto) — and any MLS-wire
     assumptions about the frame shape.
   - Acceptance: a chat member connects over the envelope wire; replay / cross-
     room / connect-PoP negatives reject (mirror `cbcl-router`'s TEST-001 +
     fuzz). Old bare-payload frames are rejected (no backwards-compat, v1).
2. **Extract `hub_core`** from the now-aligned codec + crypto + parser + shared
   pure cores. Seed from `cbcl-router`'s reviewed modules; delete the duplicate
   copies in each app. Wire the `check-boundary` gate to cover `hub_core`'s pure
   modules (union of both repos' rules). One `cbcl_erl`/enacl build.
3. **Re-home `chat` and `router` as apps on `hub_core`** in the umbrella
   (`cbcl-hub`). Both compile + their full test suites pass against the shared
   core. Resolve OQ-005 (repo name; independent deployability).
4. **Wire the webhook door + channel fan** (finishes REQ-010): the `hub_core`
   HTTP door (from `router`'s `cbcl-webhook` mint) posts the on-behalf,
   `untrusted-external`-provenance `tell` into a `chat` channel via chat's room
   fan-out — discharging TEST-010 end-to-end (the router-side mint is already
   built + tested).
5. **(Slice-6, separate)** collapse `hark` to the one transport once `hub_core`
   is stable.

## 3. Risks / decisions

- **Tier-1 wire change to a second codebase + a browser client.** Step 1 is the
  real work and the real risk; treat `app.js`'s envelope signing as auth-core
  (WebCrypto Ed25519 over the exact envelope bytes — byte-for-byte parity with
  the LFE verifier or every frame fails).
- **MLS/E2EE interaction**: the envelope wraps the (possibly MLS-encrypted)
  payload; confirm MLS ciphertext is the `canonical_payload` the signature
  covers, and that `audience`/`seq` are outside the encrypted region.
- **Storage**: chat is tightly bound to Mnesia (`cbcl-chat-store`); `router` uses
  its own. Keep storage app-local for V1 (don't force a shared abstraction).
- **Don't regress slices 0–4**: `router`'s 294 tests must stay green after the
  move; the envelope already matches, so step 2/3 should be mechanical for router.
- **Carry the macOS-arm64 enacl override** into the umbrella `rebar.config`.
- OQ-005 (repo name `cbcl-hub`? independent app deploys?) and the
  inherited-format question are resolved by step 1 (chat adopts the envelope).

## 4. Tracked debt this unblocks
- The webhook HTTP door + channel fan (step 4).
- The "inherited SPEC-001/SPEC-003 CON-006 format" confirmation (answered: chat
  is on bare-payload; step 1 upgrades it to the envelope).

## 5. Suggested execution
A `cbcl-hub` umbrella hence plan (`IMPL-HUB`) mirroring this — step 1 gated behind
its own Tier-1 review, steps 2–4 behind per-step tests + a final integration
review, same discipline that drove slices 0–4 to convergence.
