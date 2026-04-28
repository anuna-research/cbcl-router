# Agent authentication operator guide

Walkthrough for using the SPEC-007 cryptographic agent auth system end-to-end:
how to bootstrap a fresh router, issue a SPAKE2 enrollment invite, enrol an
agent, and use the resulting Ed25519 keypair to authenticate against the
router on every subsequent request.

This guide is the *operator's* view. The protocol-level reference is
[`specs/SPEC-007-crypto-agent-auth.md`](../specs/SPEC-007-crypto-agent-auth.md).

> **Stage:** the system is implemented and unit-tested. It has **not** been
> through Tier 1 adversarial review or human cryptographer sign-off. Do not
> deploy to anything you care about yet.

## Roles

- **Bootstrap admin** — registered at startup from the `CBCL_ADMIN_PUBKEY`
  env var. Authenticates via the standard challenge-response flow; never
  enrols. Use it to create further admins or agents.
- **Admin** — can call every endpoint under `/admin/v1`. Issues mnemonics,
  revokes agents, lists the registry. Requires `capabilities: ["admin"]`.
- **Agent** — holds an Ed25519 keypair, authenticates via challenge-response,
  receives a JWT for subsequent API calls.

## Endpoints

```
GET  /auth/v1/challenge?agent_id=<id>     issue an Ed25519 challenge
POST /auth/v1/verify                      verify the signed challenge → JWT
GET  /auth/v1/router-pubkey               router's Ed25519 public key
GET  /auth/v1/enroll/initiate             WebSocket SPAKE2 enrollment

POST /admin/v1/mnemonic                   issue an enrollment mnemonic
POST /admin/v1/revoke                     revoke an agent
GET  /admin/v1/agents                     list registered agents
```

All endpoints return `application/json`.

## 0. Bootstrap the router

Generate an Ed25519 keypair locally — this becomes the bootstrap admin:

```bash
# 32 random bytes → seed → keypair
openssl rand -hex 32 > admin-seed.hex
# Derive the public key (any Ed25519 library; libsodium's
# `crypto_sign_seed_keypair` produces the same 32-byte pubkey we expect):
python3 - <<'PY'
import binascii, sys
from nacl.signing import SigningKey
seed = bytes.fromhex(open("admin-seed.hex").read().strip())
sk = SigningKey(seed)
print("PUBKEY_HEX:", binascii.hexlify(bytes(sk.verify_key)).decode())
print("KEEP THIS SEED:", binascii.hexlify(seed).decode())
PY
```

Set the env var and start the router:

```bash
export CBCL_ADMIN_PUBKEY=<64-hex-chars>
rebar3 shell
# or, in production: bin/cbcl_router foreground
```

On first start the router:
- generates a 32-byte `server_secret` and writes it to
  `apps/cbcl_router/priv/server-secret.bin` with mode 0600 (REQ-014). **This
  file is per-deployment; never commit it.**
- registers `bootstrap-admin` in the agent registry with `capabilities:
  ["admin"]`, public key = `CBCL_ADMIN_PUBKEY` (REQ-013, ADR-008).

The bootstrap admin's `agent_id` is the literal string `"bootstrap-admin"`.

## 1. Authenticate as the bootstrap admin

### 1a. Get a challenge

```bash
curl -s "http://router/auth/v1/challenge?agent_id=bootstrap-admin"
# {
#   "challenge_id": "<base64url, 16 bytes raw>",
#   "nonce":        "<64 hex chars, 32 bytes raw>",
#   "expires_at":   1730000000      // Unix seconds, +60s from now
# }
```

### 1b. Sign and verify

The signed bytes are `nonce_bytes ‖ timestamp_be64 ‖ agent_id_utf8`:

```python
import time, base64, binascii, requests
from nacl.signing import SigningKey

resp = requests.get("http://router/auth/v1/challenge",
                    params={"agent_id": "bootstrap-admin"}).json()
nonce = bytes.fromhex(resp["nonce"])
ts    = int(time.time())
agent = b"bootstrap-admin"

msg = nonce + ts.to_bytes(8, "big") + agent
sig = SigningKey(seed).sign(msg).signature                # 64 bytes
sig_b64 = base64.urlsafe_b64encode(sig).rstrip(b"=").decode()

verify = requests.post("http://router/auth/v1/verify", json={
    "challenge_id": resp["challenge_id"],
    "timestamp":    ts,
    "signature":    sig_b64,
}).json()

# {
#   "token":       "<EdDSA JWT, ~250-300 chars>",
#   "agent_id":    "bootstrap-admin",
#   "expires_at":  1730003600
# }
TOKEN = verify["token"]
```

The `signature` field is **base64** (standard or url-safe, with or without
padding). The `timestamp` must be within ±30 seconds of the router clock —
sync your client (`ntpdate`, `chronyc`, etc.) or `/verify` returns 401
`TIMESTAMP_STALE`.

Use the JWT as a Bearer token on subsequent admin requests:

```
Authorization: Bearer <TOKEN>
```

## 2. Issue a SPAKE2 enrollment invite

The bootstrap admin (or any other admin) creates a one-time mnemonic for a
new agent. The 3-word phrase is the SPAKE2 password — share it with the
intended agent operator out of band (Signal, password manager, etc.). The
router only stores an HMAC of the phrase plus the issued metadata.

```bash
curl -s -X POST http://router/admin/v1/mnemonic \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
        "agent_id":     "alice-laptop",
        "ttl_seconds":  3600,
        "rotation":     false,
        "capabilities": ["agent"]
      }'
# {
#   "mnemonic":   ["abandon", "ability", "able"],
#   "agent_id":   "alice-laptop",
#   "expires_at": 1730003600
# }
```

Body fields:

| field | type | required | default | notes |
|---|---|---|---|---|
| `agent_id` | string | yes | — | unique identifier |
| `ttl_seconds` | int | no | 3600 | 900 ≤ ttl ≤ 86400 |
| `rotation` | bool | no | `false` | set `true` to re-enrol an existing `agent_id` (REQ-011) |
| `capabilities` | string[] | no | `["agent"]` | known: `"agent"`, `"admin"` |

To mint a delegated admin: `"capabilities": ["admin"]`. To rotate a key for
an existing agent_id: `"rotation": true`.

Per-admin rate limit: 20 issuances per hour by default (NFR-005). Tune via
`{cbcl_router, [{issue_mnemonic_rate_limit, N}]}` in `sys.config`. Hitting
the limit returns 429 `RATE_LIMITED`.

## 3. Agent enrolment (SPAKE2 over WebSocket)

The agent connects to `wss://router/auth/v1/enroll/initiate` and runs a
6-frame SPAKE2 handshake. Each frame is a JSON object; binary payloads are
base64-encoded.

```
Frame 1  Agent  → Router  spake2_init      {agent_id, phrase, msg_a}
Frame 2  Router → Agent   spake2_resp      {msg_b}
Frame 3  Agent  → Router  agent_confirm    {mac_a}
Frame 4  Router → Agent   router_confirm   {mac_b}                — after consume CAS
Frame 5  Agent  → Router  enroll_payload   {ciphertext}
Frame 6  Router → Agent   enroll_ack       {ciphertext}           — connection closes 1000
```

**`phrase`** in Frame 1 is the 3-word list from `/admin/v1/mnemonic`. The
router needs it to derive its SPAKE2 password scalar; the mnemonic-store
keeps only the HMAC identity. This is a known deviation from a pure SPAKE2
deployment — see SPEC-007 §CON-006 for the threat model and ADR-007.

**`enroll_payload`** ciphertext is `AEAD-Encrypt(K, "cbcl-enrollment-payload-v1", plaintext)`
where `K` is the SPAKE2 session key and the plaintext is:

```
<<AgentIdLen:16/big, AgentId:AgentIdLen/binary,
  PubKey:32/binary,
  Timestamp:64/big-signed,
  PoP:64/binary>>
```

`PoP` (proof-of-possession) is `Ed25519.sign(sk, "cbcl-enrollment-pop" ‖ agent_id ‖ SHA256(K))`.
This proves the agent holds the private key matching the registered
public key, defending against an attacker who learned the phrase but
doesn't have the agent's keypair (ADR-007).

**Idle timeout:** 10 seconds at any frame. The router closes with code 1000
on success or after an error frame.

A reference Python client lives in `scripts/enrol-agent.py` (TODO — file an
issue if you want this; the existing test suite under
`apps/cbcl_router/test/cbcl-auth-shell-enrollment-path-tests.lfe` is a
worked-out reference in LFE).

After Frame 6 the agent has a registered Ed25519 public key and can
authenticate via §1's challenge-response flow.

## 4. Revoke an agent

```bash
curl -s -X POST http://router/admin/v1/revoke \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"agent_id": "alice-laptop"}'
# {"agent_id": "alice-laptop", "status": "revoked"}
```

Revocation:

- marks the registry entry as `revoked`
- invalidates **every** outstanding session token for that agent (`session-token:revoke_all_for_agent/1`)
- revokes any pending mnemonics still issued for the agent
- the next authenticated request from any of those tokens is rejected with
  403 `AGENT_REVOKED` within the propagation window (REQ-010a — 1 second
  on the same node, longer in distributed deploys)

The `bootstrap-admin` is **irrevocable at runtime** (ADR-008). To demote it,
remove `CBCL_ADMIN_PUBKEY` from the environment and restart.

## 5. List agents

```bash
curl -s -H "Authorization: Bearer $TOKEN" http://router/admin/v1/agents
# {
#   "agents": [
#     {"agent_id": "bootstrap-admin", "public_key": "<hex>", "status": "active",  "enrolled_at": 0},
#     {"agent_id": "alice-laptop",    "public_key": "<hex>", "status": "active",  "enrolled_at": 1730000000},
#     {"agent_id": "old-key",         "public_key": "<hex>", "status": "revoked", "enrolled_at": 1729000000}
#   ]
# }
```

## Error codes

| HTTP | code | when |
|---|---|---|
| 400 | `MISSING_FIELDS` | required JSON field absent |
| 400 | `BAD_TIMESTAMP` | non-integer or > 2^64 |
| 400 | `BAD_SIGNATURE` | not valid base64 |
| 400 | `BAD_SIGNATURE_LENGTH` | decoded sig isn't 64 bytes |
| 400 | `BAD_CHALLENGE_ID` | not valid base64url |
| 400 | `BAD_JSON` | request body isn't valid JSON |
| 401 | `UNAUTHORIZED` | missing or invalid Bearer token |
| 401 | `TOKEN_EXPIRED` | JWT exp claim in the past |
| 401 | `SIGNATURE_INVALID` | Ed25519 verify failed |
| 401 | `TIMESTAMP_STALE` | \|ts - now\| > 30s on /verify |
| 403 | `AGENT_REVOKED` | bound agent_id is revoked |
| 403 | `INSUFFICIENT_CAPABILITY` | agent lacks `admin` for /admin endpoints |
| 404 | `NOT_FOUND` | unknown route |
| 404 | `CHALLENGE_NOT_FOUND` | challenge_id doesn't match an issued challenge |
| 404 | `AGENT_NOT_REGISTERED` | bound agent_id not in registry |
| 409 | `CHALLENGE_CONSUMED` | challenge already used (single-use) |
| 409 | `ISSUE_FAILED` | mnemonic-store rejected (e.g. agent_already_enrolling without rotation flag) |
| 410 | `CHALLENGE_EXPIRED` | challenge older than 60s |
| 429 | `RATE_LIMITED` | issue_mnemonic budget hit (admin) or enroll_fail saturated (agent) |

WebSocket-level errors during enrolment use the same code names in
the `error` frame, e.g. `MNEMONIC_NOT_FOUND`, `MNEMONIC_EXPIRED`,
`MNEMONIC_CONSUMED`, `MNEMONIC_RATE_LIMIT_REVOKED`,
`MAC_VERIFICATION_FAILED`, `PAYLOAD_TAMPERED`, `TIMESTAMP_STALE`,
`POP_INVALID`.

## Operator notes

### server_secret

Generated on first start, persisted to `apps/cbcl_router/priv/server-secret.bin`.
Per-deployment — never commit it. **Rotation invalidates all pending
mnemonics and starts a fresh audit-log chain** (SPEC-007 §REQ-014):

```
1. Stop the router.
2. Write a final 'server_secret_rotated' audit entry under the OLD k_audit
   with the current prev_entry_mac (manual; no helper script yet).
3. Replace priv/server-secret.bin (delete it; the next start will generate fresh).
4. Restart.
5. Re-issue any pending mnemonics that were live before rotation —
   their HMAC identities are no longer verifiable under the new k_mnemonic.
```

### Persistence

The agent registry, mnemonic store, and audit log run on Mnesia
`disc_copies` tables under `Mnesia.<nodename>` in the working dir.

> **`rebar3 eunit` falls back to `ram_copies`** because tests run under
> `nonode@nohost` (Mnesia refuses to create a disc schema for the
> anonymous node). Real releases run with a node name from the rel script,
> get a disc schema, and survive restarts.

### Rate limit budgets

| scope | window | budget | cooldown |
|---|---|---|---|
| `issue_mnemonic` (per admin) | 1 hour | 20 | none |
| `enroll_fail` (per agent) | 10 min | 5 | 15 min |
| `system_enroll_fail` (global) | 1 min | 100 | none |

Hitting `enroll_fail` also marks every pending mnemonic for that agent_id
as `rate_limit_revoked` (NFR-005) — the same phrase can't be retried
after the sliding window clears.

### DoS / edge

The router protects the password under realistic attack budgets, but it does
**not** implement per-IP rate limiting. Deploy behind a TLS edge (Cloudflare,
fly.io's load balancer, nginx with `limit_req`) that handles per-source
throttling. A direct internet exposure is vulnerable to:

- WebSocket connection-slot exhaustion (raise Cowboy `max_connections`)
- `/auth/v1/challenge` flood filling the challenge ETS table (60s sweeper
  catches up but RAM grows in the meantime)
- Bad-Bearer flood on `/admin/*` (each rejection costs a JWT verify +
  registry lookup)

The system-wide `system_enroll_fail` counter at 100/min limits SPAKE2
crypto-work to a sustainable level, so the *enrollment* path is
self-limiting after the first minute of attack.

## Reference

- Protocol-level spec: `specs/SPEC-007-crypto-agent-auth.md`
- Plan / TODO state: `plans/crypto-agent-auth-impl.spl`
- LFE source:
  - pure: `apps/cbcl_router/src/crypto_core/`
  - effectful: `apps/cbcl_router/src/auth_shell/`
- Tests (worked-out reference flows):
  - `apps/cbcl_router/test/cbcl-auth-shell-enrollment-path-tests.lfe`
  - `apps/cbcl_router/test/cbcl-integration-e2e-tests.lfe`
