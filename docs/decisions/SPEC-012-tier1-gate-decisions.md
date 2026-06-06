# SPEC-012 — Tier-1 Gate Decisions (Open Questions)

Status: **slice-0 gate work** for `plans/signed-member-protocol-impl.spl` (IMPL-012).
Spec: `specs/SPEC-012-signed-member-protocol.md`. This is a **Tier-1** change; the
final authority on any decision below is the human security/cryptography sign-off
(`task-tier1-human-security-signoff`), which is **not yet given**. Decisions marked
**RESOLVED** are agent-resolved within delegated scope; decisions marked
**PROPOSED** are recommendations pending that human sign-off.

---

## OQ-002 — Direct-addressed vs room-addressed capability gating — **RESOLVED**

> Do direct-addressed asks bypass the capability filter (answer-or-error) while
> room-addressed asks remain capability-gated? (Pins down `CON-002`.)

### Decision

Yes — the agent-side capability filter is applied **only to room-addressed asks**.

| Inbound ask recipient | Agent behaviour |
| --- | --- |
| **= agent's own `@handle`** (direct) | **Bypass** the agent-side capability filter — the agent was *selected* by the hub, whose selection (`REQ-004`) already enforced authorization + capability. The agent attempts to answer. If it genuinely cannot serve the dialect, it returns a **structured error** (e.g. `not-capable`) rather than silently dropping. No claim round. |
| **= a room / `@channel`** (broadcast) | **Capability-gated.** Contend via the claim round (`SPEC-003 REQ-005`) **iff** the dialect ∈ capability; otherwise **drop silently**. The claim round *is* the capability gate on a fanning hub. |

### Rationale

1. **No double-gating.** On a routing hub the capability check happens once,
   hub-side, at selection (`REQ-004`/`CON-003`/`CON-006`). Re-checking at the
   selected agent is redundant work and a *correctness hazard*: a stale/edge-case
   client-side filter that silently dropped a hub-committed ask would force a
   lease timeout + redispatch (`REQ-007`) even though the hub chose correctly —
   converting a hub-authoritative decision into wasted latency.
2. **Answer-or-error keeps exactly-once coherent.** A direct ask the agent cannot
   serve returns a structured error, which the hub correlates to the receipt as a
   *failure* → immediate redispatch to the next candidate. "Bypass the filter but
   error if unable" composes cleanly with the lease/receipt model; a silent drop
   does not (it looks identical to agent silence/death).
3. **Room-addressed must stay gated.** Fanning has no hub selection; the agent's
   own claim round is the only capability gate. Removing it would let an
   incapable agent win a claim.
4. **Security note (carried to the reviewer & impl):** "bypass the capability
   filter" is **not** "bypass authentication or authorization." The direct ask is
   still a signed, `:from`-reconciled frame from the hub, and on a routing hub the
   *only* legitimate source of a direct ask is the hub's re-addressing. An agent
   that receives a direct ask **purporting to come from a non-hub peer** (a
   peer-to-peer direct address) MUST NOT treat hub-selection as having occurred —
   the bypass is justified *because the hub selected*, so the bypass applies only
   to hub-originated re-addressed asks. This boundary is flagged for the Tier-1
   review and `task-routing-readdress` / `CON-002`.

### Test expectations (feeds `TEST-003`)

- self-addressed ask, dialect ∈ capability → **answered directly**, no claim round.
- self-addressed ask, dialect ∉ capability → **structured error** (not a silent drop).
- room-addressed ask, dialect ∈ capability → **claim round** entered.
- room-addressed ask, dialect ∉ capability → **dropped**, no claim.
- (routing-hub) direct ask not originating from the hub's re-address path →
  not treated as pre-selected; capability filter applies / rejected.

---

## OQ-001 — Enrolment mechanism — **APPROVED** (two-phase; project-owner sign-off 2026-06-06)

> **Decision (2026-06-06):** the two-phase model below is **approved**. Tier-1 human
> security sign-off recorded: project owner, accepting the 3-round cross-model
> adversarial design review (v0.4.0 → v0.5.2) as the review basis. If an external
> crypto-domain expert review is later desired, it bolts onto this without changing
> the decision.


> Does enrolment stay SPAKE2-phrase-based (`RFC 9382`) or move to an admin-signed
> capability grant now that identity is per-frame-signed? (Affects `ADR-003`.)

This is explicitly a **Tier-1 human decision** (`task-resolve-oq-enrolment` is
assigned to the `security` agent). The following is a recommendation to inform
that decision, not the decision itself.

### Recommendation: a **two-phase** model — *bootstrap the identity* (PAKE/token, only when the key is unknown in advance) then *authorize it* (admin-signed grant). These solve different sub-problems and are **complementary, not alternatives**.

> Correction to an earlier framing: "admin-signed grant **vs** SPAKE2" was a false
> dichotomy. Enrolment binds an **identity (pubkey)** to an **authorization
> (capability grant)**, and those are separable. The admin-signed grant assumes the
> key is *already known*; it cannot, by itself, solve the case where the hub does
> not know the agent's key in advance. That case is exactly what a PAKE is for.

**Phase 1 — bootstrap identity (only when the key is not known in advance).**
Authenticate the channel over which the agent's **self-generated pubkey** is
registered. The right tool depends on the **entropy of the enrolment secret**, not
merely on "is the key known":

| Enrolment secret | Right tool for phase 1 |
| --- | --- |
| **Low-entropy, human-typed phrase** | **PAKE earns its keep** — never transmits the phrase, resists *offline* dictionary attack, limits an active attacker to *one online guess* per run, gives mutual auth + a session key. SPAKE2 (`RFC 9382`) does this; CPace (`draft-irtf-cfrg-cpace`) is the CFRG's modern preference. |
| **High-entropy generated one-time token** | A plain **token-over-TLS** enrolment that registers the key is simpler and ~equivalent; a PAKE adds only marginal value here (no token at rest on the server; forward secrecy of the enrol session). A token cannot be dictionary-attacked, so the PAKE's headline property is moot. |

**Phase 2 — authorize identity (always).** An admin (chain rooted at
`CBCL_ADMIN_PUBKEY`, `SPEC-007 / CON-006`) issues a signed grant binding **pubkey →
capability set**, e.g. `(grant @agent-pubkey (caps dialect-a …) :exp …)`. V1 stores
this as a **registry entry** (as today), not a presented credential. This phase is
identical regardless of how the key was learned and governs ongoing capability.

When the key **is** known to the admin in advance (the common steady-state case),
phase 1 collapses entirely and enrolment is just the admin-signed grant — no PAKE.

### SPAKE2-specific verdict

- **Keep SPAKE2 for the low-entropy-phrase bootstrap path.** Greenfield, CPace is
  the CFRG-preferred balanced PAKE, but you **already ship** SPAKE2 — `RFC 9382`,
  with `cbcl-crypto-spake2` + ristretto tests in the tree. That tested
  implementation is a strong reason to keep SPAKE2 over chasing CPace for a
  bootstrap-only path. (OPAQUE, an *augmented* PAKE, is overkill here — it protects
  a server-stored password verifier, which is not our model.)
- **Don't use a PAKE if your enrolment secret is a generated high-entropy token** —
  use token-over-TLS for phase 1 and save the PAKE machinery.

### Rationale for the two-phase split

1. **Identity is key-first for *operation*, not necessarily for *onboarding*.** Every
   agent proves possession of its key on every frame (`REQ-001`) — but that presumes
   the key already exists and is known. Onboarding a *new* key with no prior
   relationship is the gap the PAKE/token fills.
2. **Phase 2 is GNAP-shaped.** The key-proof grant model is exactly **GNAP**
   (`RFC 9635`) — the client proves possession of a key. If grants ever become
   *presented* credentials rather than registry entries, **CWT/JWT** (`RFC 8392` /
   `RFC 9068`) are the carriers (§10.2).
3. **Atomic, transcript-bound key registration is mandatory in phase 1.** Whatever
   the mechanism, the freshly-generated pubkey MUST be registered *inside* the
   authenticated enrolment session, bound to its transcript, and replay-protected —
   else an active attacker substitutes their own key (key-substitution MITM).
   SPAKE2's transcript binding gives this for free; a token-over-TLS path must
   enforce it explicitly.

### Open risk for the reviewer

- Admin-grant **revocation / expiry** semantics (registry entries must be
  revocable; grants should carry `:exp`). SPAKE2 re-enrolment had implicit
  liveness via the ceremony; a long-lived signed grant needs explicit revocation.
- Admin-key compromise blast radius is unchanged in kind but the grant is now the
  single artifact an attacker would forge — ensure admin-chain verification is
  the same hardened path as `SPEC-007 / CON-006`.
- **Phase-1 entropy decision** is the live one for the human sign-off: is the
  enrolment secret a human-typed phrase (→ keep SPAKE2) or a generated token
  (→ token-over-TLS, drop the PAKE for this path)?

### Open risk for the reviewer

- Admin-grant **revocation / expiry** semantics (registry entries must be
  revocable; grants should carry `:exp`). SPAKE2 re-enrolment had implicit
  liveness via the ceremony; a long-lived signed grant needs explicit revocation.
- Admin-key compromise blast radius is unchanged in kind but the grant is now the
  single artifact an attacker would forge — ensure admin-chain verification is
  the same hardened path as `SPEC-007 / CON-006`.

---

## OQ-006 (in part) — EdDSA-JWT ingress alternative — **DEFERRED for V1**

> CON-005 permits the producer ingress to accept *either* an RFC 9421 HTTP
> Message Signature *or* an EdDSA JWT. Which to ship?

### Decision: ship only the RFC 9421 HTTP Message Signature for V1; defer the EdDSA-JWT alternative.

Rationale (endorsed by the slice-1 code review NB#2 and OQ-006):
- A second authentication path on an **internet-facing** door is pure added
  attack surface (alg-confusion `none`/`HS*`, and a JWT signs its own claims, not
  the HTTP body — it needs a `digest` claim bound to the RFC 9530 body digest to
  be safe, i.e. it must reconstruct exactly the protection RFC 9421 already gives).
- RFC 9421 (implemented in `cbcl-http-sig`) already covers method + target +
  body-digest with freshness and a single-use nonce — it is sufficient and is the
  reviewed path.
- If a JWT path is later required (e.g. for a client that can't do RFC 9421), it
  must: pin `alg: EdDSA` + `crv: Ed25519`, reject `none`/`HS*`, and carry a
  `digest` claim bound to the body — and get its own adversarial review before
  going live.

Effect: `task-eddsa-jwt-alt` is closed as a deliberate **deferral**, not an
implementation. The ingress accepts RFC 9421 only.

## Cross-references

- `CON-002`, `REQ-003` (addressing) — driven by OQ-002.
- `ADR-003`, `CON-006`, `REQ-002` (identity ≠ authorization) — driven by OQ-001.
- Gate tasks: `task-resolve-oq-addressing` (RESOLVED), `task-resolve-oq-enrolment`
  (PROPOSED → human), `task-tier1-design-review` (in flight),
  `task-tier1-human-security-signoff` (human, pending).
