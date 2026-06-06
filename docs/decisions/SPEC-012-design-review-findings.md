# SPEC-012 — Tier-1 Design Review: BLOCKING findings + proposed amendments

Gate: `task-tier1-design-review` (IMPL-012, `plans/signed-member-protocol-impl.spl`).
Reviewer: fresh-context cross-model adversarial reviewer.
**Verdict: BLOCKING_FINDINGS — design does NOT converge.** Slice-1 implementation
stays gated. The spec requires amendment (below) before the review can pass and
before the human Tier-1 sign-off is meaningful.

The six blocking findings collapse to **four design changes**. Findings 1–4 are one
root cause (the signed object is underspecified); 5 and 6 are independent.

---

## Root cause of findings 1–4: "sign the payload" is insufficient

CON-001/REQ-001 sign **only** the canonical payload. There is no freshness,
ordering, connection, or audience binding, and no pinned canonical byte form. This
is **strictly weaker** than the SPEC-007 challenge-response it replaces, which
signed `nonce ‖ timestamp ‖ agent_id` against a server-issued, consumed-once
challenge. ADR-001's claim that per-frame signing is "strictly stronger" is **false
as written**.

Consequences:
- **F1 — in-context replay:** a captured `len‖payload‖sig` frame is a complete,
  re-submittable credential. Replaying a signed `(ask …)` to a routing hub →
  N executions; replaying `(reply …)`/terminal frames corrupts lease/receipt state.
- **F2 — cross-hub / cross-room replay:** the same key+wire serves fanning and
  routing hubs (REQ-008). A frame signed for a low-trust fanning room replays
  verbatim into a routing hub or a different room — pivoting a benign message into
  a routed, capability-bearing, exactly-once dispatch. Addressing is the security
  boundary but is **not** signed-bound to context.
- **F3 — no proof-of-possession at connect:** REQ-009 deletes the connect-time
  challenge; the first signed frame is itself replayable (F1), so observing any one
  signed `hello`+frame lets an attacker open a connection and impersonate the
  victim **without the private key**, then register in the routing registry.
- **F4 — canonicalization undefined + verify/canonicalize mismatch:** "sig over
  payload" never pins one canonical byte form nor mandates verify-exact-bytes. The
  current `cbcl-dispatcher:inject-thread` does string-surgery on frames (its own
  comment admits "a real implementation parses, rebuilds, and re-canonicalises") —
  so signed bytes ≠ persisted/forwarded bytes, breaking attribution. Conversely two
  encodings that parse equal defeat any byte-keyed replay/idempotency cache.

### Proposed amendment A — versioned, domain-separated canonical envelope (REQ-001 / CON-001)

Make REQ-001 normative about **what bytes are signed**. The signed input is:

```
Ed25519.sign(sk,
    DS_TAG          ‖   ;; e.g. "cbcl-signed-member/v1" domain separation
    hub_id          ‖   ;; target hub identifier      (kills cross-hub replay, F2)
    audience        ‖   ;; target room/channel or agent handle (kills cross-room, F2)
    seq             ‖   ;; per-connection monotonic sequence   (kills in-conn replay/reorder, F1)
    conn_nonce/ts   ‖   ;; server-issued connection nonce echoed per frame, or bounded timestamp (freshness + PoP, F1/F3)
    canonical_payload)  ;; the ONE cbcl-rs / cbcl_erl canonical encoding
```

Hub MUST: (a) accept **only** canonical bytes and **verify over exactly the bytes
received**; (b) enforce strict `seq` monotonicity per connection; (c) maintain a
bounded per-connection replay cache + freshness window; (d) require a **connect-time
signature over a server-issued connection nonce** (a minimal challenge — yes, this
is a small, stateless echo, not the old full challenge-response handshake);
(e) **never mutate a signed frame** — carry `thread`/receipt correlation in hub-side
lease state, not by editing signed bytes (kill the `inject-thread` pattern).

> This reconciles with REQ-009: we still delete the *stateful per-connection
> challenge-response handshake + session tokens*, but we restore the one property it
> uniquely provided — connect-time proof-of-possession + per-frame freshness — by
> folding a server nonce + seq into the signed envelope. ADR-001's "strictly
> stronger" wording must be corrected to "stronger attribution; equal freshness via
> the envelope."

---

## F5 (BLOCKING) — exactly-once lease redispatch: open double-execution window + forgeable correlation

REQ-007/CON-003 redispatch on "lease expiry without a reply" but give no fencing
token, no execution heartbeat/lease-extension, and no rule that a late reply from
the original agent loses to the redispatch. So **any task whose execution time >
lease** double-executes (agent A still running → redispatch to B → both run) —
which is exactly the redispatch case. Correlation is by a `:thread`/receipt id the
agent echoes, so any connected agent can forge a terminal echoing another's receipt
(the grounding `clear-inflight-for` already needed aid/pid/session guards — evidence
the token is forgeable). Idempotency keys (CON-005) are producer-supplied and
unauthenticated against the body → collision/reuse returns a foreign/cached result.

### Proposed amendment B — fencing + heartbeats + bound idempotency (REQ-007 / CON-003 / CON-005)

- **Fencing token per lease**: monotonic; the hub rejects any reply bearing a stale
  fence; only one fence may "win" a receipt.
- **Execution-lease heartbeat / extend**: the selected agent may extend its lease;
  failover only after missed heartbeats, and re-delivery is **idempotent to the same
  agent** before trying the next candidate.
- **Correlation guards normative**: bind a reply to (receipt-id, agent-id, pid,
  current-session) — specify these in CON-003, do not leave to implementation.
- **Idempotency-Key bound to (keyid, content-digest)**: a key cannot be reused
  across distinct bodies/principals.
- Treat **OBS-002** (exactly-once violations) as a hard release gate.

---

## F6 (BLOCKING) — webhook on-behalf minting breaks the attribution invariant exploitably

CON-007/REQ-010 has the hub sign `(tell @channel … :from @<source> :on-behalf …)`
with the **hub's** key for a source authenticated only by HMAC/token. Three
exploits: (a) if source→{handle,channel} mapping is keyed by anything
attacker-influenceable (path/header/JSON field), one webhook secret mints messages
attributed to **any** handle / into **any** channel; (b) the minted frame is
cryptographically **indistinguishable from a real member `tell`**, so a malicious or
replayed payload becomes a *trusted instruction* to other agents (prompt-injection /
command channel) — the `:on-behalf` marker is just data an agent may ignore;
(c) CON-007 makes replay defence optional ("and/or"), but GitHub-style HMAC has no
nonce/timestamp store, so a captured POST re-mints the message.

### Proposed amendment C — server-side mapping, distinct provenance class, mandatory replay defence (REQ-010 / CON-007)

- source→{handle,channel} mapping is **server-side and immutable per configured
  source-id** — never derived from payload/headers.
- minted messages carry a **distinct, non-spoofable provenance class**
  (`untrusted-external`) that agents/clients MUST treat as untrusted and MUST NOT
  treat as an ordinary member-authored frame.
- replay defence is **mandatory** (timestamp window + consumed-nonce store, or
  idempotency-key bound to content-digest) — change CON-007's "and/or" to "and".

---

## Non-blocking (carry into implementation acceptance criteria)

1. **HTTP nonce-store exhaustion DoS** — bound + TTL = accept window; tight
   `created` window; rate-limit before the store (CON-005).
2. **EdDSA-JWT alg-confusion + body coverage gap** — the JWT path signs its claims,
   **not the POST body**; require a `digest` claim bound to the RFC 9530 body digest,
   pin `alg:EdDSA`+`crv:Ed25519`, reject `none`/`HS*`. **Consider dropping the JWT
   alternative** to reduce surface (OQ-006 / CON-005). *(See note below — I lean
   toward dropping it.)*
3. **keyid→authz binding** underspecified across CON-005/006/007 — lookup must be
   keyid→principal→capability-set, and dispatch re-checks capability for the *actual*
   dialect.
4. **Unsigned routing-affecting headers** — every routing input (target addressing,
   idempotency-key, content-type) MUST be in the RFC 9421 covered-components set.
5. **CON-002 direct-address bypass** — condition the bypass on "from is the
   hub/selector," not "addressed to me." (Already captured in the OQ-002 resolution;
   the reviewer independently flagged it — good corroboration.)
6. **Selection determinism amplifies replay** — couple deterministic selection with
   the F1 replay cache so a replayed ask cannot deterministically re-hammer a victim.

Implementer must-nots:
- Do **not** inherit `cbcl-auth.lfe`'s plaintext `=:=` compare / missing dummy-verify
  into the REQ-002 authz registry or the webhook HMAC path — constant-time compare +
  unknown-key dummy-verify required.
- **SPEC-001/SPEC-003 (the CON-006 signed format) are not in this repo.** If the
  inherited chat wire does not already carry nonce/seq/audience, amendments A applies
  to `hub_core`'s format, not as a router-only workaround. **Confirm this first.**

---

## Effect on the plan (IMPL-012)

- `task-tier1-design-review` → **BLOCKED** (blocking findings; does not converge).
- Amendments A/B/C are **spec changes to SPEC-012** (a draft) — they should land as a
  new spec version, then the review re-runs. These are Tier-1 design decisions for
  the human security sign-off (`task-tier1-human-security-signoff`).
- Slice-1 acceptance criteria must be updated to test the **envelope** (replay,
  cross-hub, cross-room, connect-time PoP, canonical-only), not just "verify the
  payload signature."

## Open decision for the human sign-off
1. Adopt amendment A's envelope fields as written, or a variant (e.g. timestamp vs
   server connection-nonce — the reviewer suggests either; nonce gives PoP without
   clock dependence).
2. Confirm the `hub_core`/SPEC-001/SPEC-003 inherited format question above.
3. Keep or drop the EdDSA-JWT ingress alternative (non-blocking #2).

---

# Round 2 (v0.5.0 → v0.5.1)

Second fresh-context adversarial pass against the amended spec. **Verdict:
BLOCKING_FINDINGS** — but narrowed and converging.

**Finding status:** F1 **CLOSED**, F2 **PARTIAL**, F3 **PARTIAL**, F4 **CLOSED**,
F5 **PARTIAL** (honesty), F6 **CLOSED**.

Three new blocking items — all precision gaps *inside* amendment A's envelope, not
new problem classes — plus one honesty fix. All addressed in **v0.5.1**:

| Round-2 blocking | Root cause | v0.5.1 fix |
| --- | --- | --- |
| **NB1 — ambiguous concatenation** reopens cross-context replay (F2) | `DS_TAG ‖ hub_id ‖ audience ‖ …` had no field framing, so `hub_id ‖ audience` is re-splittable into a different (hub, audience) pair with identical signed bytes | **REQ-001/CON-001/ADR-006:** every envelope field **length-prefixed** (unambiguous framing); signature covers the framed envelope **in full** |
| **NB2 — `audience` not bound to payload recipient** (F2) | context check read envelope `audience` while dispatch could read payload `:to`; they can disagree | **REQ-001 (b)/CON-001:** hub **rejects** any frame where envelope `audience` ≠ payload recipient; the verified `audience` is the **sole** routing target |
| **NB3 — `conn_nonce` not required unpredictable/unique** (F3) | "server-issued" never mandated CSPRNG/uniqueness, so a predictable/reused nonce reopens connect-time impersonation | **REQ-001 (c)/(d)/CON-001:** `conn_nonce` SHALL be CSPRNG, ≥128-bit, unique, single-use, socket-bound; reject frames not bearing the live nonce |

**Honesty fix (F5 residual).** v0.5.0 claimed heartbeats "avoid double-execution";
fencing only prevents double *acceptance*. v0.5.1 restates the guarantee as
**exactly-once delivery/receipt acceptance, at-least-once side-effect execution**
for non-idempotent agents (REQ-007/ADR-007/TEST-007), recommends agent idempotency,
and adds a **bounded lease cap** against heartbeat-hold starvation (round-2 NB-2).

**Round-2 non-blocking folded in:** wire-`seq` vs signed-`seq` reconstruct-then-verify
rule made explicit (CON-001); live-`conn_nonce` rejection explicit (CON-001);
SDK default to refuse `untrusted-external` as instructions (ADR-008). Idempotency-key
/ key-rotation edge noted, accepted.

**Genuinely closed (no further action):** F4 (canonicalization) and F6 (webhook
provenance) — the provenance marker is inside the hub signature, hence unstrippable.

**Caveat reaffirmed:** the inherited CON-006 format (SPEC-001/SPEC-003) is not in
this repo; the envelope must be confirmed/extended in `hub_core` before slice-1.

---

# Round 3 (v0.5.1 → v0.5.2)

Third fresh-context adversarial pass. **Verdict: NON_BLOCKING_ONLY — design
converged.** All four round-2 items **CLOSED** by concrete normative text; **no new
blocking findings**. The reviewer was explicit this is honest convergence at the
cryptographic core, not a rubber-stamp — it fell short of "zero findings" only on
small design-text precision nits.

**Round-2 status:** NB1 CLOSED · NB2 CLOSED · NB3 CLOSED · honesty CLOSED.

Non-blocking nits — load-bearing ones folded into **v0.5.2**:

| Round-3 nit | Disposition |
| --- | --- |
| "Payload recipient" undefined for zero-/multi-recipient and `reply` frames | **Fixed (v0.5.2)** — canonical per-performative recipient defined in `CON-002`; fail-closed on absent/ambiguous; single source of truth for the audience check + routing |
| Connect-PoP nonce-consumption ordering (verify-then-consume race) | **Fixed (v0.5.2)** — `REQ-001` (d): atomic, single-socket, verify-before-consume; no admission state on failed verify |
| Lease cap is a tuning footgun (no default / no SLI) | **Fixed (v0.5.2)** — `CON-003` per-dialect configurable + conservative default; `OBS-002` cap-forced-failover counter |
| `untrusted-external` enforcement is convention-by-agent | **Hardened (v0.5.2)** — `ADR-008`: SDK refusal default declared load-bearing, non-trivial to disable; residual accepted |
| EdDSA-JWT ingress remains optional surface | **Deferred to human sign-off** (`OQ-006`) — defences are specified; drop-or-keep is a surface-reduction call |

**Genuinely closed across all rounds:** F1, F2, F3, F4, F5, F6 + R2-NB1/2/3.

**Outstanding gate items are by design, not review findings:**
1. Human Tier-1 security/crypto sign-off (`task-tier1-human-security-signoff`).
2. `OQ-001` enrolment decision (two-phase direction proposed).
3. `hub_core` / `SPEC-001-cbcl-chat-core#CON-006` inherited-format confirmation —
   the envelope must live in the shared signed format, not a router-only patch.
   This is a **slice-1 prerequisite** (a confirmation/extension task, not an
   unsolved design question), to verify before writing slice-1.
4. Optional EdDSA-JWT ingress surface (`OQ-006`).

`task-tier1-design-review` → **converged (no blocking findings)**; completed in
IMPL-012. Slice-1 now gates only on the human security sign-off (and the
slice-1-prerequisite inherited-format confirmation).

---

# Slice-1 CODE review (implementation)

Fresh-context adversarial review of the slice-1 *implementation* (codec, envelope,
verify policy, recipient, hello/PoP, authz, cowboy handler, rebar.config override).
**Verdict: NON_BLOCKING_ONLY — no blocking correctness/security bug.** The crypto
core is correct vs v0.5.2: envelope framing length-prefixed (no re-split),
exact-length decode, check order (recipient fail-closed → strict seq → reconstruct
from trusted ctx → verify), `last_seq` advances only on success, no-TOCTOU hello
PoP, fail-closed authz with enrolled-key match, no remaining unsigned/bearer path.

Non-blocking items — disposition:

| # | Finding | Disposition |
| --- | --- | --- |
| 2 | a recipient-less `reply` failed closed → would drop legit agent replies | **Fixed** — recipient-less terminals resolve to the substrate (hub-correlated), `cbcl-frame-recipient:simple-recipient`; tests added |
| 5 | `base64:decode` leniency at hello | **Fixed** — strict mode in `cbcl-hello:decode-key` |
| 6 | replay-cache vs `last_seq` unclear | **Documented** — monotonic `last_seq` *is* the bounded replay cache on in-order WS (comment in `cbcl-frame-verify`) |
| 3,4 | no verifier-level re-split / sole-routing-target tests | **Covered indirectly** (codec no-resplit proof + real-crypto cross-hub test); no contrived test added |
| 7 | enacl override flags | **No action** — build-only; Linux/CI entries verbatim, unchanged |
| — | `cbcl-authz` pubkey compare not constant-time | **Accepted** — pubkeys are non-secret; flagged for the **webhook HMAC slice** (must use constant-time there) |

**Tracked slice-2 prerequisite (HARD):** `cbcl-dispatcher:inject-thread` still
mutates producer bytes (the ADR-006(e) anti-pattern). Harmless today (outbound
dispatch frames aren't hub-signed yet) but becomes **blocking** the moment hub→agent
frames are signed in the dispatch slice. Slice-2 MUST replace it with hub-side
lease-state correlation + minting a fresh canonical re-addressed frame.

`task-slice-1-review` → **NON_BLOCKING_ONLY**, cheap items fixed; completed.

---

# Slice-2 CODE review (dispatch + exactly-once)

Fresh-context adversarial review of slice-2 (cbcl-readdress, cbcl-lease, the
dispatcher's selection/redispatch/sweep/fencing, authz-at-advertise).
**Verdict: BLOCKING_FINDINGS (3)** — all now fixed:

| # | Finding | Fix |
| --- | --- | --- |
| **B1** | Lenient fence fallback was a real exactly-once hole — an agent omitting `:fence` bypassed stale-fence rejection (reproduced) | clear-inflight-for now routes through the tested `cbcl-lease:accept?`; fence is **mandatory** (no leniency). Test: fence-omitting terminal rejected. (commit a405b79) |
| **B2** | No dispatch-time authz re-check (CON-006) — a grant revoked after connect kept routing | `cbcl-authz:revoked?/2` re-checked in record-and-send + do-redispatch → no-handler. Test: revoke-after-connect → no-handler. (commit 0ecc6c9) |
| **B3** | No lease heartbeat — slow-but-alive agents redispatched; TEST-007 heartbeat case absent | `cbcl-dispatcher:heartbeat/1` refreshes the lease ts (bounded by lease_max_lifetime_ms); created-ts added to the row; agent heartbeat wired. Test: heartbeat keeps lease (no failover). (commit 866e37c) |

Non-blocking dispositions:
- **NB1** (cbcl-lease was dead code; clear-inflight-for diverged) — **FIXED** with B1 (now routes through `cbcl-lease:accept?`).
- **NB2** (a forged terminal echoing a victim's receipt pollutes the victim's
  receipt log — `handle-terminal` appends to storage before the lease guard) —
  **TRACKED**: audit-integrity issue, not a lease-state mutation (the guard
  correctly rejects the lease change). Fix later by gating the storage append on
  the dispatcher's acceptance.
- **NB3** (`capacity-exceeded` ingress mapping is now dead) — **TRACKED** (minor).
- **NB4** (`render-content` 'undefined clause dead for parsed messages) — minor.
- **NB5** (missing negatives) — fence-omit, revocation, and heartbeat tests added.

Reviewer NOTES confirmed solid: canonical re-minting (no structure injection,
producer can't spoof :thread/:fence), ETS ownership/concurrency, inflight
accounting across redispatch (incl. old==new), no unbounded lease growth.

**Confirmation re-review: NON_BLOCKING_ONLY** — B1/B2/B3 all **CLOSED**, no new
blocking. Verified: no fence leniency survives anywhere; `revoked?` consulted on
both dispatch + redispatch; heartbeat refreshes ts bounded by created-ts (cap
enforced from original dispatch, race-safe in the gen_server); 9-element lease
row consistent across all readers. Two new non-blocking items (tracked):
- **NB-a**: a revoked-but-still-registered agent isn't re-selected among other
  capable agents → returns no-handler (fails closed; availability gap). Fix:
  re-select excluding the revoked agent, or drop it from the routing registry at
  revocation.
- **NB-b**: the dispatch-time `revoked?` re-check fails **open** if the
  auth-shell-registry/ETS is down (`cbcl-authz:lookup` catch → not_found →
  not-revoked). Acceptable given registry liveness; worth an explicit SLI.
Plus NB2 (forged-terminal receipt-log pollution) still tracked.

`task-slice-2-adversarial-review` → **converged (NON_BLOCKING_ONLY)**; completed.
Slice-2 (dispatch-by-addressing + hard exactly-once) is DONE.

---

# Slice-3 (signed HTTP producer ingress) — coverage + tracked items

REQ-006/CON-005 implemented: RFC 9421 Ed25519 HTTP Message Signatures
(`cbcl-http-sig`), single-use nonce replay defence (`cbcl-nonce-store`),
`Idempotency-Key`→(keyid,content-digest) binding, RFC 9457 Problem Details,
RFC 6585 429 + RateLimit headers, OBS-004 rejection metrics. EdDSA-JWT
alternative **deferred** for V1 (surface reduction; see gate-decisions).

**TEST-006 coverage (component-level, ~15 tests):**
- accept a genuine signed request → `cbcl-http-sig` verify/authenticate-request;
- reject unsigned/forged/tampered-body/expired/wrong-key/missing-body-coverage →
  verify negatives; reject replay → `cbcl-nonce-store` claim/replay;
- idempotency bound to (keyid, content-digest) → `idempotency-token`;
- 429 + RateLimit headers → `ratelimit-headers`; Problem Details shape; OBS-004.

**Tracked integration debt (not unit-testable in eunit):**
- The cowboy HTTP-transport e2e (a real signed POST through `cbcl-ingress-handler`
  → verify → dispatch → 202 receipt). The pure verification + dispatch pieces are
  each tested; the cowboy glue (read_body/header/reply) needs a handler test
  harness or a live request.
- `scripts/demo.sh` still uses bearer auth and is therefore **broken by slice-3**
  (intended: bearer is removed, REQ-006/REQ-009). The e2e smoke + any HTTP
  producer client must adopt an RFC 9421 Ed25519 signing client. Tracked.

`task-slice-3-tests` → component coverage complete; HTTP-transport e2e tracked.

---

# Final Tier-1 INTEGRATION review (whole SPEC-012)

Fresh-context integration-level review across all slices. **Verdict: BLOCKING (1)**
— a cross-cutting gap the narrow per-slice reviews missed:

| Finding | Disposition |
| --- | --- |
| **B1** — the HTTP ingress authenticated the producer (signature vs enrolled key) but never **authorized** it; any enrolled (even revoked) key could submit asks in any dialect. Identity≠authorization enforced on the WS wire but not the public door. | **FIXED** — `cbcl-authz:authorize-id/2` + `active?/1`; ingress `authorize-producer` between verify and dispatch → 403 forbidden for unenrolled/revoked/not-capable. Registry-backed test. (commit 3d1965b) |

Non-blocking:
- **NB1** — idempotent resubmission (REQ-006) not implemented: the bound token is
  computed then dropped by `submit` (`_idem`); a genuine retry (new nonce, same
  Idempotency-Key) creates a second receipt/lease/dispatch. **Honestly unmet** —
  routed to SPEC-011 (deferred); TEST-006's idempotency line is *not* satisfied,
  the API param is a no-op. Tracked, explicit.
- **NB2** — ingress `read_body` had no `{more,...}` clause (oversized body → bare
  500). **FIXED** — `ingress_max_bytes` (1 MiB) cap + 413 Problem Details.
- **NB3** — `cbcl-webhook` is a tested library with **no HTTP door / no caller**;
  the door + channel fan are cross-repo (hub_core/chat). REQ-010 not dischargeable
  here. Tracked. (Safe side effect: no untrusted-external frame can reach the
  dispatcher in this repo.)
- **NB4** — the connect bootstrap nonce frame is unsigned; TLS 1.3 (REQ-001) is
  the mitigation — enforce in deployment config. Noted.

Verified coherent (reviewer NOTES): audience consistency verify↔mint; identity
model across wire/ingress/webhook resolves to one registry; exactly-once lease
machinery; gen_server robustness + ETS ownership; crypto_core purity.

`task-final-tier1-adversarial-review` → **CONVERGED (re-confirmed)**. B1 closed;
no new blocking; the single ingress path can't bypass authz; revoked producers
refused; no authz/dispatch dialect divergence. Two cosmetic/V1-scope non-blockers
noted (meta-teach capability gating is a future spec item; 403 detail collapses
unenrolled/revoked). Completed.

---

# SPEC-012 in-repo implementation: COMPLETE

Slices 0–4 implemented, tested, and adversarially reviewed to convergence across
7 review rounds (design ×3, slice-1, slice-2 + re-confirm, final + re-confirm).
293 tests green natively. Remaining work is cross-repo and gated: slice-5
(hub_core extraction) and slice-6 (hark one-transport), plus the tracked
integration debt (idempotent dedup → SPEC-011; cowboy HTTP e2e + demo.sh signing
client; webhook HTTP door + channel fan in hub_core/chat; the inherited
SPEC-001/SPEC-003 CON-006 envelope-format confirmation).
