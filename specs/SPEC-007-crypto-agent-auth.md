---
id: SPEC-007
title: Cryptographic Agent Auth System
status: draft
version: 0.1.0
audience: security, architecture, protocol, router-operators
created: 2026-04-24
source-protocol: ../../handbook/engineering/usdd-agent-protocol.md
related:
  - ./SPEC-006-cbcl-sdk-architecture.md
  - ../plans/crypto-agent-auth.spl
license: CC BY 4.0
---

# SPEC-007: Cryptographic Agent Auth System

## Information Table

| Field | Value |
| --- | --- |
| Document ID | SPEC-007 |
| Title | Cryptographic Agent Auth System |
| Status | draft |
| Version | 0.1.0 |
| Date | 2026-04-24 |
| Owners | Anuna Research |
| Primary audience | Security engineers, router implementers, agent SDK authors |
| Coordination plan | `../plans/crypto-agent-auth.spl` |
| Source protocol | `../../handbook/engineering/usdd-agent-protocol.md` |
| AI Trust tier | Tier 1 — cryptography + authentication core; cross-model adversarial review required |

---

## Architecture Diagrams

Three diagrams cover the system at different levels of detail. Source `.mmd` files are in `docs/diagrams/`; rendered SVGs are alongside them.

### Admin Bootstrap and Capability Chain

How the router gets its first admin from `CBCL_ADMIN_PUBKEY`, and how admins can enroll further admins and agents.

![Admin bootstrap and capability chain](../docs/diagrams/crypto-auth-admin-bootstrap.svg)

### Enrollment Flow

How a new agent gets its Ed25519 public key registered using a 3-word SPAKE2 phrase.

![Enrollment flow](../docs/diagrams/crypto-auth-enrollment.svg)

### Auth Challenge-Response Flow

How an enrolled agent authenticates on each connection using its private key.

![Auth challenge-response](../docs/diagrams/crypto-auth-challenge.svg)

### Component Architecture (Purity Boundary)

The split between the deterministic pure core (crypto primitives) and the effectful shell (I/O, network, storage). Dependencies point inward only: shell → core.

![Component architecture](../docs/diagrams/crypto-auth-components.svg)

---

## 1. Purpose

This specification defines how agents in the CBCL ecosystem establish and prove their identity.

Every agent holds a permanent **Ed25519 keypair**. That keypair is the sole basis for ongoing authentication. The challenge of bootstrapping — of getting a freshly generated public key registered with the router — is handled by a one-time **SPAKE2 enrollment handshake** whose shared secret is delivered out-of-band as a **BIP39 mnemonic phrase**.

Once enrollment completes, the mnemonic is consumed and discarded. Subsequent authentication uses Ed25519 signatures only.

The design is motivated by three properties:

1. **No long-term shared secrets.** After enrollment the router never again needs to know anything secret about an agent. Authentication is asymmetric.
2. **Human-transcribable enrollment tokens.** Admins share 3-word enrollment phrases (drawn from the BIP39 English wordlist) that humans can copy faithfully. Hex strings and base64 are not options.
3. **Forward secrecy of the enrollment session.** The SPAKE2 session key K is ephemeral and is discarded after enrollment. A later compromise of the mnemonic store (which holds only HMAC identities of consumed phrases, not the phrases themselves) cannot recover session keys from past enrollments. Ed25519 private keys are never transmitted over the wire.

---

## 2. Principals and Scope

Three principals participate in this system:

| Principal | Description |
| --- | --- |
| **Admin** | A human operator (or automated provisioning system) who controls the router's agent registry. Issues enrollment mnemonics, manages revocation. |
| **Agent** | A software process that holds an Ed25519 keypair and seeks access to the router. Completes enrollment, then signs auth challenges. |
| **Verifier** | The router component that validates agent identity on each request. Consults the registry; issues and checks Ed25519 challenges. |

---

## 3. User Profiles

### 3.1 Admin

```
Role:           Router operator or automated provisioning service
Goals:          Register new agents quickly; revoke compromised agents promptly;
                audit all enrollment and revocation events
Constraints:    Cannot transmit secrets over the router itself (chicken-and-egg);
                delivery channel is out-of-band (Signal, email, in-person)
Daily workflow: 1. Receive agent-operator request with agent_id and desired capabilities
                2. Generate a BIP39 mnemonic and associate it with the agent_id
                3. Transmit the mnemonic securely to the agent operator
                4. Confirm enrollment success by querying the registry
                5. Periodically audit the registry for stale or suspicious entries
```

**Happy Path — Admin Enrolls a New Agent**

```
Preconditions:  Admin has router registry write access; no prior entry for agent_id
Steps:
1. Admin calls issue_mnemonic(agent_id, ttl=1h)
   → System generates 33 bits of entropy, encodes as 3-word BIP39-wordlist phrase,
     stores HMAC of phrase in pending-enrollment table with expiry; returns phrase to admin.
2. Admin transmits mnemonic to agent operator via secure out-of-band channel.
3. Admin waits; agent operator signals readiness.
4. [Agent completes enrollment — see Agent happy path]
5. Admin queries registry.lookup(agent_id) → returns enrolled public key + timestamp.
Postconditions: agent_id present in registry; mnemonic marked consumed; audit log entry written.
Failure modes:  mnemonic expires before agent completes enrollment (admin reissues);
                agent_id already enrolled (admin must revoke first);
                out-of-band delivery fails (admin reissues a new mnemonic).
```

### 3.2 Agent

```
Role:           Software process (LFE, Python, Rust, etc.) connecting to the CBCL router
Goals:          Complete enrollment exactly once; authenticate on every subsequent request
                without human interaction; rotate keys when required
Constraints:    Holds private key in secure local storage; has no prior shared secret with router;
                receives mnemonic from admin via out-of-band channel
Daily workflow: 1. Generate Ed25519 keypair on first start (or load from secure storage)
                2. Receive mnemonic from operator
                3. Execute SPAKE2 enrollment handshake with router
                4. Discard mnemonic after successful enrollment
                5. Authenticate each request by signing the router's challenge
```

**Happy Path — Agent Enrolls**

```
Preconditions:  Agent has generated keypair; admin has issued mnemonic for this agent_id
Steps:
1. Agent calls enroll(agent_id, mnemonic, ed25519_public_key):
   a. Derives password P from phrase (concatenated 11-bit word indices, zero-padded to 5 bytes)
   b. Initiates SPAKE2 with P; sends SPAKE2_msg_A to router
   c. Receives SPAKE2_msg_B from router
   d. Derives session key K; computes and sends MAC_A = HMAC-SHA256(K, "agent" ‖ A ‖ B)
   e. Receives and verifies MAC_B = HMAC-SHA256(K, "router" ‖ A ‖ B) — confirms router knew P
   f. Sends EnrollmentPayload = Encrypt(K, {agent_id, ed25519_public_key, timestamp})
   g. Receives EnrollmentAck = Encrypt(K, {agent_id, enrolled_at, router_public_key})
2. Agent discards mnemonic from memory.
3. Agent stores ed25519_private_key in secure local storage.
Postconditions: Public key registered in router registry; mnemonic consumed.
Failure modes:  MAC_B verification fails — mnemonic wrong or MITM (abort; do not proceed);
                mnemonic expired (request re-issue from admin);
                agent_id collision (admin must resolve).
```

**Happy Path — Agent Authenticates**

```
Preconditions:  Agent enrolled; private key in secure local storage
Steps:
1. Agent requests a challenge: GET /auth/v1/challenge?agent_id=<id>
   → Router returns {challenge_id, nonce: 32-byte random, expires_at}
2. Agent signs: signature = Ed25519.sign(private_key, nonce ‖ timestamp ‖ agent_id)
3. Agent posts: POST /auth/v1/verify {agent_id, challenge_id, timestamp, signature}
   → Router looks up public key, verifies signature, checks timestamp freshness (±30s)
   → Router marks challenge consumed; returns {session_token, expires_at}
4. Agent attaches session_token to subsequent requests.
Postconditions: Session token valid for TTL; challenge consumed.
Failure modes:  Signature invalid (wrong key, data tampered); timestamp stale (retry with fresh challenge);
                challenge already consumed (request new challenge); agent revoked (enrollment required).
```

### 3.3 Verifier (Router)

```
Role:           The cbcl-lfe-router component responsible for access control
Goals:          Verify agent identity on every request in ≤ 5ms (p99);
                reject all forged, replayed, or stale credentials;
                expose audit events for every auth decision
Constraints:    Must validate without network calls (local key lookup only);
                must handle concurrent auth requests without serialising
Daily workflow: For every inbound WebSocket connect or authenticated HTTP request:
                1. Extract agent_id and session_token (or initiate challenge flow)
                2. Verify session token signature against registry public key
                3. Check token not revoked and not expired
                4. Log auth decision (success or failure) to audit log
                5. Admit or reject the connection
```

---

## 4. Functional Requirements

### REQ-001: Ed25519 Keypair Generation

The system SHALL provide a key-generation function that produces a cryptographically valid Ed25519 keypair (32-byte private scalar, 32-byte compressed public key point on Curve25519 in Edwards form) using a CSPRNG seeded from the operating-system entropy source, within 10 ms on reference hardware, for the Agent principal, with the guarantee that the private key never leaves the Agent process boundary.

```
Trace:
- TEST-001 (property: all generated public keys are valid curve points)
- TEST-002 (property: no two invocations produce the same keypair)
- CON-001 (KeyStore interface)
- OBS-001 (key generation event logged)
```

### REQ-002: BIP39 Mnemonic Generation

The system SHALL generate enrollment phrases as 3-word sequences drawn uniformly at random from the BIP39 English wordlist (2048 words), encoding ~33 bits of entropy, within 5 ms, for the Admin principal, with the guarantee that no two issued phrases for the same agent_id are identical. Note: 3-word phrases are not standard BIP39 (which requires ≥ 12 words); only the wordlist is reused. Error detection is provided by the SPAKE2 MAC — a mistyped word causes handshake failure rather than silent mismatch.

```
Trace:
- TEST-003 (roundtrip: entropy → mnemonic → entropy is identity)
- TEST-004 (property: every word in generated phrase is in BIP39 English wordlist)
- CON-002 (MnemonicStore interface)
- OBS-002 (mnemonic issuance logged without the mnemonic value)
```

### REQ-003: Mnemonic One-Time-Use Enforcement

The system SHALL enforce that each enrollment mnemonic is consumed by at most one successful SPAKE2 handshake: the mnemonic SHALL be marked consumed atomically on first successful MAC verification, before the EnrollmentPayload is accepted, such that a second handshake attempt with the same mnemonic always fails with error `MNEMONIC_CONSUMED`.

```
Trace:
- TEST-006 (second use of same mnemonic returns MNEMONIC_CONSUMED)
- TEST-007 (concurrent enrollment attempts: exactly one succeeds)
- CON-002 (MnemonicStore.consume is atomic)
- OBS-002 (consumption event logged)
```

### REQ-004: Mnemonic Expiry

The system SHALL expire unused enrollment phrases after a configurable TTL (default: 1 hour, minimum: 15 minutes, maximum: 24 hours). An expired mnemonic SHALL return error `MNEMONIC_EXPIRED` and SHALL NOT be usable for enrollment regardless of SPAKE2 outcome.

```
Trace:
- TEST-008 (expired mnemonic returns MNEMONIC_EXPIRED before SPAKE2 begins)
- CON-002 (MnemonicStore.validate checks expiry)
- OBS-002 (expiry event logged)
```

### REQ-005: SPAKE2 Enrollment Handshake

The system SHALL implement SPAKE2 per **RFC 9382** with the group Ristretto255. The SPAKE2 password scalar `w` SHALL be derived from the enrollment phrase as:

```
w_bytes = HKDF-SHA256(ikm=word_index_bytes,
                      salt="CBCL-enrollment-v1",
                      info="cbcl-spake2-password-v1",
                      len=64)
w       = int.from_bytes(w_bytes, "little") mod L
```

where `word_index_bytes` is the 5-byte word-index encoding (3 × 11 bits, zero-padded) and `L = 2^252 + 27742317777372353535851937790883648493` is the Ristretto255 group order. Reducing a 64-byte HKDF output modulo L yields an unbiased scalar (bias < 2^−128). No memory-hard function (scrypt/argon2) is applied: phrases are one-time, consumed atomically (REQ-003), and online dictionary attack is bounded by the rate limits in NFR-005.

The protocol identifier `idB` SHALL be of the form `"cbcl-router:" ‖ deployment_id`, where `deployment_id` is a configured non-empty UTF-8 string unique to a router deployment (e.g., `"prod-us-east"`, `"staging"`). This binds each phrase to a specific deployment so a phrase issued for one cluster is not redeemable at another. Deployments SHALL set a distinct `deployment_id`; a literal `"cbcl-router:default"` MAY be used only for single-deployment test installations.

The transcript SHALL follow the RFC 9382 length-prefixed concatenation (`lv_cat`), where each variable-length element is prefixed by its length as an 8-byte little-endian unsigned integer:

```
lv(x)      = le64(len(x)) ‖ x
transcript = SHA256(
               lv(idA) ‖ lv(idB) ‖ lv(msg_A) ‖ lv(msg_B) ‖ lv(K_spake2) ‖ lv(w_bytes)
             )
  where idA = agent_id (UTF-8), idB = "cbcl-router:" ‖ deployment_id
K          = HKDF-SHA256(ikm=transcript, salt="", info="cbcl-session-key-v1", len=32)
MAC_A      = HMAC-SHA256(K, "cbcl-agent-confirm"  ‖ transcript)
MAC_B      = HMAC-SHA256(K, "cbcl-router-confirm" ‖ transcript)
```

MAC comparisons SHALL use a constant-time equality function. The session key K is ephemeral and MUST NOT be stored after the handshake. The system SHALL ensure:
- A passive observer of all SPAKE2 messages cannot recover the password.
- An active MITM who does not know the password cannot produce a valid MAC_B.
- The transcript binds `agent_id` and `deployment_id` so cross-session and cross-deployment identity misbinding are both impossible.

```
Trace:
- TEST-009  (successful handshake produces matching session keys on both sides)
- TEST-010  (adversarial: wrong password causes MAC verification failure)
- TEST-011  (adversarial: replayed msg_A with new session produces non-matching keys)
- TEST-012  (adversarial: agent_id mismatch caught at precheck)
- TEST-013  (adversarial: agent_id substitution that passes precheck fails at transcript MAC)
- CON-003   (EnrollmentSession interface)
- OBS-003   (handshake outcome logged: success or failure reason, no keys)
```

### REQ-006: Enrollment Payload Integrity and Proof of Possession

Over the SPAKE2 session key K, the Agent SHALL transmit `EnrollmentPayload = AEAD_Encrypt(K, AAD, {agent_id, ed25519_public_key, timestamp, proof_of_possession})` where:
- AEAD scheme: ChaCha20-Poly1305
- Nonce: 12 zero bytes (safe because K is single-use ephemeral per session)
- AAD: `"cbcl-enrollment-payload-v1"`
- `proof_of_possession = Ed25519.sign(private_key, "cbcl-enrollment-pop" ‖ agent_id_bytes ‖ H(K))`

The Router SHALL respond with `EnrollmentAck = AEAD_Encrypt(K, "cbcl-enrollment-ack-v1", {agent_id, enrolled_at, router_ed25519_public_key})` using the same scheme with nonce `<<0:88, 1:8>>` (12 bytes, last byte = `0x01`; byte-aligned to minimise implementation error vs. the `<<0:96>>` payload nonce). The Router SHALL reject any payload where: decryption fails; timestamp is outside ±60 seconds of router clock; or proof_of_possession does not verify against the enrolled ed25519_public_key. The proof_of_possession requirement prevents enrollment of keys for which the enrolling party does not hold the private key.

```
Trace:
- TEST-014 (tampered ciphertext is rejected)
- TEST-015 (stale payload timestamp rejected)
- TEST-016 (PoP with attacker's own key — ADR-007 accepted risk, registration proceeds)
- TEST-017 (PoP with wrong session-key binding — rejected)
- TEST-018 (missing proof_of_possession rejected)
- CON-003 (EnrollmentSession.confirm)
- CON-004 (AgentRegistry.register preconditions)
```

### REQ-007: Public Key Registration

The system SHALL atomically register an agent's Ed25519 public key in the registry, keyed by agent_id, only after all of the following conditions are satisfied:
1. SPAKE2 MAC verification succeeded.
2. EnrollmentPayload decryption succeeded.
3. Payload timestamp is fresh.
4. Proof of possession verified against the enrolled public key.
5. No existing active entry for agent_id exists in the registry.
6. Mnemonic was not already consumed (checked again under lock).

On success, the registry SHALL record: `{agent_id, public_key, enrolled_at, enrolled_by, capabilities, status: active}`.

```
Trace:
- TEST-019 (all six conditions satisfied → registered)
- TEST-020 (condition 5 violated → AGENT_ALREADY_ENROLLED)
- TEST-021 (condition 6 violated under race → exactly one registration succeeds)
- CON-004 (AgentRegistry.register)
- OBS-003 (registration event logged)
```

### REQ-008: Ed25519 Auth Challenge

The system SHALL issue auth challenges as `{challenge_id: UUID, nonce: 32-byte CSPRNG, expires_at: now + 60s}`. Challenge IDs SHALL be globally unique. Challenges SHALL be stored server-side and bound to the issuing `agent_id` — consumed challenge records SHALL retain the bound `agent_id` for verification binding. Challenges SHALL be invalidated immediately on first use or on expiry. A challenge presented after its `expires_at` SHALL return `CHALLENGE_EXPIRED`. A challenge presented a second time SHALL return `CHALLENGE_CONSUMED`.

```
Trace:
- TEST-022 (fresh challenge is accepted exactly once)
- TEST-023 (replay of challenge_id returns CHALLENGE_CONSUMED)
- TEST-024 (expired challenge returns CHALLENGE_EXPIRED)
- TEST-025 (agent_id in POST body does not match challenge-bound agent_id → 401)
- CON-005 (ChallengeStore interface)
- OBS-004 (challenge issuance and consumption logged)
```

### REQ-009: Ed25519 Signature Verification

The system SHALL verify agent authentication by checking:
`Ed25519.verify(public_key, signature, nonce ‖ timestamp_bytes ‖ agent_id_bytes)`
where `timestamp_bytes` is the Unix timestamp as 8-byte big-endian uint64, and `agent_id_bytes` is the UTF-8 encoding of the agent_id string. The system SHALL reject signatures where the supplied timestamp differs from the verifier clock by more than 30 seconds. The system SHALL reject signatures where the agent_id in the request does not match the agent_id in the signed message.

```
Trace:
- TEST-026 (valid signature accepted)
- TEST-027 (invalid signature rejected)
- TEST-028 (past-stale timestamp rejected)
- TEST-029 (future-skew timestamp rejected — two-sided window)
- TEST-030 (agent_id in signed message ≠ bound agent_id → 401)
- TEST-031 (property: forged signatures without private key fail with probability 1 − 2^−252)
- CON-006 (ChallengeVerifier.verify_response)
```

### REQ-010: Agent Revocation

The system SHALL provide a revocation operation that transitions an agent's registry status from `active` to `revoked`, takes effect within 1 second of the revocation call, and causes all subsequent auth verifications for that agent_id to return `AGENT_REVOKED` regardless of the validity of the presented signature.

```
Trace:
- TEST-032 (revoked agent's valid signature returns AGENT_REVOKED)
- TEST-033 (revocation propagates within 1 second — measured under concurrent load)
- TEST-034 (session tokens issued before revocation are invalidated within 1 second)
- CON-004 (AgentRegistry.revoke)
- OBS-004 (revocation event logged with admin identity)
```

### REQ-010a: Session Token Registry Validation

The system SHALL validate session tokens by checking the agent's registry status on every authenticated request, not only at issuance. A token presented by a revoked agent SHALL be rejected with `AGENT_REVOKED` within the propagation window defined in NFR-008, regardless of the token's own expiry. This requirement ensures that revocation (REQ-010) and key rotation (REQ-011) take effect within their specified windows even when long-lived session tokens are in circulation.

```
Trace:
- TEST-034 (session tokens issued before revocation are rejected after revocation propagates)
- TEST-037 (session tokens issued under old key rejected within 5 seconds of rotation)
- CON-006 (session token validation must check registry on every request)
- NFR-008
```

### REQ-011: Key Rotation

The system SHALL support key rotation via a new enrollment: an admin issues a fresh mnemonic for an existing agent_id tagged as `rotation: true`. On successful enrollment, the new public key replaces the old key and the prior key is soft-deleted (retained in audit log with status `rotated`). The old key SHALL be rejected for auth within 5 seconds of rotation completion.

```
Trace:
- TEST-035 (old key rejected after rotation)
- TEST-036 (new key accepted after rotation)
- TEST-037 (session tokens issued under old key rejected within 5 seconds of rotation)
- CON-002 (MnemonicStore.issue with rotation flag)
- CON-004 (AgentRegistry.register handles rotation)
- OBS-003 (rotation event logged)
```

### REQ-012: Audit Log

The system SHALL write an append-only audit log entry for every enrollment event, auth decision, revocation, and key rotation. Each entry SHALL contain: `{event_type, agent_id, timestamp, actor, outcome, error_code_if_any}`. The audit log SHALL be durable (survives process restart) and SHALL NOT be modifiable by any agent or admin. Log entries SHALL be written before the operation response is sent to the caller.

Each log entry SHALL be HMAC-chained under a domain-separated subkey:

```
k_audit    = HKDF-SHA256(ikm=server_secret, salt="",
                         info="cbcl-audit-chain-v1", len=32)
entry_mac  = HMAC-SHA256(k_audit, prev_entry_mac ‖ entry_bytes)
```

where `prev_entry_mac` for the first entry is a fixed 32 zero bytes. Deriving `k_audit` via HKDF ensures the audit MAC key is not reused by any other component (in particular, CON-002 uses a separate `k_mnemonic` subkey derived from the same `server_secret` — see REQ-014). This provides tamper-evidence: any deletion or modification of an entry breaks the chain, detectable on the next entry's MAC verification.

```
Trace:
- TEST-044 (HMAC chain detects tampering)
- TEST-045 (audit log entry present after each event type)
- TEST-046 (process restart does not lose committed log entries)
- CON-004 (AgentRegistry.audit_log_entry)
- OBS-001, OBS-002, OBS-003, OBS-004
```

### REQ-013: Bootstrap Admin via Environment Variable

The router SHALL, on every startup, read the environment variable `CBCL_ADMIN_PUBKEY` containing a hex-encoded Ed25519 public key (64 hex characters / 32 bytes). If present, the router SHALL register or overwrite an entry in the registry with `{agent_id: "bootstrap-admin", public_key: CBCL_ADMIN_PUBKEY, capabilities: [admin], status: bootstrap}` before accepting any requests. If absent, the router SHALL refuse to start and exit with a descriptive error. The bootstrap admin entry SHALL be overwritten on every restart regardless of any prior registry state, making it irrevocable at runtime — revocation requires changing the env var and restarting.

Runtime calls to `revoke("bootstrap-admin")` SHALL be rejected with `400 BOOTSTRAP_ADMIN_IRREVOCABLE` and MUST NOT mutate any registry state. An audit log entry of type `bootstrap_admin_revoke_rejected` SHALL be written on each such attempt. Operators MUST change `CBCL_ADMIN_PUBKEY` and restart to rotate or revoke the bootstrap admin.

The bootstrap admin authenticates via the standard Ed25519 challenge-response flow (REQ-008, REQ-009); no SPAKE2 enrollment is required. An admin agent (including bootstrap-admin) SHALL be permitted to call `issue_mnemonic` with any `capabilities` value, including `[admin]`, enabling the admin capability chain: bootstrap-admin → admin-2 → ... → agent.

```
Trace:
- TEST-047 (router starts with CBCL_ADMIN_PUBKEY set → bootstrap-admin in registry)
- TEST-048 (router refuses to start without CBCL_ADMIN_PUBKEY)
- TEST-049 (bootstrap-admin re-registered on restart even if revoked in prior session)
- TEST-050 (bootstrap-admin can issue_mnemonic with capabilities=[admin])
- TEST-051 (runtime revoke("bootstrap-admin") → BOOTSTRAP_ADMIN_IRREVOCABLE)
- CON-002 (MnemonicStore.issue — capabilities parameter)
- CON-004 (AgentRegistry.register — bootstrap path)
- OBS-001 (bootstrap-admin registration logged on every startup)
```

### REQ-014: Server Secret Lifecycle and Domain Separation

The router SHALL generate a 32-byte `server_secret` from the OS CSPRNG on first initialization and persist it to a secrets-manager-backed configuration store before accepting any requests. The router SHALL NOT regenerate `server_secret` on subsequent restarts: regeneration would invalidate all pending mnemonics (their HMAC identities would no longer be verifiable) and break the audit log HMAC chain (REQ-012). The `server_secret` SHALL be distinct from `CBCL_ADMIN_PUBKEY` (which is a public key). If `server_secret` cannot be loaded from the configuration store on startup, the router SHALL refuse to start with a descriptive error.

**Domain-separated subkeys.** All uses of `server_secret` SHALL go through HKDF-SHA256 with a distinct `info` string:

```
k_mnemonic = HKDF-SHA256(ikm=server_secret, salt="",
                         info="cbcl-mnemonic-hmac-v1", len=32)
k_audit    = HKDF-SHA256(ikm=server_secret, salt="",
                         info="cbcl-audit-chain-v1",  len=32)
```

`k_mnemonic` is used by CON-002 to compute the HMAC identity of pending phrases. `k_audit` is used by REQ-012 to chain the audit log. `server_secret` itself SHALL NOT be used directly as a MAC key anywhere. Future subkeys MUST use a new versioned `info` string.

**Acceptable storage backends.** The secrets-manager-backed configuration store SHALL be one of:

- **Production:** Fly.io secrets, Kubernetes Secrets (with encryption-at-rest configured), HashiCorp Vault, AWS Secrets Manager, GCP Secret Manager, Azure Key Vault. Access MUST be scoped to the router's service principal.
- **Single-node / development:** a filesystem file with mode `0600` owned by the router user, in a directory that is NOT checked into version control and NOT included in unencrypted backups.

The router SHALL NOT accept `server_secret` from command-line arguments or from a `.env` file stored in a source repository.

**Rotation.** Rotating `server_secret` invalidates all pending mnemonics (admins must reissue after rotation) and starts a fresh audit chain. Rotation is therefore an offline maintenance operation, not a runtime control. Operators SHALL perform rotation by: (1) stopping the router, (2) writing a final audit entry of type `server_secret_rotated` under the old `k_audit` with the current `prev_entry_mac`, (3) replacing the secret, (4) restarting. Auditors verifying the chain MUST switch to the new `k_audit` at the rotation entry. No automated rotation protocol is specified in this version; future work may define one.

```
Trace:
- TEST-055 (router generates server_secret on first start and persists it)
- TEST-056 (router loads existing server_secret on restart — no regeneration)
- TEST-057 (router refuses to start if server_secret cannot be loaded)
- CON-002 (MnemonicStore uses k_mnemonic = HKDF(server_secret, ...))
- REQ-012 (audit log HMAC chain uses k_audit = HKDF(server_secret, ...))
```

### REQ-015: Router Ed25519 Keypair

The router SHALL have its own Ed25519 keypair (`router_private_key`, `router_public_key`), generated at first initialization and persisted to the same secrets-manager-backed configuration store as `server_secret` (REQ-014). The router SHALL NOT regenerate this keypair on restart. The `router_public_key` SHALL be included in every `EnrollmentAck` (REQ-006) and used to sign session tokens (REQ-010a). The public key MAY be published at `GET /auth/v1/router-pubkey` without authentication to allow agents to verify session token signatures offline.

```
Trace:
- TEST-058 (EnrollmentAck contains router_public_key)
- TEST-059 (session token signature verifiable with router_public_key)
- CON-003 (EnrollmentSession — EnrollmentAck includes router_public_key)
- CON-006 (session token signed by router_private_key)
```

### REQ-016: Capability Enforcement on Admin APIs

The router SHALL gate all registry-write APIs — `issue_mnemonic`, `revoke`, `list`, and any future such endpoint — on the authenticated caller holding the `admin` capability. The check SHALL be:

1. The caller authenticates per REQ-008 / REQ-009 and presents a session token.
2. The router validates the session token and establishes `caller_agent_id` from the `sub` claim.
3. The router performs `AgentRegistry.lookup(caller_agent_id)`; if the entry's `capabilities` set does not contain `"admin"`, the request SHALL be rejected with `403 INSUFFICIENT_CAPABILITY`.
4. Registry lookup happens on every such call (REQ-010a); a token whose subject has been revoked or had capabilities downgraded since issuance SHALL be rejected.

The bootstrap admin (REQ-013) is registered with `capabilities=[admin]` and therefore passes this check. A capability model richer than `admin`/`agent` (e.g., `enroll`, `revoke`, `read-only`) is out of scope for this spec; implementations MAY extend the set but MUST preserve the `admin`-gated-write rule for the APIs named above.

```
Trace:
- TEST-052 (admin-capability agent calls issue_mnemonic → 200)
- TEST-053 (non-admin agent calls issue_mnemonic → 403 INSUFFICIENT_CAPABILITY)
- TEST-054 (agent whose admin capability was revoked gets 403 on next call)
- CON-004 (AgentRegistry.lookup returns capabilities)
- CON-006 (admin endpoints enforce capability check)
```

### REQ-017: Agent Private Key Storage (SHOULD)

Agent SDK implementations SHOULD store the Ed25519 private key in an OS-integrated secure storage, chosen by deployment target:

- **macOS:** Keychain item with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` or stricter.
- **Linux desktop:** `libsecret` (gnome-keyring, KWallet).
- **Windows:** DPAPI-protected store (CredMan) or equivalent.
- **Server deployments:** KMS or HSM — AWS KMS, GCP KMS, Azure Key Vault, YubiHSM — with signing performed inside the boundary so the raw key never leaves.

Implementations MAY fall back to a filesystem file when none of the above is available, provided the file meets ALL of the following:

- Mode `0600` (or equivalent), owner-only read/write.
- Owned by the user account under which the agent process runs; not a shared service account.
- Located outside any directory under version control.
- Excluded from unencrypted backups and from container image snapshots.

Implementations MUST NOT store the private key in environment variables, command-line arguments, or in a config file shared with non-secret application configuration.

This requirement is SHOULD-level because the router cannot enforce agent-side storage. It is specified here so that SDK implementations share a target and deployment runbooks have a consistent acceptance criterion. Compromise of the agent's private key is outside the protocol's security guarantees (see Threat T7); this requirement reduces the probability of that compromise.

```
Trace:
- No server-side test (requirement is on agent SDKs).
- SDK conformance tests (SPEC-006) verify this per-language.
- Threat model: T7 (Ed25519 private key theft).
```

---

## 5. Non-Functional Requirements

### NFR-001: Auth Verification Latency

Ed25519 signature verification (REQ-009) SHALL complete in ≤ 5 ms at the 99th percentile under a load of 500 concurrent auth requests per second on reference hardware (single-core 3 GHz, 8 GB RAM).

```
Trace:
- TEST-060 (load test: 500 rps, p99 ≤ 5 ms)
- OBS-005 (auth_verification_duration_ms histogram)
```

### NFR-002: SPAKE2 Handshake Latency

A complete SPAKE2 enrollment handshake (3 round trips) SHALL complete in ≤ 200 ms end-to-end on a loopback network, and ≤ 800 ms on a 100 ms RTT network.

```
Trace:
- TEST-061 (handshake latency on loopback and 100 ms RTT)
- OBS-006 (enrollment_duration_ms histogram)
```

### NFR-003: Key Registry Lookup Latency

`AgentRegistry.lookup(agent_id)` SHALL return in ≤ 1 ms at the 99th percentile with a registry containing 100,000 agents.

```
Trace:
- TEST-062 (lookup latency at 100k entries, p99)
- OBS-005 (registry_lookup_duration_ms histogram)
```

### NFR-004: Mnemonic Entropy

All enrollment phrases SHALL have ≥ 33 bits of entropy sourced from the OS CSPRNG (3 words × 11 bits from a 2048-word list). No BIP39 checksum is used; the SPAKE2 MAC serves as the error-detection mechanism (a mistyped word causes MAC failure, not a silent wrong enrollment).

```
Trace:
- TEST-004 (every word in a generated phrase is present in the BIP39 English wordlist)
- TEST-005 (property: phrase index distribution passes chi-squared test at p=0.01)
```

### NFR-005: SPAKE2 Dictionary Attack Resistance

The SPAKE2 group SHALL be Ristretto255. The SPAKE2 password SHALL be derived via HKDF-SHA256 as specified in REQ-005. An online attacker SHALL be rate-limited at three levels:

1. **Per-agent-id:** ≤ 5 failed SPAKE2 attempts per `agent_id` per 10 minutes. On the 5th failure the phrase SHALL be marked `rate_limit_revoked` and SHALL NOT be usable regardless of subsequent SPAKE2 outcome. A new phrase for the same `agent_id` SHALL NOT be issuable within 15 minutes of such a revocation (cooldown).
2. **System-wide:** ≤ 100 failed SPAKE2 attempts per minute across all `agent_id`s. Exceeding this threshold triggers exponential backoff or temporary lockout of the source IP.
3. **Per-admin:** ≤ 20 successful `issue_mnemonic` calls per admin `agent_id` per hour. Exceeding this threshold returns `429 ADMIN_RATE_LIMITED` for subsequent calls in the window. This bounds the damage a compromised admin session can do before detection and bounds the pending-enrollment store from a single principal.

**Security argument (per-phrase bound).** A phrase is live for up to TTL seconds (default 3600, max 86400) and accepts at most 5 guesses before rate-limit revocation. The per-phrase probability that an attacker who does not know the phrase passes SPAKE2 MAC verification is therefore:

```
Pr[single-phrase success] ≤ 5 / 2048³ ≈ 5.8×10⁻¹⁰
```

**Security argument (cross-phrase bound, 24-hour window).** An attacker faces a sequence of independent phrases (each a fresh 33-bit secret). Because the per-admin limit caps `issue_mnemonic` at 20/hour and the 15-minute cooldown further caps reissuance per `agent_id`, the attacker sees at most `min(24 × 20, 96) = 96` phrase reissuances per day per admin. Against `2048³` possibilities per phrase:

```
Pr[any success in 24h, one admin]  ≤ 96 × 5 / 2048³ ≈ 5.6×10⁻⁸
Pr[any success in 24h, 10 admins]  ≤ 10 × 5.6×10⁻⁸   ≈ 5.6×10⁻⁷
```

**Security argument (system-wide bound).** Independent of N pending phrases, the system-wide limit caps total failed attempts at 100/min = 144,000/day. Total guess probability across the entire deployment is:

```
Pr[any success in 24h, system-wide] ≤ 144,000 / 2048³ ≈ 1.7×10⁻⁵
```

These bounds assume the attacker has harvested phrase HMAC identities for every pending phrase, which they cannot: phrases are delivered out-of-band and stored only as server-side HMACs under `k_mnemonic`.

```
Trace:
- TEST-038 (per-agent rate-limit triggers at 5 failures; phrase revoked)
- TEST-039 (cooldown: new phrase for the same agent_id cannot be issued within 15 min)
- TEST-040 (system-wide limit: 101st failure in one minute triggers source IP backoff)
- TEST-041 (per-admin limit: 21st issue_mnemonic in one hour returns ADMIN_RATE_LIMITED)
- REQ-004 (expiry also limits window)
```

### NFR-006: Challenge Nonce Entropy

Every auth challenge nonce SHALL be 32 bytes from the OS CSPRNG. The probability of nonce collision across 10^9 challenges SHALL be ≤ 10^−30 (birthday bound for 256-bit space).

```
Trace:
- TEST-042 (property: nonce collision probability negligible)
```

### NFR-007: Session Token Format and TTL

Session tokens SHALL be EdDSA JWTs (RFC 8037) signed with the router's Ed25519 private key (REQ-015). Required claims: `sub` (agent_id), `exp` (now + TTL), `jti` (UUIDv4, for revocation tracking), `iat`, `iss` ("cbcl-router"). Session tokens SHALL expire in ≤ 1 hour (configurable; minimum 5 minutes, maximum 24 hours). Expired tokens SHALL return `TOKEN_EXPIRED`. Every token validation SHALL also check the agent's registry status (REQ-010a) — a valid unexpired token for a revoked agent SHALL be rejected.

```
Trace:
- TEST-043 (expired token rejected)
```

### NFR-008: Revocation Propagation

Agent revocation (REQ-010) SHALL take effect within 1 second in a single-process deployment. In a clustered deployment, propagation to all nodes SHALL complete within 5 seconds.

```
Trace:
- TEST-033 (revocation propagation latency measured under concurrent load)
- OBS-004 (revocation_propagation_latency_ms gauge)
```

---

## 6. Architecture Decisions

### ADR-001: Ed25519 for Agent Identity Keys

**Status:** Accepted

**Context:** Agent identity requires an asymmetric scheme so the router never holds anything that could impersonate an agent. Candidates: Ed25519, ECDSA (P-256), RSA-2048.

**Decision:** Ed25519.

**Rationale:**
- Deterministic signing (RFC 8032): no per-signature random required, eliminates catastrophic k-reuse bugs that have broken ECDSA deployments (PlayStation 3, Sony rootkit).
- 32-byte keys and 64-byte signatures fit in a single UDP packet; P-256 signatures are 64 bytes but keys are 65 bytes uncompressed; RSA-2048 signatures are 256 bytes.
- Ed25519 verify is ~10× faster than RSA-2048 verify on modern hardware — critical for NFR-001.
- Well-analysed; used in TLS 1.3, SSH, WireGuard, Signal.
- Available in all major languages without low-level big-number arithmetic.

**Alternatives rejected:**
- *ECDSA P-256*: Requires per-signature entropy; historical k-reuse failures. Only advantage: wider hardware security module (HSM) support — not relevant here.
- *RSA-2048*: 256-byte signatures; 10× slower verify; larger keys. No advantage for this use case.

**Consequences:** All agent SDK implementations must use an Ed25519 library. Key material is 32 bytes of private scalar; public key is 32 bytes.

---

### ADR-002: SPAKE2 for Enrollment PAKE

**Status:** Accepted

**Context:** Enrollment requires a shared-password key exchange where the password is a BIP39 mnemonic. The exchange must be immune to passive eavesdropping and active MITM by parties who don't know the password.

**Decision:** SPAKE2 with Ristretto255 group, as specified in **RFC 9382** (published September 2023; supersedes `draft-irtf-cfrg-spake2-26`).

**Rationale:**
- SPAKE2 provides mutual authentication: both sides prove they know the password without transmitting it.
- Ristretto255 avoids cofactor edge cases that complicate Curve25519 PAKE implementations.
- Session key is ephemeral — compromising the mnemonic store after enrollment reveals no session keys.
- 6-message, 3 round-trip protocol: (1) msg_A / msg_B, (2) MAC_A / MAC_B, (3) EnrollmentPayload / EnrollmentAck. Fits cleanly over the CBCL WebSocket frame format.
- Reference implementations in BoringSSL, libsodium-adjacent libraries, and Rust `spake2` crate.

**Alternatives rejected:**
- *SPAKE2+*: The augmented variant stores a password-verifier (not the password itself) on the server, preventing server compromise from yielding the password. However, for enrollment the password is a one-time mnemonic consumed immediately — there is no "server password store" to protect. SPAKE2+ complexity is not justified.
- *SRP (RFC 5054)*: Older; requires large prime groups; less well-analysed for modern elliptic curves; no Ristretto255 variant.
- *Mnemonic as bearer token*: No forward secrecy; replay attack possible if channel is compromised; doesn't authenticate the enrollment payload.

**Consequences:** Both router and agent SDK must implement SPAKE2 with Ristretto255 and HKDF-SHA256 password derivation (see REQ-005). The raw input to HKDF is the 5-byte word-index encoding; the HKDF output (64 bytes) is the SPAKE2 password scalar input.

---

### ADR-003: Enrollment Phrase Encoding

**Status:** Accepted

**Context:** The shared secret must be deliverable by a human (email, Signal, in-person). It must encode sufficient entropy for the enrollment window. It must be easy to transcribe without error.

**Decision:** 3-word phrase drawn from the BIP39 English wordlist (2048 words), encoding ~33 bits of entropy. Delivered in the format `word1-word2-word3`.

**Rationale:**

SPAKE2 is specifically designed for low-entropy passwords. Security is provided by the protocol's resistance to offline dictionary attacks combined with server-side rate limiting — not by password entropy alone. This is the approach taken by Magic Wormhole (Brian Warner, 2016), the most prominent deployed SPAKE2 application: it uses 2 words from a 256-word list (~16 bits) with a 3-minute session window and considers it sufficient.

For our enrollment window of 1 hour with ≤ 5 attempts per 10 minutes, an attacker has 30 guesses against 2048³ ≈ 8.6×10⁹ possibilities — a success probability of ~3.5×10⁻⁹ per enrollment session. 3 words is appropriate for this window; extending to 4 words provides an additional 11 bits for negligible usability cost if the window is ever extended.

No BIP39 checksum is used (BIP39 checksums are only defined for ≥ 12 words). Error detection is provided by the SPAKE2 MAC: a mistyped word produces a wrong password, the MAC fails, and the admin simply reissues. This is the same error-handling model as Magic Wormhole.

The BIP39 English wordlist is used for the word set because:
- It is standardised, widely available in all major languages' crypto libraries
- Words are common, phonetically distinct, and unambiguous in writing
- Reusing the BIP39 wordlist avoids maintaining a custom list
- Words are prefix-unique (the first 4 characters identify a word), so truncation-tolerant comparison is possible if needed

**Wordlist version pinning.** Implementations SHALL version-pin the wordlist by SHA-256 hash of the canonical file (`english.txt` from the `bitcoin/bips` repository at the commit integrated). The hash SHALL be recorded in the implementation and verified at load time; if the loaded wordlist does not match, the implementation SHALL refuse to issue or decode phrases. This prevents silent divergence between interoperating implementations if upstream ever modifies the file, and catches accidental substitution with a non-canonical wordlist.

**Alternatives rejected:**
- *12-word BIP39 phrase (128 bits)*: More entropy than the threat model requires given SPAKE2 + rate limiting. 12 words significantly increases transcription burden and error rate with no practical security improvement.
- *Numeric PIN (6 digits, ~20 bits)*: Adequate entropy, but digits are easily confused in transmission (1/l, 0/O). No checksum. Less legible than words.
- *Hex string*: High transcription error rate (0/O, 1/l/I). No checksum. Not human-friendly.
- *Base64*: Case-sensitive; punctuation confusion.
- *Diceware*: Functionally equivalent; less ecosystem support than BIP39 wordlist.

**Reference:** Magic Wormhole — https://magic-wormhole.readthedocs.io — uses SPAKE2 with 2 words (~16 bits) in production. Our 3 words with a 1-hour window provides a larger margin.

**Consequences:** Only the BIP39 English wordlist is needed — not the full BIP39 phrase derivation spec. The word-index encoding is `<<idx1:11, idx2:11, idx3:11, 0:7>>` (5 bytes). This feeds HKDF-SHA256 (REQ-005) which produces the 64-byte SPAKE2 password input. All agent SDK languages need access to the 2048-word list and an HKDF implementation.

---

### ADR-004: One-Time Mnemonic Enforcement

**Status:** Accepted

**Context:** The mnemonic must be usable exactly once to prevent replay of the enrollment exchange.

**Decision:** The router marks a mnemonic consumed atomically in the pending-enrollment store at the moment both SPAKE2 MACs have been verified — before accepting the EnrollmentPayload. The atomic operation is a compare-and-swap: `CAS(mnemonic_hash → {status: pending, expiry}) → {status: consumed, consumed_at}`. If the CAS fails, the handshake is aborted with `MNEMONIC_CONSUMED`.

**Rationale:**
- CAS atomicity prevents the TOCTOU race between "check consumed" and "mark consumed" that a two-step lookup + update would introduce.
- Mnemonic is identified by `HMAC-SHA256(k_mnemonic, mnemonic_entropy)` where `k_mnemonic = HKDF-SHA256(server_secret, "", "cbcl-mnemonic-hmac-v1", 32)` — the raw mnemonic is never stored on the server, only its HMAC. This prevents the mnemonic store from being a source of leaked mnemonics.
- The router's `server_secret` is a 32-byte value generated at first start and stored in secure configuration (REQ-014). All uses of `server_secret` go through domain-separated HKDF subkeys; `server_secret` is never a MAC key directly.

**Alternatives rejected:**
- *Mark consumed after EnrollmentPayload accepted*: Creates a window where two concurrent handshakes both succeed. Violates REQ-003.
- *Bloom filter for consumed mnemonics*: False-positive risk is unacceptable (legitimate mnemonics rejected). Bloom filter cannot be cleared safely.

**Consequences:** MnemonicStore requires a single atomic operation. In an ETS/Mnesia implementation, this is a `mnesia:transaction` with a read-then-write. In PostgreSQL, it is `UPDATE ... WHERE status='pending' RETURNING *`.

---

### ADR-005: Agent Registry Storage

**Status:** Accepted

**Context:** The registry must support fast lookup (NFR-003: ≤ 1 ms p99 at 100k agents) and durable storage (REQ-012: survives process restart).

**Decision:** ETS table for read-hot lookup; Mnesia disc_copies table for durability. Writes go to Mnesia (durable); ETS is populated from Mnesia on startup and kept in sync on write. Registry lookup goes to ETS only.

**Rationale:**
- ETS lookup is O(1) and sub-microsecond for a 100k-entry table — well within NFR-003.
- Mnesia disc_copies provides durability with crash recovery and replication in clustered Erlang deployments.
- Write-through (write Mnesia → update ETS) ensures ETS is always consistent with the durable store.
- This pattern is standard in the Erlang/LFE ecosystem and aligns with existing cbcl-lfe-router infrastructure.

**Alternatives rejected:**
- *ETS-only*: Not durable.
- *Mnesia-only (no ETS cache)*: Mnesia transactions are ~5–50 µs; acceptable but adds latency on the read-hot auth path.
- *PostgreSQL*: Introduces a network hop on every auth decision; violates NFR-001 without connection pooling and adds an external dependency.

**Consequences:** Registry module depends on the Erlang runtime. Agent SDK implementations do not interact with the registry directly — only via the HTTP/WebSocket protocol.

---

### ADR-006: Auth Challenge Format

**Status:** Accepted

**Context:** The agent must prove possession of the private key in a way that resists replay.

**Decision:** Challenge is `{challenge_id: UUIDv4, nonce: 32 random bytes, expires_at: T+60s}`. Agent signs `nonce ‖ timestamp_bytes ‖ agent_id_bytes` where `timestamp_bytes` is an 8-byte big-endian Unix timestamp the agent chooses within the challenge window. Router verifies the signature and checks `|agent_timestamp − router_clock| ≤ 30s`.

**Rationale:**
- `challenge_id` allows the router to track consumption (REQ-008) without transmitting the nonce twice.
- Agent-supplied timestamp (rather than a server-dictated timestamp) avoids clock synchronisation requirements while the ±30s window prevents stale signatures.
- Signing `nonce ‖ timestamp ‖ agent_id` binds the signature to: (a) this specific challenge, (b) a specific time window, (c) a specific agent identity. None of the three components can be reused independently.
- 32-byte nonce from CSPRNG: collision probability across 10^9 challenges is ≈ 10^−30 (NFR-006).

**Alternatives rejected:**
- *HMAC-based challenge (symmetric)*: Requires server to hold a secret per agent. We specifically want to avoid server-held agent secrets.
- *JWT-style bearer token only (no challenge)*: Tokens could be reused until expiry. Per-request challenge proves key possession on every request, not just at issuance.

**Consequences:** Every auth request incurs one round trip to fetch a challenge and one to post the response. This is intentional for the initial authenticated connection; session tokens (NFR-007) amortise the cost thereafter.

---

### ADR-007: Enrollment Trust Model — Public Key Not Pre-registered

**Status:** Accepted

**Context:** The enrollment flow registers an agent's Ed25519 public key over the SPAKE2-secured channel. The admin issues the enrollment phrase without prior knowledge of the agent's public key. This means SPAKE2 proves only that both parties knew the phrase — it does not prove that the public key received belongs to the intended agent process.

The alternative (Option A) would require the agent to pre-share its public key with the admin before enrollment. The admin would store the expected key alongside the pending phrase, and the router would reject any enrollment payload where the key doesn't match. This is strictly stronger: the enrolled key is bound to the intended process, not just to whoever received the phrase.

**Decision:** Option B — no pre-registration. The admin issues the phrase without prior knowledge of the public key. Security of the enrolled identity depends on the integrity of the phrase delivery channel.

**Rationale:** This is a deliberate convenience trade-off. Pre-registration requires two separate communications (public key, then phrase) and coordination overhead that is disproportionate to the risk for the primary use case: a human admin and a human agent operator who share a secure delivery channel and are actively coordinating enrollment.

The security boundary is explicit and documentable: **whoever receives the phrase controls the `agent_id`'s public key**. This is the same trust model as initial password delivery in any credential system — the phrase is a one-time credential, and its integrity is the admin's responsibility.

This trade-off is acceptable when:
- The admin controls the delivery channel (CLI-to-CLI, QR code shown in person, encrypted message)
- Enrollment is coordinated (admin and agent operator are in active contact)
- Compromised enrollment is detectable (the legitimate agent gets `MNEMONIC_CONSUMED` and reports it)

It is not acceptable when:
- The phrase is delivered asynchronously over untrusted channels with no confirmation
- The agent operator cannot be reached to confirm successful enrollment
- The threat model includes a persistent MITM on the delivery channel

**Accepted risk:** A phrase intercepted in transit allows the attacker to register their own public key under the target `agent_id`. The legitimate agent will receive `MNEMONIC_CONSUMED` and alert the admin, who can revoke and re-enroll. This is a detectable attack, not a silent one.

**Migration path to Option A:** If a future deployment requires stronger binding, the `issue_mnemonic` API can be extended with an optional `expected_pubkey` parameter. Existing callers are unaffected; callers that supply the key get the additional verification. No protocol changes required.

**Consequences:** Admins must treat phrase delivery with the same care as password delivery. Operational runbooks must specify acceptable delivery channels and require confirmation of successful enrollment from the agent operator.

---

### ADR-008: Bootstrap Admin via Environment Variable

**Status:** Accepted

**Context:** The enrollment API (`issue_mnemonic`, `revoke`, `list`) must be restricted to authorised admins. Agents authenticate via Ed25519 after enrollment, but a trust anchor is needed before any enrollment has taken place — the classic bootstrapping problem.

**Decision:** The router reads `CBCL_ADMIN_PUBKEY` (hex Ed25519 public key) from its environment at startup and registers it as the bootstrap admin directly, bypassing SPAKE2 enrollment. All subsequent admin and agent identities are enrolled by an existing admin via the standard SPAKE2 flow. The capability chain is:

```
env: CBCL_ADMIN_PUBKEY
  └─► bootstrap-admin  (registered at startup, no SPAKE2)
        └─► issue_mnemonic(admin-2, capabilities=[admin])
              └─► SPAKE2 enrollment → admin-2 in registry
                    └─► issue_mnemonic(agent-1, capabilities=[agent])
                          └─► SPAKE2 enrollment → agent-1 in registry
```

**Rationale:**
- `CBCL_ADMIN_PUBKEY` is a **public key** — not a secret. Safe to store in `fly.io` secrets, Docker env, Kubernetes `ConfigMap`, systemd unit files, or `.env`. The corresponding private key never touches the router.
- After startup the bootstrap admin uses the identical Ed25519 challenge-response path as every other agent. No special admin protocol.
- The env var is the deployment's trust anchor, consistent with how infrastructure operators control services (restart = reclaim control). This is intentional: if all admin agents are compromised, a restart with a new `CBCL_ADMIN_PUBKEY` recovers the system.
- The overwrite-on-restart property makes the bootstrap admin irrevocable at runtime, which is a feature: `revoke("bootstrap-admin")` in the registry has no effect until the env var is changed and the router restarted.

**Alternatives rejected:**
- *Static bearer token in config*: A long-lived shared secret. Harder to rotate; not consistent with the Ed25519-only auth model.
- *SPAKE2 bootstrap phrase written to stdout at first start*: Solves the secret problem but creates a one-time setup ceremony that is hard to automate and easy to lose.
- *Network isolation only (no application-layer admin auth)*: Acceptable for single-operator local deployments but provides no audit trail and no capability scoping.
- *Admin key in config file*: Functionally identical to env var but less compatible with secrets-management tooling (Fly, Kubernetes) that natively targets environment variables.

**Consequences:**
- Operators MUST set `CBCL_ADMIN_PUBKEY` before starting the router. A missing var is a startup error, not a warning.
- Operators SHOULD rotate `CBCL_ADMIN_PUBKEY` by updating the env var and restarting — the new key takes effect immediately on next start.
- The bootstrap admin's `agent_id` is the fixed string `"bootstrap-admin"`. It appears in the audit log under that identifier on every startup.
- Deployments that want a human-named admin should enroll a second admin agent via the bootstrap admin and then manage operations through that identity.

---

## 7. Purity Boundary Map

### Pure Core (no I/O, no shared state, deterministic)

| Module | Computes |
| --- | --- |
| `crypto_core.bip39` | Encodes word indices → 3-word phrase; decodes phrase → word indices; validates all words are in BIP39 English wordlist (no BIP39 checksum — not applicable for 3-word phrases) |
| `crypto_core.spake2` | SPAKE2 state machine: initiator and responder roles; HKDF password derivation; transcript hash; MAC computation and verification |
| `crypto_core.ed25519` | Key generation from seed; sign; verify |
| `crypto_core.challenge` | Constructs the signed message `nonce ‖ timestamp ‖ agent_id`; serialises challenge as bytes |
| `crypto_core.aead` | ChaCha20-Poly1305 encrypt and decrypt for enrollment payload |
| `crypto_core.subkeys`       | Derives `k_mnemonic` and `k_audit` from `server_secret` via HKDF-SHA256 with versioned `info` strings (REQ-014) |
| `crypto_core.mnemonic_hmac` | Computes `HMAC-SHA256(k_mnemonic, entropy)` for mnemonic identity in store |
| `crypto_core.audit_mac`     | Computes `HMAC-SHA256(k_audit, prev_entry_mac ‖ entry_bytes)` for audit chain (REQ-012) |

### Effectful Shell (orchestrates I/O, calls pure core)

| Module | Effects |
| --- | --- |
| `auth_shell.entropy` | Reads from OS CSPRNG (`/dev/urandom`, `getrandom(2)`) |
| `auth_shell.enrollment` | Orchestrates SPAKE2 handshake: network send/recv, timer management |
| `auth_shell.mnemonic_store` | Reads/writes pending-enrollment Mnesia table; CAS operation |
| `auth_shell.registry` | Reads/writes agent-registry ETS + Mnesia tables |
| `auth_shell.challenge_store` | Issues and consumes challenges; Mnesia-backed |
| `auth_shell.audit_log` | Appends to durable audit log |
| `auth_shell.http_handler` | Cowboy HTTP handler for enrollment and auth endpoints |
| `auth_shell.clock` | Reads system time |

### Boundary Contracts (types crossing the boundary)

| Type | Direction |
| --- | --- |
| `Entropy :: binary(5)` | shell → core (word-index encoding feeds SPAKE2 password derivation) |
| `EnrollmentPhrase :: [string()]` (3 words) | core → shell (wordlist encode output; shell stores/transmits) |
| `SpakeMessage :: binary()` | core → shell (SPAKE2 wire bytes; shell sends over network) |
| `SessionKey :: binary(32)` | core → shell (ephemeral; shell uses for AEAD, then discards) |
| `Ed25519PublicKey :: binary(32)` | shell → core (from enrollment payload; core verifies signatures) |
| `SignedMessage :: binary()` | shell → core (from auth request; core verifies) |
| `ChallengeNonce :: binary(32)` | shell → core (from challenge store; core constructs signed message) |

### Dependency Rule

Dependencies point inward: `auth_shell.*` may import `crypto_core.*`. `crypto_core.*` MUST NOT import from `auth_shell.*` or any I/O module.

### Enforcement

- Module-level `import` restrictions enforced by a compile-time linter (`rebar3 xref` + custom check).
- `crypto_core.*` modules are compiled with no access to `inet`, `file`, `mnesia`, or any OTP networking application — enforced via application dependency graph.
- CI fails if any `crypto_core` module imports from `auth_shell`.

---

## 8. Contract Specifications

### CON-001: KeyStore

```
Interface: crypto_core.ed25519 key generation and storage contract

keygen() → {PublicKey :: binary(32), PrivateKey :: binary(32)}
Pre-conditions:  Entropy available (caller's responsibility — shell must supply seed)
Post-conditions: PublicKey is a valid Ed25519 point on Curve25519
                 PrivateKey is the corresponding scalar
                 The function is deterministic given the same seed
Error model:     No errors — pure function; invalid entropy is a caller violation

sign(PrivateKey :: binary(32), Message :: binary()) → Signature :: binary(64)
Pre-conditions:  PrivateKey is a valid Ed25519 scalar (32 bytes)
                 Message is any binary (including empty)
Post-conditions: Signature is a valid Ed25519 signature over Message
Error model:     invalid_key if PrivateKey is malformed (32 bytes but not a valid scalar)

verify(PublicKey :: binary(32), Message :: binary(), Signature :: binary(64)) → boolean()
Pre-conditions:  PublicKey is 32 bytes; Signature is 64 bytes
Post-conditions: Returns true iff Signature is a valid Ed25519 signature by PublicKey over Message
Error model:     Returns false (never throws) on malformed inputs

Implements: REQ-001, REQ-009
Verified by: TEST-001, TEST-002, TEST-026, TEST-027, TEST-031
```

### CON-002: MnemonicStore

```
Interface: auth_shell.mnemonic_store — issue, validate, consume, revoke enrollment mnemonics

issue(AgentId :: string(), TTL :: pos_integer(), Opts :: map()) → {ok, Mnemonic :: [string()]} | {error, Reason}
Pre-conditions:  AgentId is a non-empty UTF-8 string ≤ 255 bytes
                 TTL is in seconds; 900 ≤ TTL ≤ 86400  (15 min to 24 hours)
                 Opts may include {rotation: true} for key rotation (REQ-011)
                 If previous phrase was rate-limit-revoked, cooldown of 15 min must have elapsed
Post-conditions: A 3-word enrollment phrase is returned
                 HMAC-SHA256(k_mnemonic, word_index_bytes) stored in pending-enrollment table with expiry = now + TTL
                   (k_mnemonic derived from server_secret per REQ-014 — domain-separated from k_audit)
                 Audit log entry written (OBS-002) before return
Error model:     {error, agent_already_enrolling} if a pending phrase for AgentId exists and rotation flag is false
                 {error, cooldown_active} if rate-limit cooldown has not elapsed

precheck(AgentId :: string(), WordIndexBytes :: binary(5)) → {ok, pending} | {error, Reason}
Pre-conditions:  Called at start of SPAKE2 handshake, before MAC exchange.
                 Advisory only — does NOT consume the phrase.
                 The authoritative consumption is done by consume/2 via CAS.
Post-conditions: Confirms phrase exists, belongs to AgentId, and is not expired or consumed
Error model:     {error, phrase_not_found}
                 {error, phrase_expired}
                 {error, phrase_consumed}
                 {error, agent_id_mismatch}

consume(AgentId :: string(), WordIndexBytes :: binary(5)) → {ok, consumed} | {error, Reason}
Pre-conditions:  precheck/2 succeeded; called atomically after SPAKE2 MAC verification succeeds.
                 This is the authoritative CAS operation — precheck is not sufficient.
Post-conditions: Entry status transitions from 'pending' → 'consumed' via CAS
                 No other caller can consume the same entry
                 Audit log entry written
Error model:     {error, mnemonic_consumed}  (CAS failed — another process won the race)
                 {error, mnemonic_expired}

revoke(AgentId :: string()) → ok
Pre-conditions:  Caller has admin privileges
Post-conditions: All pending mnemonics for AgentId are cancelled; status → 'revoked'
                 Audit log entry written
Error model:     ok (idempotent — revoking a non-existent or already-revoked mnemonic is ok)

Implements: REQ-002, REQ-003, REQ-004, REQ-011, NFR-005
Verified by: TEST-003, TEST-004, TEST-005, TEST-006, TEST-007, TEST-008, TEST-038, TEST-039, TEST-041
```

### CON-003: EnrollmentSession

```
Interface: Orchestrates SPAKE2 enrollment handshake (auth_shell.enrollment + crypto_core.spake2)

Password derivation (internal, both sides, per REQ-005):
  w_bytes = HKDF-SHA256(ikm=WordIndexBytes, salt="CBCL-enrollment-v1",
                        info="cbcl-spake2-password-v1", len=64)
  w       = int.from_bytes(w_bytes, "little") mod L          -- Ristretto255 order
  where WordIndexBytes :: binary(5) = <<idx1:11, idx2:11, idx3:11, 0:7>>

Transcript and key derivation (after msg_A and msg_B exchanged, per REQ-005):
  lv(x)      = le64(len(x)) ‖ x                              -- RFC 9382 length-prefix
  idA        = AgentId                                       -- UTF-8 bytes
  idB        = "cbcl-router:" ‖ DeploymentId                 -- configured at startup
  transcript = SHA256(
                 lv(idA) ‖ lv(idB) ‖ lv(msg_A) ‖ lv(msg_B) ‖ lv(K_spake2) ‖ lv(w_bytes)
               )
  K          = HKDF-SHA256(ikm=transcript, salt="", info="cbcl-session-key-v1", len=32)
  MAC_A      = HMAC-SHA256(K, "cbcl-agent-confirm"  ‖ transcript)
  MAC_B      = HMAC-SHA256(K, "cbcl-router-confirm" ‖ transcript)

initiate(AgentId :: string(), WordIndexBytes :: binary(5))
    → {ok, SessionHandle, SpakeMsg_A :: binary()} | {error, Reason}
  Called by the Agent role.
Pre-conditions:  AgentId non-empty; WordIndexBytes is the 5-byte phrase encoding
Post-conditions: SessionHandle holds ephemeral SPAKE2 state (w, random scalar a, AgentId);
                 SpakeMsg_A ready to send to router

respond(AgentId :: string(), WordIndexBytes :: binary(5), SpakeMsg_A :: binary())
    → {ok, SessionHandle, SpakeMsg_B :: binary()} | {error, Reason}
  Called by the Router role.
Pre-conditions:  MnemonicStore.precheck(AgentId, WordIndexBytes) succeeded (advisory)
Post-conditions: SessionHandle holds router-side SPAKE2 state; SpakeMsg_B ready to send to agent

derive_and_confirm_agent(SessionHandle, SpakeMsg_B :: binary())
    → {ok, K :: binary(32), MAC_A :: binary(32)} | {error, Reason}
  Called by Agent after receiving SpakeMsg_B.
Post-conditions: K derived per transcript construction above; MAC_A computed
Error model:     No error — agent sends MAC_A unconditionally; MAC verification is router-side

verify_and_confirm_router(SessionHandle, MAC_A :: binary(32))
    → {ok, K :: binary(32), MAC_B :: binary(32)} | {error, Reason}
  Called by Router after receiving MAC_A.
Pre-conditions:  SessionHandle contains AgentId bound at respond/3
Post-conditions: MAC_A verified using transcript (binding AgentId and "cbcl-router");
                 MnemonicStore.consume/2 called atomically (CAS) — this is the authoritative mark;
                 K and MAC_B returned only on success
Error model:     {error, mac_verification_failed} → abort; phrase NOT consumed
                 {error, phrase_consumed}          → abort (CAS lost race)

confirm(K :: binary(32), AgentId :: string(), Payload :: binary())
    → {ok, EnrollmentAck :: binary()} | {error, Reason}
  Called by Router after receiving and decrypting EnrollmentPayload.
  Payload wire format: ChaCha20-Poly1305(key=K, nonce=<<0:96>>, aad="cbcl-enrollment-payload-v1",
                         plaintext={agent_id, ed25519_public_key, timestamp, proof_of_possession})
Pre-conditions:  SPAKE2 verification passed; phrase consumed
Post-conditions: Decryption succeeds; timestamp within ±60s;
                 proof_of_possession = Ed25519.sign(private_key, "cbcl-enrollment-pop"
                                         ‖ agent_id_bytes ‖ SHA256(K)) verified;
                 AgentRegistry.register called;
                 EnrollmentAck = ChaCha20-Poly1305(key=K, nonce=<<0:88, 1:8>>,
                                   aad="cbcl-enrollment-ack-v1",
                                   plaintext={agent_id, enrolled_at, router_ed25519_public_key})
Error model:     {error, payload_tampered}          (AEAD decryption failed)
                 {error, timestamp_stale}
                 {error, proof_of_possession_invalid}
                 {error, agent_already_enrolled}

Implements: REQ-005, REQ-006, REQ-007
Verified by: TEST-009, TEST-010, TEST-011, TEST-012, TEST-013, TEST-014, TEST-015, TEST-016, TEST-017, TEST-018
```

### CON-004: AgentRegistry

```
Interface: auth_shell.registry — manage agent public key registry

register(AgentId :: string(), PublicKey :: binary(32), Meta :: map()) → {ok, registered} | {error, Reason}
Pre-conditions:  AgentId non-empty; PublicKey is 32-byte Ed25519 point
                 Meta includes: enrolled_by (admin_id), capabilities ([string()])
                 SPAKE2 enrollment completed and mnemonic consumed
Post-conditions: Entry written to Mnesia and ETS; audit log entry written
Error model:     {error, agent_already_enrolled}  (if status is 'active' and rotation flag absent)

lookup(AgentId :: string()) → {ok, #{public_key, enrolled_at, status, capabilities}} | {error, not_found}
Pre-conditions:  None
Post-conditions: Returns active registry entry if found
Error model:     {error, not_found}
                 {error, agent_revoked}  (returns error, not the key — revoked agents cannot auth)

revoke(AgentId :: string(), AdminId :: string()) → ok
Pre-conditions:  AdminId has revocation privilege
Post-conditions: Status transitions to 'revoked' in both Mnesia and ETS within 1 second (REQ-010, NFR-008)
                 Audit log entry written before returning ok
Error model:     ok (idempotent)

list(Opts :: map()) → {ok, [RegistryEntry]}
Pre-conditions:  Caller has admin privilege
Post-conditions: Returns all entries matching filter (default: all active agents)

Implements: REQ-007, REQ-010, REQ-011, REQ-012
Verified by: TEST-019, TEST-020, TEST-021, TEST-032, TEST-033, TEST-035, TEST-036
```

### CON-005: ChallengeStore

```
Interface: auth_shell.challenge_store — issue and consume auth challenges

issue(AgentId :: string()) → {ok, Challenge} | {error, Reason}
  Challenge :: #{challenge_id :: binary(), nonce :: binary(32), expires_at :: integer()}
Pre-conditions:  AgentId is enrolled and active in registry
Post-conditions: Challenge written to ETS with TTL; challenge_id is UUIDv4; nonce is 32 CSPRNG bytes
Error model:     {error, agent_not_found}
                 {error, agent_revoked}

consume(ChallengeId :: binary()) → {ok, #{nonce, agent_id}} | {error, Reason}
Pre-conditions:  Called during signature verification, before Ed25519.verify
Post-conditions: Challenge entry deleted atomically; cannot be reused
Error model:     {error, challenge_not_found}   (invalid or already consumed)
                 {error, challenge_expired}

Implements: REQ-008
Verified by: TEST-022, TEST-023, TEST-024
```

### CON-006: ChallengeVerifier

```
Interface: HTTP endpoints for the auth challenge-response flow

GET /auth/v1/challenge?agent_id=<id>
Pre-conditions:  agent_id is enrolled and active
Post-conditions: Returns JSON {challenge_id, nonce: hex(32), expires_at: ISO-8601}
                 Challenge stored in ChallengeStore
Error model:     404 {error: "agent_not_found"}
                 403 {error: "agent_revoked"}

POST /auth/v1/verify
Body: {agent_id, challenge_id, timestamp: unix_seconds, signature: base64(64)}
Pre-conditions (evaluated IN THIS ORDER — do not reorder):
  1. ChallengeStore.consume(challenge_id) succeeds → returns {ok, #{nonce, agent_id: bound_agent_id}}
  2. agent_id in POST body MUST equal bound_agent_id from challenge record
     (public key lookup uses bound_agent_id, never the POST body value)
  3. |timestamp − server_clock| ≤ 30s
  4. AgentRegistry.lookup(bound_agent_id) → status must be 'active'
  5. Ed25519.verify(public_key, signature, nonce ‖ timestamp_bytes ‖ agent_id_bytes) passes
Post-conditions: Session token issued as EdDSA JWT (RFC 8037) signed by router_private_key
                 JWT claims: sub=agent_id, exp=now+TTL, jti=UUIDv4, iat=now, iss="cbcl-router"
                 Audit log entry written
Returns: 200 {session_token: <EdDSA-JWT>, expires_at: ISO-8601}
Error model:     401 {error: "agent_id_mismatch"}   (body agent_id ≠ challenge-bound agent_id)
                 401 {error: "invalid_signature"}
                 401 {error: "timestamp_stale"}
                 410 {error: "challenge_consumed"}
                 410 {error: "challenge_expired"}
                 403 {error: "agent_revoked"}

GET /auth/v1/router-pubkey
Pre-conditions:  None (unauthenticated)
Post-conditions: Returns {router_public_key: hex(32)} — the router's Ed25519 public key for JWT verification
                 Agents may cache this to verify session tokens offline

GET /auth/v1/enroll/initiate (WebSocket upgrade)
  Initiates a SPAKE2 handshake session. Upgrades to WebSocket for enrollment frame exchange.

  Frame protocol: JSON objects, one per WebSocket text frame, UTF-8. Each frame is a
  single JSON object with a "type" discriminator. Binary fields are base64-encoded
  (standard alphabet, no padding omitted — RFC 4648 §4). Strict ordering is required;
  an out-of-order or malformed frame closes the connection with WebSocket close code
  1002 (protocol error). The session SHALL time out and close after 10 seconds of
  inactivity at any step.

    Frame 1  Agent  → Router: {"type":"spake2_init",
                               "agent_id":    "<utf8>",
                               "phrase":      ["<word>","<word>","<word>"],
                               "msg_a":       "<base64(32)>"}
    Frame 2  Router → Agent:  {"type":"spake2_resp",
                               "msg_b":       "<base64(32)>"}

  Note on the `phrase` field in Frame 1: the current cbcl-lfe-router
  implementation requires the agent to transmit the BIP39 phrase in
  Frame 1 because the mnemonic_store retains only the HMAC identity of
  issued phrases (CON-002), not the phrase itself, so the router cannot
  independently derive the SPAKE2 password scalar `w`. This is a
  documented deviation from a pure SPAKE2 deployment: the password is
  on the wire in Frame 1, so an active or passive observer of the
  WebSocket session can replay enrollment with their own ed25519
  keypair (the ADR-007 attacker scenario, with the bar lowered from
  active MITM to passive observation). The router still rejects the
  legitimate agent at Frame 5 via MNEMONIC_CONSUMED in this case, so
  out-of-band detection of the attack is preserved. A future revision
  should extend the mnemonic_store to retain `word_index_bytes`
  encrypted at rest under server_secret so Frame 1 can drop the
  `phrase` field; this requires a CON-002 update.
    Frame 3  Agent  → Router: {"type":"agent_confirm",
                               "mac_a":       "<base64(32)>"}
    Frame 4  Router → Agent:  {"type":"router_confirm",
                               "mac_b":       "<base64(32)>"}
    Frame 5  Agent  → Router: {"type":"enroll_payload",
                               "ciphertext":  "<base64>"}   -- ChaCha20-Poly1305 output
    Frame 6  Router → Agent:  {"type":"enroll_ack",
                               "ciphertext":  "<base64>"}   -- ChaCha20-Poly1305 output

  Error frame (either side, sent immediately before close with code 1000):
    {"type":"error", "code":"<ERROR_CODE>", "message":"<human-readable>"}
  Error codes are drawn from the error models of REQ-003–007 (e.g., "MNEMONIC_EXPIRED",
  "MAC_VERIFICATION_FAILED", "TIMESTAMP_STALE"). Error frames SHALL NOT include
  cryptographic material or mnemonic fragments.

Implements: REQ-008, REQ-009, REQ-005, REQ-006, REQ-007, REQ-016
Verified by: TEST-022 through TEST-031, TEST-032, TEST-043, TEST-052, TEST-053, TEST-054
```

---

## 9. Test Specifications

### Testing Strategy

| Module category | Techniques |
| --- | --- |
| `crypto_core.*` (pure) | Property-based + mutation testing |
| SPAKE2 state machine | Property-based (transition invariants) + example-based |
| BIP39 decoder / encoder | Property-based (roundtrip) + fuzzing |
| Enrollment orchestration | Example-based + adversarial (replay, MITM simulation) |
| Registry + challenge store | Example-based + concurrency tests (race conditions) |
| HTTP endpoints | Integration tests (against real router process, no mocks) |
| Audit log | Example-based + durability test (crash recovery) |

Test IDs are contiguous and grouped by concern:

| Range | Group |
| --- | --- |
| TEST-001–005 | Ed25519 and BIP39 primitives |
| TEST-006–008 | Mnemonic lifecycle |
| TEST-009–013 | SPAKE2 handshake |
| TEST-014–018 | AEAD enrollment payload + proof of possession |
| TEST-019–021 | Registration (atomicity and duplicates) |
| TEST-022–025 | Auth challenge store |
| TEST-026–031 | Ed25519 signature verification |
| TEST-032–034 | Revocation |
| TEST-035–037 | Key rotation |
| TEST-038–041 | Rate limiting |
| TEST-042–043 | Nonce uniqueness and session token expiry |
| TEST-044–046 | Audit log |
| TEST-047–051 | Bootstrap admin |
| TEST-052–054 | Capability enforcement |
| TEST-055–057 | Server secret lifecycle |
| TEST-058–059 | Router keypair |
| TEST-060–062 | Performance NFRs |

### TEST-001: Ed25519 Public Key Validity (Property)

```
Technique: Property-based
Property:  For all seeds s ∈ random(32 bytes):
           keygen(s).public_key is a valid Ed25519 point on Curve25519
Assertion: Ed25519.validate_point(public_key) == true
Generator: 32-byte random binary
Shrinking: Minimal failing seed (if any)
Linked:    REQ-001, CON-001
```

### TEST-002: Keypair Uniqueness (Property)

```
Technique: Property-based
Property:  For all distinct seeds s1 ≠ s2:
           keygen(s1).public_key ≠ keygen(s2).public_key
Generator: Pairs of distinct 32-byte seeds
Linked:    REQ-001
```

### TEST-003: BIP39 Roundtrip (Property)

```
Technique: Property-based
Property:  For all index triples (i1, i2, i3) ∈ [0,2047]³:
           phrase_decode(phrase_encode(i1, i2, i3)) == (i1, i2, i3)
Generator: Random triples of integers in [0, 2047]
Linked:    REQ-002, CON-002
```

### TEST-004: BIP39 Wordlist Membership (Property)

```
Technique: Property-based
Property:  For all index triples (i1, i2, i3) ∈ [0,2047]³:
           every word in phrase_encode(i1, i2, i3) is present in the BIP39 English wordlist
           (no BIP39 checksum — wordlist membership is the only structural constraint)
Generator: Random triples of integers in [0, 2047]
Linked:    REQ-002, NFR-004
```

### TEST-005: Entropy Distribution (Property, statistical)

```
Technique: Property-based (statistical)
Property:  Distribution of phrase_encode output indices passes chi-squared
           goodness-of-fit test against uniform distribution over [0, 2047]³
           at significance level p=0.01
Generator: 10,000 generated phrases
Linked:    NFR-004
```

### TEST-006: Mnemonic One-Time Use (Example)

```
Technique: Example-based
Steps:
1. issue_mnemonic("agent-1", 3600) → mnemonic M
2. Complete SPAKE2 handshake with M → success; mnemonic consumed
3. Attempt second SPAKE2 handshake with M → error mnemonic_consumed
Expected: Step 3 returns {error, mnemonic_consumed}
Linked:    REQ-003, CON-002
```

### TEST-007: Concurrent Enrollment Race (Concurrency)

```
Technique: Concurrency / property-based
Setup:     issue_mnemonic("agent-1") → M
Scenario:  Spawn N=10 concurrent processes, each attempting to complete
           the SPAKE2 handshake for agent-1 with M simultaneously.
Property:  Exactly one process succeeds; all others return mnemonic_consumed
           Registry contains exactly one entry for agent-1
Linked:    REQ-003, CON-002, CON-003
```

### TEST-008: Mnemonic Expiry (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. issue_mnemonic("agent-2", ttl=60) → M  [at T=0]
2. Advance clock to T=61
3. Attempt SPAKE2 initiation with M
Expected: validate(M) returns {error, mnemonic_expired} before SPAKE2 begins
Linked:    REQ-004, CON-002
```

### TEST-009: Successful SPAKE2 Handshake (Example)

```
Technique: Example-based
Steps:
1. Agent: initiate("agent-3", password=P) → (handle_A, msg_A)
2. Router: respond("agent-3", password=P, msg_A) → (handle_B, msg_B)
3. Agent: derive_and_confirm_agent(handle_A, msg_B) → (key_A, mac_A)
4. Router: verify_and_confirm_router(handle_B, mac_A) → (key_B, mac_B)
5. Agent verifies mac_B
Expected: key_A == key_B; mac_A and mac_B both verify against the transcript
          (which includes agent_id, deployment-bound idB, msg_A, msg_B, K_spake2, w_bytes).
Linked:    REQ-005, CON-003
```

### TEST-010: SPAKE2 Wrong Password (Adversarial)

```
Technique: Example-based
Steps:     As TEST-009 but Router uses password P' ≠ P
Expected:  Step 4 returns {error, mac_verification_failed}
           Mnemonic NOT consumed (CAS is gated on MAC verification — TEST-007)
Linked:    REQ-005
```

### TEST-011: SPAKE2 Ephemeral Security — Replayed msg_A (Adversarial)

```
Technique: Example-based
Steps:
1. Complete a successful handshake session S1; record msg_A from S1
2. Router starts a new session S2 and receives the replayed msg_A from S1
Expected:  Router generates fresh random msg_B for S2; the transcript for S2 differs from S1;
           derived keys do not match; MAC_A from S1 does not verify in S2.
Note:      No explicit replay-detection mechanism is needed — SPAKE2's ephemeral design
           handles this. This test verifies the property, not a replay-detection mechanism.
Linked:    REQ-005
```

### TEST-012: SPAKE2 agent_id Mismatch Caught at Precheck (Adversarial)

```
Technique: Example-based
Steps:
1. Admin issues phrase for "agent-A"; attacker intercepts phrase
2. Attacker initiates SPAKE2 claiming AgentId = "agent-B" (different agent)
3. Router calls precheck("agent-B", word_index_bytes) → {error, agent_id_mismatch}
Expected:  Router rejects at precheck — phrase was issued for "agent-A", not "agent-B"
Linked:    REQ-005, CON-002
```

### TEST-013: SPAKE2 agent_id Substitution Caught at Transcript MAC (Defense-in-Depth)

```
Technique: Example-based
Setup:     Simulate a precheck layer that is disabled or buggy, letting the handshake
           proceed past phrase lookup.
Steps:
1. Admin issues phrase for "agent-A"; attacker has phrase
2. Attacker completes SPAKE2 claiming AgentId = "agent-B"
3. Router's respond/3 binds idA="agent-B" into SessionHandle
4. Attacker computes MAC_A using their own idA substitution (either "agent-A" or a
   transcript missing idA) in an attempt to fool the router
Expected:  verify_and_confirm_router returns {error, mac_verification_failed}, because
           the router-side transcript contains the bound idA and will not match any
           transcript produced with a different idA. Mnemonic NOT consumed.
Note:      This is the belt-and-suspenders companion to TEST-012. Even if an attacker
           bypasses the precheck, transcript binding prevents identity substitution.
Linked:    REQ-005
```

### TEST-014: AEAD Payload Tampered (Example)

```
Technique: Example-based
Steps:
1. Complete SPAKE2 handshake; obtain session key K
2. Agent constructs valid EnrollmentPayload, then flips one bit in the ciphertext
3. Router attempts to decrypt and verify
Expected: {error, payload_tampered} — ChaCha20-Poly1305 authentication fails
Linked:    REQ-006, CON-003
```

### TEST-015: Stale Payload Timestamp (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. Complete SPAKE2 handshake at T=0
2. Agent constructs EnrollmentPayload with timestamp = T−61 (outside ±60s window)
3. Router decrypts payload; checks timestamp
Expected: {error, timestamp_stale}
Linked:    REQ-006, CON-003
```

### TEST-016: PoP With Intercepted Phrase — Attacker's Own Key Registered (ADR-007 Trust Boundary)

```
Technique: Example-based
Steps:
1. Attacker intercepts phrase for "agent-A" out-of-band
2. Attacker generates own keypair (PK_attacker, SK_attacker)
3. Attacker completes SPAKE2 with the phrase, obtaining session key K
4. Attacker constructs EnrollmentPayload:
     public_key           = PK_attacker
     proof_of_possession  = Ed25519.sign(SK_attacker,
                              "cbcl-enrollment-pop" ‖ "agent-A" ‖ H(K))
5. Router verifies PoP using PK_attacker — succeeds (attacker does hold SK_attacker)
Expected:  Registration proceeds. This is the ADR-007 accepted risk: whoever holds the
           phrase controls the agent_id. The legitimate agent will subsequently receive
           MNEMONIC_CONSUMED and the admin is expected to revoke and re-enroll.
Linked:    REQ-006, REQ-007, ADR-007, Threat T3
```

### TEST-017: PoP Without Session-Key Binding — Replayed from Different Session (Adversarial)

```
Technique: Example-based
Steps:
1. Attacker completes a full enrollment for their own agent-X, capturing their PoP:
     pop_X = Ed25519.sign(SK_attacker, "cbcl-enrollment-pop" ‖ "agent-X" ‖ H(K_X))
2. Attacker later obtains a phrase for agent-Y, completes SPAKE2 → new session key K_Y
3. Attacker submits EnrollmentPayload for agent-Y with proof_of_possession = pop_X
   (containing H(K_X), not H(K_Y))
Expected:  {error, proof_of_possession_invalid} — signature verifies against PK_attacker
           but the signed message contains the wrong H(K), so the router rejects.
Note:      Distinct from TEST-016: that test is about *who owns* the phrase;
           this test is about *session binding* of the PoP.
Linked:    REQ-006
```

### TEST-018: Proof of Possession Missing (Example)

```
Technique: Example-based
Steps:
1. Complete SPAKE2 handshake; obtain session key K
2. Agent constructs EnrollmentPayload WITHOUT proof_of_possession field
3. Router decrypts and validates
Expected: {error, proof_of_possession_invalid}
Linked:    REQ-006
```

### TEST-019: Successful Registration (Example)

```
Technique: Example-based
Steps:
1. Issue phrase for "agent-new"
2. Complete full enrollment: SPAKE2 handshake + valid payload + valid PoP
3. Query AgentRegistry.lookup("agent-new")
Expected: {ok, #{public_key, enrolled_at, status: active, capabilities}}
Linked:    REQ-007, CON-003, CON-004
```

### TEST-020: Agent Already Enrolled (Example)

```
Technique: Example-based
Steps:
1. Enroll "agent-dup" successfully
2. Issue a second phrase for "agent-dup" (without rotation flag)
3. Attempt full enrollment with the second phrase
Expected: {error, agent_already_enrolled}
Linked:    REQ-007
```

### TEST-021: Concurrent Registration Race (Concurrency)

```
Technique: Concurrency
Setup:     Issue phrase for "agent-race"
Scenario:  Spawn N=10 concurrent processes; each completes a full SPAKE2 handshake
           and attempts registration simultaneously
Property:  Exactly one registration succeeds; all others return phrase_consumed or
           agent_already_enrolled. Registry contains exactly one entry for "agent-race".
Linked:    REQ-003, REQ-007, CON-002, CON-004
```

### TEST-022: Fresh Challenge Accepted Once (Example)

```
Technique: Example-based
Steps:
1. GET /auth/v1/challenge?agent_id=agent-4 → {challenge_id, nonce, expires_at}
2. sign(private_key, nonce ‖ timestamp_bytes ‖ "agent-4") → sig
3. POST /auth/v1/verify {agent_id: "agent-4", challenge_id, timestamp, sig}
Expected: 200 {session_token, expires_at}; challenge_id now consumed
Linked:    REQ-008, REQ-009, CON-006
```

### TEST-023: Challenge Replay Rejected (Example)

```
Technique: Example-based
Steps:
1. Complete TEST-022 successfully (challenge_id consumed)
2. POST /auth/v1/verify again with same challenge_id and valid signature
Expected: 410 {error: "challenge_consumed"}
Linked:    REQ-008
```

### TEST-024: Expired Challenge Rejected (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. GET /auth/v1/challenge?agent_id=agent-5 at T=0
2. Advance clock to T=61
3. POST /auth/v1/verify with valid signature
Expected: 410 {error: "challenge_expired"}
Linked:    REQ-008
```

### TEST-025: agent_id Mismatch Between POST Body and Challenge Record (Adversarial)

```
Technique: Example-based
Steps:
1. GET /auth/v1/challenge?agent_id=agent-6 → challenge bound to "agent-6"
2. POST /auth/v1/verify {agent_id: "agent-7", challenge_id, timestamp, valid_sig_for_7}
Expected:  401 {error: "agent_id_mismatch"} — body agent_id ≠ challenge-bound agent_id
           Public key lookup must use bound_agent_id from challenge record, not the
           POST body.
Linked:    REQ-008, CON-006
```

### TEST-026: Valid Signature Accepted (Example)

```
Technique: Example-based
Steps:
1. GET challenge for enrolled agent-8 → {challenge_id, nonce}
2. sign(private_key, nonce ‖ timestamp_bytes ‖ "agent-8") → sig
3. POST /auth/v1/verify {agent_id: "agent-8", challenge_id, timestamp, sig}
Expected: 200 {session_token, expires_at}
Linked:    REQ-009, CON-006
```

### TEST-027: Invalid Signature Rejected (Example)

```
Technique: Example-based
Steps:    As TEST-026 but flip one bit in the signature
Expected: 401 {error: "invalid_signature"}
Linked:   REQ-009
```

### TEST-028: Stale Timestamp (Past) Rejected (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. GET challenge for agent-9
2. Agent constructs response with timestamp = server_clock − 31s
Expected: 401 {error: "timestamp_stale"}
Linked:    REQ-009
```

### TEST-029: Skewed Timestamp (Future) Rejected (Example)

```
Technique: Example-based (with mock clock)
Setup:     Verifies two-sided ±30s window from REQ-009
Steps:
1. GET challenge for agent-9-future
2. Agent constructs response with timestamp = server_clock + 31s (clock ahead)
3. POST /auth/v1/verify
Expected:  401 {error: "timestamp_stale"} — the same error as past skew; a forward-skew
           off-by-one would otherwise be undetected.
Linked:    REQ-009
```

### TEST-030: agent_id Signed Mismatch (Adversarial)

```
Technique: Example-based
Steps:
1. Agent-10 obtains valid challenge for nonce N
2. Agent-10 signs: nonce ‖ timestamp ‖ "agent-OTHER" (wrong agent_id inside the signed payload)
3. POST /auth/v1/verify {agent_id: "agent-10", challenge_id, timestamp, sig}
Expected:  401 {error: "invalid_signature"} — the bytes signed do not match the
           nonce ‖ timestamp ‖ "agent-10" that the router reconstructs for verification.
Linked:    REQ-009
```

### TEST-031: Forgery Infeasibility (Property)

```
Technique: Property-based / mutation
Property:  For all (public_key, message) pairs, and for all 64-byte byte strings S
           that are NOT produced by Ed25519.sign(corresponding_private_key, message):
           Ed25519.verify(public_key, message, S) == false
Generator: Random (public_key, message, forged_signature) triples
           (generated public keys do NOT have corresponding private keys accessible to generator)
Note:      Verifies the implementation has no trivial signature acceptance bugs.
Linked:    REQ-009
```

### TEST-032: Revoked Agent Rejected (Example)

```
Technique: Example-based
Steps:
1. Enroll agent-11; verify auth succeeds
2. revoke("agent-11")
3. Attempt auth with valid signature
Expected: 403 {error: "agent_revoked"}
Linked:    REQ-010
```

### TEST-033: Revocation Propagation Latency (NFR)

```
Technique: Performance test
Steps:
1. Enroll 1000 agents; start 500 concurrent auth requests for agent-12
2. revoke("agent-12") while concurrent requests are in-flight
3. Measure time from revoke() return until all new auth requests return agent_revoked
Expected:  Propagation time ≤ 1000 ms in single-process deployment;
           ≤ 5000 ms in clustered deployment.
Linked:    REQ-010, NFR-008
```

### TEST-034: Session Token Invalidated After Revocation (Example)

```
Technique: Example-based
Steps:
1. Enroll agent-13; obtain valid session_token T at time=0
2. revoke("agent-13") at time=0.5s
3. At time=1.5s, use T to authenticate a request
Expected:  403 {error: "agent_revoked"} — registry check on each request catches the
           revoked status even though the JWT itself is unexpired.
Linked:    REQ-010a, NFR-008
```

### TEST-035: Old Key Rejected After Rotation (Example)

```
Technique: Example-based
Steps:
1. Enroll agent-14 with keypair K1; verify auth works with K1
2. Issue rotation phrase; complete enrollment with new keypair K2
3. Attempt auth with K1 (old private key)
Expected: 401 {error: "invalid_signature"} or 403 — old key no longer in registry
Linked:    REQ-011
```

### TEST-036: New Key Accepted After Rotation (Example)

```
Technique: Example-based
Steps:    Continue from TEST-035; attempt auth with K2
Expected: 200 {session_token, expires_at}
Linked:   REQ-011
```

### TEST-037: Session Tokens Under Old Key Rejected After Rotation (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. Enroll agent-15 with K1; obtain session_token T1 signed under K1
2. Complete key rotation to K2
3. Within 5 seconds, use T1 for authenticated request
Expected: 403 {error: "agent_revoked"} or 401 — registry lookup detects key changed
Linked:    REQ-011, REQ-010a
```

### TEST-038: Per-agent Rate Limit Triggers at 5 Failures (Example)

```
Technique: Example-based
Steps:
1. issue_mnemonic("agent-rl", 3600) → phrase P
2. Attempt 5 SPAKE2 handshakes with a wrong password; each returns mac_verification_failed
3. On attempt 6, router SHALL return mnemonic_rate_limited without running SPAKE2;
   phrase status in MnemonicStore is 'rate_limit_revoked'
Expected:  Step 3 returns {error, mnemonic_rate_limited}. Phrase P is unusable even with
           the correct password.
Linked:    NFR-005, REQ-003
```

### TEST-039: Cooldown Prevents Reissue Within 15 Minutes (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. Trigger rate-limit revocation for agent-cooldown (TEST-038 pattern)
2. At T=14 min, admin calls issue_mnemonic("agent-cooldown", 3600)
Expected:  {error, cooldown_active}. Reissue at T=16 min succeeds.
Linked:    NFR-005, CON-002
```

### TEST-040: System-Wide Rate Limit at 101 Failures per Minute (Example)

```
Technique: Example-based
Setup:     100 distinct pending phrases across 100 distinct agent_ids
Steps:
1. Attacker submits 100 failed SPAKE2 attempts within one minute (one per phrase)
2. Attacker submits a 101st attempt from the same source IP
Expected:  101st attempt returns {error, system_rate_limited} with exponential backoff,
           and the source IP is recorded for lockout. Subsequent attempts from that IP
           are rejected at the network layer for the backoff window.
Linked:    NFR-005
```

### TEST-041: Per-admin issue_mnemonic Rate Limit (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. Admin "admin-bulk" successfully calls issue_mnemonic 20 times within one hour
2. 21st call within the same hour is attempted
Expected:  21st call returns 429 {error: "ADMIN_RATE_LIMITED"}. After the hour rolls
           over (mock clock advance), call 21 succeeds.
Linked:    NFR-005
```

### TEST-042: Challenge Nonce Collision Probability (Property)

```
Technique: Property-based (statistical)
Property:  Over 10^6 generated challenge nonces, no two are equal.
           Birthday-bound collision probability for 32-byte CSPRNG nonces is ≈ 10^−18.
Generator: Sequential issue() calls with mocked ChallengeStore
Note:      This is a floor test — it does not prove absence of collisions in 10^9
           challenges (computationally infeasible to run) but catches implementation
           bugs that would collapse the nonce space (e.g., seeding a PRNG with time).
Linked:    NFR-006
```

### TEST-043: Session Token Expired Rejected (Example)

```
Technique: Example-based (with mock clock)
Steps:
1. Authenticate agent-token-exp; obtain session_token T with exp = T_0 + 60s
2. Advance clock to T_0 + 61s
3. Use T to authenticate a request
Expected:  401 {error: "TOKEN_EXPIRED"}
Linked:    NFR-007
```

### TEST-044: Audit Log HMAC Chain Integrity (Example)

```
Technique: Example-based
Steps:
1. Write N=5 audit log entries under k_audit (REQ-012)
2. Tamper with entry 3 (flip one byte in entry_bytes, keep original MAC)
3. Verify HMAC chain starting from entry 4
Expected:  Entry 4's prev_entry_mac does not match the recomputed MAC for the
           tampered entry 3. Tampering is detected.
Linked:    REQ-012, REQ-014
```

### TEST-045: Audit Log Completeness (Example)

```
Technique: Example-based
Steps: Execute one of each event type: enrollment, auth success, auth failure,
       revocation, rotation, bootstrap-admin registration, issue_mnemonic,
       bootstrap_admin_revoke_rejected
Expected:  Audit log contains exactly one entry per event, in order, with correct
           event_type, agent_id, timestamp, actor, outcome, and entry_mac fields.
Linked:    REQ-012, OBS-001–004
```

### TEST-046: Audit Log Durability (Example)

```
Technique: Example-based
Steps:
1. Enroll agent-16; verify audit log entry exists
2. Kill the router process (simulated crash)
3. Restart; query audit log
Expected:  Enrollment entry is present after restart; HMAC chain verifies from genesis.
Linked:    REQ-012
```

### TEST-047: Router Starts With CBCL_ADMIN_PUBKEY Set (Example)

```
Technique: Example-based
Steps:
1. Set CBCL_ADMIN_PUBKEY to a valid hex-encoded Ed25519 public key
2. Start router
3. Query registry for "bootstrap-admin"
Expected:  Entry present with public_key == CBCL_ADMIN_PUBKEY, capabilities=[admin],
           status=bootstrap. Audit log contains bootstrap_admin_registered entry.
Linked:    REQ-013
```

### TEST-048: Router Refuses to Start Without CBCL_ADMIN_PUBKEY (Example)

```
Technique: Example-based
Steps:
1. Unset CBCL_ADMIN_PUBKEY
2. Start router
Expected:  Router exits non-zero before accepting any connection; stderr includes
           "CBCL_ADMIN_PUBKEY is required".
Linked:    REQ-013
```

### TEST-049: bootstrap-admin Re-Registered on Restart (Example)

```
Technique: Example-based
Steps:
1. Start router with CBCL_ADMIN_PUBKEY = PK1 → bootstrap-admin registered with PK1
2. Manually set status=revoked on the bootstrap-admin registry entry (simulated)
3. Restart router with CBCL_ADMIN_PUBKEY = PK2 (different key)
Expected:  After restart, bootstrap-admin entry is present with public_key=PK2,
           status=bootstrap; prior revoked state is overwritten.
Linked:    REQ-013
```

### TEST-050: bootstrap-admin Can issue_mnemonic with capabilities=[admin] (Example)

```
Technique: Example-based
Steps:
1. Start router with CBCL_ADMIN_PUBKEY set
2. bootstrap-admin authenticates via standard Ed25519 challenge-response
3. bootstrap-admin calls issue_mnemonic("admin-2", capabilities=[admin])
Expected:  200 {mnemonic}. Pending enrollment entry records capabilities=[admin].
Linked:    REQ-013, REQ-016
```

### TEST-051: Runtime revoke("bootstrap-admin") Returns BOOTSTRAP_ADMIN_IRREVOCABLE (Example)

```
Technique: Example-based
Steps:
1. Start router; bootstrap-admin is registered
2. bootstrap-admin (or any admin) calls revoke("bootstrap-admin") at runtime
Expected:  400 {error: "BOOTSTRAP_ADMIN_IRREVOCABLE"}.
           Registry state for bootstrap-admin is unchanged.
           Audit log contains bootstrap_admin_revoke_rejected entry.
Linked:    REQ-013
```

### TEST-052: Admin-Capability Agent Calls issue_mnemonic (Example)

```
Technique: Example-based
Steps:
1. Enroll admin-Z with capabilities=[admin] (via bootstrap-admin)
2. admin-Z authenticates and calls issue_mnemonic("agent-X", capabilities=[agent])
Expected:  200 {mnemonic}.
Linked:    REQ-016
```

### TEST-053: Non-Admin Calling issue_mnemonic Returns 403 (Example)

```
Technique: Example-based
Steps:
1. Enroll agent-plain with capabilities=[agent]
2. agent-plain authenticates and calls issue_mnemonic("agent-other", capabilities=[agent])
Expected:  403 {error: "INSUFFICIENT_CAPABILITY"}. Audit log entry logged under actor=agent-plain.
Linked:    REQ-016, REQ-013
```

### TEST-054: Downgraded Admin's Session Token Loses Capability on Next Call (Example)

```
Technique: Example-based
Steps:
1. admin-demote authenticates → session_token T (contains sub=admin-demote)
2. bootstrap-admin updates admin-demote's capabilities to [] (removes admin)
3. admin-demote calls issue_mnemonic using token T
Expected:  403 {error: "INSUFFICIENT_CAPABILITY"} — capability is checked on each call
           via AgentRegistry.lookup, not cached in the token.
Linked:    REQ-016, REQ-010a
```

### TEST-055: server_secret Generated on First Start and Persisted (Example)

```
Technique: Example-based
Steps:
1. Start router against an empty secrets store
2. Router generates server_secret, persists it to the configured backend
3. Query the secrets backend for server_secret
Expected:  Entry present; value is 32 bytes of high-entropy CSPRNG output.
Linked:    REQ-014
```

### TEST-056: server_secret Loaded on Restart — No Regeneration (Example)

```
Technique: Example-based
Steps:
1. Start router; server_secret S1 is generated
2. Restart router
3. Compare loaded server_secret against S1
Expected:  Loaded value equals S1. Pending mnemonics from prior run remain verifiable.
Linked:    REQ-014
```

### TEST-057: Router Refuses to Start if server_secret Cannot Be Loaded (Example)

```
Technique: Example-based
Steps:
1. Configure secrets backend; populate server_secret
2. Corrupt the stored value or revoke the router's access
3. Start router
Expected:  Router exits non-zero before accepting connections; stderr includes
           "server_secret could not be loaded".
Linked:    REQ-014
```

### TEST-058: EnrollmentAck Contains router_public_key (Example)

```
Technique: Example-based
Steps:
1. Complete a full enrollment
2. Decrypt EnrollmentAck
Expected:  Plaintext contains router_ed25519_public_key matching the value served
           at GET /auth/v1/router-pubkey.
Linked:    REQ-015, REQ-006
```

### TEST-059: Session Token Signature Verifiable with router_public_key (Example)

```
Technique: Example-based
Steps:
1. Agent obtains session_token (EdDSA JWT) from /auth/v1/verify
2. Fetch router_public_key from /auth/v1/router-pubkey
3. Verify JWT signature using router_public_key
Expected:  Verification succeeds; JWT claims (sub, exp, iat, jti, iss) are well-formed.
Linked:    REQ-015, NFR-007
```

### TEST-060: Auth Verification Throughput (NFR)

```
Technique: Load test
Setup:     500 enrolled agents; each sends valid signed challenges concurrently
Expected:  Ed25519 verify p99 latency ≤ 5 ms; zero verification errors under load
Linked:    NFR-001, OBS-005
```

### TEST-061: SPAKE2 Handshake Latency (NFR)

```
Technique: Performance test
Setup:     Loopback and 100 ms RTT configurations
Expected:  End-to-end 3-round-trip enrollment completes in ≤ 200 ms on loopback and
           ≤ 800 ms at 100 ms RTT.
Linked:    NFR-002, OBS-006
```

### TEST-062: Registry Lookup Latency at 100k Entries (NFR)

```
Technique: Performance test
Setup:     Load 100,000 agent entries into the registry
Expected:  AgentRegistry.lookup p99 ≤ 1 ms across 10,000 sampled queries
Linked:    NFR-003, OBS-005
```

---

## 10. Observability

### OBS-001: Key Generation Events

```
Signal type: Structured log event
Event name:  agent_key_generated
Fields:      agent_id, public_key_hex, timestamp
Note:        Private key NEVER logged. Public key logged for audit traceability.
Linked:      REQ-001, REQ-012
```

### OBS-002: Mnemonic Lifecycle Events

```
Signal type: Structured log event
Event names: mnemonic_issued, mnemonic_consumed, mnemonic_expired, mnemonic_revoked
Fields:      agent_id, event_type, timestamp, admin_id (for issued/revoked)
Note:        Mnemonic value NEVER logged — only its HMAC-derived identity is referenced internally.
Linked:      REQ-002, REQ-003, REQ-004, REQ-012
```

### OBS-003: Enrollment Events

```
Signal type: Structured log + metric counter
Event names: enrollment_started, enrollment_succeeded, enrollment_failed
Fields:      agent_id, timestamp, outcome, error_code (if failed)
Metric:      enrollment_attempts_total{outcome=success|failure, error_code}
Histogram:   enrollment_duration_ms (for NFR-002)
Linked:      REQ-005, REQ-006, REQ-007, NFR-002
```

### OBS-004: Auth Events

```
Signal type: Structured log + metric counters
Event names: auth_challenge_issued, auth_succeeded, auth_failed, agent_revoked
Fields:      agent_id, challenge_id (where applicable), timestamp, outcome, error_code
Metric:      auth_attempts_total{outcome, error_code}
             revocations_total
Histogram:   auth_verification_duration_ms (for NFR-001)
Gauge:       revocation_propagation_latency_ms (for NFR-008)
Linked:      REQ-008, REQ-009, REQ-010, NFR-001, NFR-008
```

### OBS-005: Registry Metrics

```
Signal type: Metric
Histogram:   registry_lookup_duration_ms (for NFR-003)
Gauge:       registry_active_agents_total
             registry_revoked_agents_total
Linked:      NFR-003
```

---

## 11. Threat Model Summary

| # | Threat | Category | Impact | Mitigating Control | Control REQ |
| --- | --- | --- | --- | --- | --- |
| T1 | Passive eavesdrop of enrollment exchange | Confidentiality | SPAKE2 session key recovery | SPAKE2 ensures passive observer cannot derive session key | REQ-005 |
| T2 | MITM during SPAKE2 | Integrity | Key substitution | MAC exchange fails if attacker doesn't know password | REQ-005 |
| T3 | Phrase interception → key substitution | Identity | Attacker intercepts phrase, enrolls own public key under target agent_id before legitimate agent | **Accepted risk** (ADR-007): legitimate agent gets MNEMONIC_CONSUMED, alerts admin, who revokes and re-enrolls. Attack is detectable, not silent. Mitigation: admin confirms enrollment success with agent operator. | ADR-007 |
| T4 | Phrase brute-force (online) | Auth bypass | Valid enrollment with guessed phrase | Rate limit ≤ 5 attempts / 10 min per agent_id; 1-hour window → ~3.5×10⁻⁹ success probability | NFR-005 |
| T5 | Mnemonic brute-force (offline) | Auth bypass | — | Not possible: SPAKE2 requires online interaction with router | REQ-005 |
| T6 | Replay of recorded auth signature | Auth bypass | Session hijack | Per-request challenge nonce; single-use challenge; timestamp window | REQ-008, REQ-009 |
| T7 | Ed25519 private key theft | Impersonation | All future requests can be forged | Key rotation via fresh enrollment; revocation; detection via anomalous auth patterns | REQ-010, REQ-011 |
| T8 | Registry tampering | Privilege escalation | Attacker substitutes their key for another agent's | Registry write requires SPAKE2 enrollment completion; append-only audit log | REQ-007, REQ-012 |
| T9 | Side-channel timing on SPAKE2 verify | Key recovery | Password bits leaked via timing | Constant-time MAC comparison; Ristretto255 avoids variable-time scalar mult | REQ-005 |
| T10 | Audit log tampering | Repudiation | Enrollment/revocation events erased | HMAC-chained append-only log (REQ-012); tampering detected on next entry's MAC verification | REQ-012 |
| T11 | Bootstrap admin private key compromise | Privilege escalation | Attacker has permanent admin access; may enroll backdoor agents that survive key rotation | **Partially mitigated**: revoke + restart with new CBCL_ADMIN_PUBKEY; audit registry for agents enrolled by bootstrap-admin during compromise window; use HSM or hardware key for bootstrap key. **Residual risk**: agents enrolled by attacker before detection persist in registry and must be individually identified and revoked. Recommend short session TTL for admin operations. | ADR-008, REQ-013 |

---

## 12. Open Questions (Require Stakeholder Resolution Before `approved`)

~~**Admin authentication model.**~~ Resolved: ADR-008 (REQ-013). Bootstrap admin via `CBCL_ADMIN_PUBKEY` env var.

~~**Session token format.**~~ Resolved: NFR-007, CON-006. EdDSA JWT (RFC 8037) signed with router's Ed25519 private key; claims: sub, exp, jti, iat, iss.

~~**Router Ed25519 identity.**~~ Resolved: REQ-015. Router keypair generated at first init, persisted to secrets store, public key published at `GET /auth/v1/router-pubkey`.

1. **Mnemonic delivery channel specification.** This spec says "out-of-band, secure channel" but does not specify what channels are acceptable. Should the router provide a secure in-band delivery option (e.g., encrypted envelope to a previously enrolled admin agent)?

2. **Cluster revocation propagation.** ADR-005 and NFR-008 mention clustered deployments but the mechanism is unspecified. Mnesia distributed replication, a pub/sub broadcast, or explicit node notification?

3. **Richer capabilities model.** REQ-016 gates admin APIs on a single `admin` capability. Future needs may require finer-grained capabilities (`enroll`, `revoke`, `list`, `read-only`, per-namespace admin). Defer to SPEC-006 or a new SPEC-008?

---

*This document is status `draft`. It advances to `approved` when all open questions are resolved, the Phase 1–2 quality gates in `plans/crypto-agent-auth.spl` are closed, and the Tier 1 adversarial review is signed off by the security agent and a human domain expert.*
