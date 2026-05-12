# HTTP + WebSocket API

Reference for the public endpoints exposed by `cbcl-router`. The auth and admin surfaces (`/auth/v1/*`, `/admin/v1/*`) are documented separately in [AGENT-AUTH.md](AGENT-AUTH.md).

| Endpoint | Method | Handler |
|---|---|---|
| `/ingress/v1/messages` | `POST` | `cbcl-ingress-handler.lfe` |
| `/receipts/:receipt_id` | `GET` | `cbcl-receipt-handler.lfe` |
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
- `Idempotency-Key: <client-chosen-id>` — optional. Echoed in receipt metadata; not yet enforced for dedupe.

**Body**

Raw CBCL bytes — a `(lang <dialect> (<performative> @router "<verb>" :kw val …))` frame. No JSON wrapper.

**Response — `202 Accepted`** (`Content-Type: application/json`)

| Field | Type | Notes |
|---|---|---|
| `receipt_id` | string | Format `rcp-<16 hex chars>` (8 random bytes hex-encoded). Durable identifier for the whole conversation. |
| `seq` | integer | Sequence number of this row in the receipt log. Always `0` for the initial ask. |
| `status` | string | Always `"pending"` on this endpoint — the dispatch is asynchronous. |
| `capability` | string | Derived `<dialect>:<verb>` the dispatcher matched on. |
| `dispatched_to` | string | Agent-id that received the ask. |

```json
{
  "receipt_id":    "rcp-76F1A2AA06581E8D",
  "seq":           0,
  "status":        "pending",
  "capability":    "elf:echo",
  "dispatched_to": "echo-1"
}
```

The reply is asynchronous — poll `GET /receipts/:receipt_id` to retrieve it.

**Error responses (`application/problem+json`)**

| Status | `type` slug | Cause |
|---|---|---|
| 400 | `malformed-cbcl` | Body failed parser |
| 400 | `no-dialect` | Frame is not dialect-wrapped (`lang …`) |
| 400 | `no-content` | Performative content slot is missing |
| 400 | `verb-not-string` | Verb is not a string literal |
| 401 | `unauthorized` | Missing or invalid bearer |
| 403 | `forbidden` | Authz reject (principal not allowed for this capability) |
| 405 | `method-not-allowed` | Anything but `POST` |
| 429 | `capacity-exceeded` | No agent advertising the requested dialect has spare capacity |
| 500 | `internal` | Unexpected dispatcher / storage error |

**Example**

```bash
curl -fsS -X POST http://127.0.0.1:18080/ingress/v1/messages \
  -H "Authorization: Bearer shr_dev-bridge.change-me" \
  -H "Content-Type: application/cbcl" \
  --data-binary '(lang elf (ask @router "echo" :text "hello fleet"))'
```

## `GET /receipts/:receipt_id`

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
curl -fsS http://127.0.0.1:18080/receipts/rcp-76F1A2AA06581E8D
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
