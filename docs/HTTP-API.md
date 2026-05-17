# HTTP + WebSocket API

Reference for the public endpoints exposed by `cbcl-router`. The auth and admin surfaces (`/auth/v1/*`, `/admin/v1/*`) are documented separately in [AGENT-AUTH.md](AGENT-AUTH.md).

| Endpoint | Method | Handler |
|---|---|---|
| `/ingress/v1/messages` | `POST` | `cbcl-ingress-handler.lfe` |
| `/receipts/v1/:receipt_id` | `GET` | `cbcl-receipt-handler.lfe` (with `/receipts/:receipt_id` alias for back-compat) |
| `/agent/v1` | `GET` (WebSocket upgrade) | `cbcl-agent-ws.lfe` |
| `/healthz` | `GET` | `cbcl-health-handler.lfe` |
| `/readyz` | `GET` | `cbcl-health-handler.lfe` |
| `/metrics` | `GET` | Prometheus exposition (`cbcl-auth-shell-metrics-handler`) |

The router listens on port `18080` by default (`config/sys.config` → `http_port`, overridable via `CBCL_HTTP_PORT`).

### Error body (RFC 7807 problem+json)

All JSON error responses share this shape (`Content-Type: application/problem+json`):

```json
{
  "type":   "https://cbcl.dev/problems/<slug>",
  "status": 400,
  "detail": "<reason>"
}
```

The `<slug>` for each endpoint is enumerated in the per-endpoint sections below.

## `POST /ingress/v1/messages`

Producer entry point. Authenticates the caller, parses the CBCL body, persists the ask to the receipt log, and asynchronously dispatches it to a matching agent.

**Headers**

- `Authorization: Bearer shr_<key-id>.<secret>` — required. Shared-secret bearer; principal is resolved from the key-id (`config/sys.config` → `shared_secret_keys`).
- `Content-Type: application/cbcl` — recommended. Body is raw canonical CBCL bytes.
- `Idempotency-Key: <client-chosen-token>` — optional but **strongly recommended**. Enables safe retry on network failure (see [Idempotent submission](#idempotent-submission) below). Value: 1–255 bytes, printable ASCII (0x21–0x7E) only.

**Body**

Raw CBCL bytes — a `(lang <dialect> (<performative> @router "<verb>" :kw val …))` frame. No JSON wrapper.

**Response — `202 Accepted`** (`Content-Type: application/json`)

Always carries:

- `Location: /receipts/v1/<receipt_id>` — RFC 7231 §6.3.3 canonical reference to the receipt resource.

Under V1, no long-cache `Cache-Control` header is emitted. The receipt log is in-memory ETS and evaporates on router restart; advertising a 24h cache hint over an until-restart store would be dishonest. Producer SDKs MAY apply their own short-lived local caching policy. The header reappears once durable receipt-log storage lands.

| Field | Type | Notes |
|---|---|---|
| `receipt_id` | string | Format `rcp-<16 hex chars>` (8 random bytes hex-encoded). Durable identifier for the whole conversation. |
| `seq` | integer | Sequence number of this row in the receipt log. Always `0` for the initial ask. |
| `status` | string | The receipt's current state. One of `"dispatched"` (in flight with an agent), `"terminal"` (a reply or error has been written), or `"pending"` (received but no agent dispatched yet — reachable only via future capacity-pending paths; not produced under V1's synchronous-dispatch architecture). For meta requests (`teach`/`query`), status is `"terminal"` because the synthetic reply is written synchronously. |
| `capability` | string | Derived `<dialect>:<verb>` the dispatcher matched on. `null` if the receipt is in a state where the capability cannot be authoritatively recovered. |
| `dispatched_to` | string\|null | Agent-id that received the ask. `null` for meta requests (no agent dispatch) and for receipts never successfully dispatched. Survives transition to terminal state. |
| `idempotent_replay` | boolean | `false` if the receipt was newly created by this request. `true` if the response is a same-principal retry against an existing receipt (see [Idempotent submission](#idempotent-submission)). |

```json
{
  "receipt_id":         "rcp-76F1A2AA06581E8D",
  "seq":                0,
  "status":             "dispatched",
  "capability":         "elf:echo",
  "dispatched_to":      "echo-1",
  "idempotent_replay":  false
}
```

The reply is asynchronous — poll `GET /receipts/v1/:receipt_id` to retrieve it.

**Error responses (`application/problem+json`)**

| Status | `type` slug | Cause |
|---|---|---|
| 400 | `malformed-cbcl` | Body failed parser |
| 400 | `no-dialect` | Frame is not dialect-wrapped (`lang …`) |
| 400 | `no-content` | Performative content slot is missing |
| 400 | `verb-not-string` | Verb is not a string literal |
| 400 | `invalid-idempotency-key` | `Idempotency-Key` header present but malformed (empty, > 255 bytes, or contains non-printable / non-ASCII bytes) |
| 401 | `unauthorized` | Missing or invalid bearer |
| 403 | `forbidden` | Authz reject (principal not allowed for this capability) |
| 405 | `method-not-allowed` | Anything but `POST` |
| 409 | `idempotency-key-conflict` | `Idempotency-Key` already used by a *different* principal. The response body is intentionally minimal — `{type, status, title}` only — and does not disclose any information about the existing receipt. |
| 429 | `capacity-exceeded` | No agent advertising the requested dialect has spare capacity |
| 500 | `internal` | Unexpected dispatcher / storage error |
| 503 | `claim-retry-exhausted` | Transient idempotency-claim retry exhausted (reserved for future retention-pressure paths; unreachable under V1's no-eviction storage). Retry with backoff. |

### Idempotent submission

The router accepts the standard `Idempotency-Key` header (per the IETF [Idempotency-Key Header](https://datatracker.ietf.org/doc/draft-ietf-httpapi-idempotency-key-header/) draft). Producers that supply this header get at-most-once execution semantics with at-least-once submission semantics — a retry across a transient failure (network blip, 5xx, ambiguous timeout) returns the *same* receipt without re-dispatching the work.

**Semantics:**

- **Fresh submission** (first time a given `Idempotency-Key` is seen from a principal): `202 Accepted` with `idempotent_replay: false`. The receipt is created and the ask is dispatched normally.
- **Same-principal retry** (same key submitted again by the same principal): `202 Accepted` with `idempotent_replay: true` and the *same* `receipt_id` as the original. The `status` field reflects the receipt's current state (may have advanced past `"pending"` if dispatch progressed). The retry's body is not re-persisted; no second dispatch is triggered.
- **Cross-principal collision** (same key from a *different* principal): `409 Conflict`. The response body is constant — it does not disclose the original receipt's id, principal, or state — so the endpoint cannot be used to enumerate other producers' receipts.

**Recipe for producers:**

```python
import uuid
import time
import requests

URL          = "http://router.example/ingress/v1/messages"
AUTH_HEADER  = "Bearer shr_my-key.my-secret"
REQUEST_BODY = b'(lang elf (ask @router "echo" :text "hello"))'

idempotency_key = str(uuid.uuid4())                   # one token per logical request
backoff_seconds = 0.5

while True:
    response = requests.post(
        URL,
        headers={
            "Authorization":   AUTH_HEADER,
            "Content-Type":    "application/cbcl",
            "Idempotency-Key": idempotency_key,
        },
        data=REQUEST_BODY,
        timeout=5,
    )
    if response.status_code == 202:
        result = response.json()
        receipt_id = result["receipt_id"]              # stable across retries
        if result["idempotent_replay"]:
            # Router already saw this key — work is already in flight or finished
            print(f"replay of {receipt_id} in state {result['status']}")
        else:
            print(f"accepted as {receipt_id}, dispatched to {result['dispatched_to']}")
        break
    elif response.status_code in (429, 500, 502, 503, 504):
        time.sleep(backoff_seconds)
        backoff_seconds = min(backoff_seconds * 2, 10)
        continue
    elif response.status_code == 409:
        raise Exception("Idempotency-Key collision — choose a fresh key")
    else:
        raise Exception(f"submission failed: {response.status_code} {response.text}")
```

**Validation rules** (REQ-001):

- Length 1–255 bytes.
- Bytes in the range 0x21–0x7E inclusive (printable ASCII, no whitespace, no control characters).
- Recommended: random tokens (UUIDv4, ULID, base64-encoded 256-bit random). Counter-style keys (`req-1`, `req-2`) work but risk cross-producer collisions returning unnecessary 409s.

**Caching:** under V1's in-memory storage, no long-cache `Cache-Control` header is emitted (see the response section above). Producer SDKs MAY cache the `(Idempotency-Key → 202 response)` mapping locally for short windows, but MUST NOT assume the router will honour the key across its own restarts. Durable retention is the subject of a follow-up substrate spec.

**Example**

```bash
curl -fsS -X POST http://127.0.0.1:18080/ingress/v1/messages \
  -H "Authorization: Bearer shr_dev-bridge.change-me" \
  -H "Content-Type: application/cbcl" \
  --data-binary '(lang elf (ask @router "echo" :text "hello fleet"))'
```

## `GET /receipts/v1/:receipt_id`

(Also reachable at the unversioned alias `/receipts/:receipt_id` for back-compat with pre-SPEC-011 clients. New code should use the `/v1/` path; the `Location` header on every ingress 202 points there.)

Returns the full message sequence for a receipt — ask, any progress frames, and the terminal reply or error — as newline-delimited canonical CBCL.

**Response — `200 OK`, `Content-Type: application/cbcl`**

```
(lang elf (ask @router "echo" :text "hello fleet" :thread "rcp-…"))
(lang elf (reply @router "ok" :thread "rcp-…" :text "echo: hello fleet"))
```

Rows are ordered by `seq`. Empty body and a 404 are distinct: an empty body means the receipt exists with zero non-ask rows (only the original ask was logged); a 404 means the receipt-id is unknown.

**Error responses (`application/problem+json`)**

| Status | `type` slug | Cause |
|---|---|---|
| 404 | `receipt-not-found` | Unknown receipt-id |
| 500 | — | Storage backend failure |

**Example**

```bash
curl -fsS http://127.0.0.1:18080/receipts/v1/rcp-76F1A2AA06581E8D
```

## `GET /agent/v1` — WebSocket

Persistent connection for agents. Each WebSocket is one BEAM process; on disconnect that process dies and the dispatcher learns via registry monitor.

**Upgrade headers**

- `Authorization: Bearer shr_<key-id>.<secret>` — required. Validated before the upgrade; a `401` is returned without upgrading on failure.

**Frames**

All frames are CBCL bytes. Text frames are accepted for dev convenience; production should use binary.

**Lifecycle**

1. **Hello (agent → router).** First frame must register the agent and advertise the dialects it can perform:
   ```
   (lang cbcl-router (tell @router "hello" :agent-id "echo-1" :dialects ("elf")))
   ```
   The `:capabilities` field (pre-SPEC-009) is silently ignored.

2. **Dispatch (router → agent).** When a producer's ask matches an advertised dialect, the router forwards the original frame to the agent verbatim:
   ```
   (lang elf (ask @router "echo" :text "hello fleet" :thread "rcp-…"))
   ```

3. **Reply / error / progress (agent → router).** The agent answers using the `:thread` from the dispatched frame:
   ```
   (lang elf (reply @router "ok" :thread "rcp-…" :text "echo: hello fleet"))
   ```
   `reply` and `error` are terminal; `progress` is non-terminal and may repeat.

4. **Meta frames (agent → router).** SPEC-009 dialect distribution operations:
   ```
   (meta (teach @router (define <name> (cbcl) @author)))
   (meta (query (speak? <name>)))
   (meta (query (list)))
   (meta (subscribe (speak? <pattern>)))
   (meta (unsubscribe))
   ```
   `teach`, `query`, and `query (list)` get a synchronous reply on the same connection. `subscribe` / `unsubscribe` are silent.

5. **Push (router → agent).** Agents subscribed to a pattern receive matching teaches as they happen:
   ```
   (meta (teach @<agent-id> (define <name> (cbcl) @author)))
   ```

A malformed frame elicits an error frame (`(lang cbcl-router (error @router "<reason>"))`) but does not close the connection. Disconnect at any time is safe — in-flight work is the dispatcher's problem (SPEC-001 REQ-011, not yet implemented).

For the client side of this protocol, see [`hark`](https://codeberg.org/anuna/hark) — its daemon owns the WebSocket and its README documents the agent-side flow in detail. For a minimal example, see `scripts/echo_agent.py`.

## `GET /healthz`

Liveness probe. Returns `200` with `{"status":"ok"}` if the process is up. Never returns 503; only relevant to the orchestrator's process-death detection.

## `GET /readyz`

Readiness probe. Returns `200` with `{"status":"ready"}` once the dispatcher is registered, otherwise `503` with `{"status":"not-ready"}`. Used by Fly for traffic gating.

The readiness predicate is currently just `is_pid(whereis('cbcl-dispatcher'))` — a placeholder. JWKS first-fetch and migration completion are intended additional gates (see `cbcl-health-handler.lfe`).

## `GET /metrics`

Prometheus exposition. Counters and histograms for ingress submissions, dispatch outcomes, auth-shell operations, and registry size. No auth (the listener should be reachable only from the metrics scraper's network).

---

For the auth-shell surfaces (`/auth/v1/*`, `/admin/v1/*`) — challenge issuance, signed-challenge verification, mnemonic-based enrolment, agent listing and revocation — see [AGENT-AUTH.md](AGENT-AUTH.md).
