# Deploying cbcl-lfe-router to Fly.io

One-binary-one-container deploy on Fly. Single machine is plenty for
small-business fleet sizes (hundreds of WebSocket agents on a 512MB
box is comfortably within BEAM's operating range).

Cloudflare sits in front for DNS + TLS (optional; Fly terminates TLS
on its edge natively too).

## Prerequisites

- A Fly.io account with payment on file (first ~$5/month is free-tier).
- `flyctl` CLI installed: `curl -L https://fly.io/install.sh | sh`
- Logged in: `fly auth login`
- Docker running locally (used for remote build fallback if Fly's
  builder is unavailable).

## First-time setup

```bash
cd /path/to/cbcl-lfe-router

# 1. Launch the app (creates it on Fly, DOES NOT deploy).
#    Accept the existing fly.toml when prompted.
fly launch --no-deploy

# 2. Generate a production shared secret and store it.
#    Rotate later by re-running this with a new secret.
python3 - <<'PY' > /tmp/cbcl-secrets.json
import secrets, json
keys = [
    {
        "key_id":       "prod-bridge",
        "secret":       secrets.token_urlsafe(32),
        "principal_id": "svc:prod-bridge",
        "scopes":       ["ingress:submit"],
    },
    {
        "key_id":       "prod-agent",
        "secret":       secrets.token_urlsafe(32),
        "principal_id": "svc:prod-agent",
        "scopes":       ["agent:connect", "agent:reply"],
    },
]
print(json.dumps(keys))
PY

# Eyeball the secrets (they are only shown once).
cat /tmp/cbcl-secrets.json

# Commit them to Fly's secret store.
fly secrets set CBCL_SECRETS_JSON="$(cat /tmp/cbcl-secrets.json)"

# Shred the plaintext copy.
shred -u /tmp/cbcl-secrets.json

# 3. Deploy.
fly deploy

# 4. Verify.
fly status
fly logs
curl https://cbcl-lfe-router.fly.dev/healthz
```

Expected `fly logs` tail after deploy:

```
cbcl-lfe-router listening on 0.0.0.0:18080
Application: cbcl_router. Started at: 'cbcl-lfe-router@...'
loaded 2 shared-secret keys from env
```

## Cloudflare DNS (optional)

If you want `cbcl.yourcompany.com` to resolve to your Fly app:

```bash
fly ips list            # find v4 + v6
```

In Cloudflare dashboard for the domain:

- Add `A` record: `cbcl` → Fly v4 IP, proxy off (grey cloud)
- Add `AAAA` record: `cbcl` → Fly v6 IP, proxy off (grey cloud)

Proxy OFF because Fly terminates TLS itself and Cloudflare
orange-cloud would double-proxy — which breaks WebSocket upgrades
and adds latency. Use Cloudflare's "DNS only" mode.

If you want Cloudflare in the path (for WAF, Zero Trust, caching of
static endpoints), orange-cloud only after confirming WebSocket
"Free" tier WS support on your Cloudflare plan. Zero Trust Access
policies can gate `/operator/*` routes without breaking `/agent/v1`.

Then tell Fly about the custom hostname:

```bash
fly certs add cbcl.yourcompany.com
fly certs list                  # wait for "Issued"
```

Visit `https://cbcl.yourcompany.com/healthz` to confirm.

## Day-two operations

### Deploy a new version

```bash
fly deploy
```

Rolling machine replacement by default. Agents reconnect to the new
machine automatically.

### Inspect / debug

```bash
fly status                # machine states
fly logs                  # live stream
fly ssh console           # shell into the machine
fly ssh console -s        # select a specific machine if you have multiple
```

Inside the SSH console:

```bash
/app/bin/cbcl_router remote_console
```

…drops you into a live LFE REPL attached to the running node, so
you can call things like:

```lfe
(cbcl-agent-registry:list-agents)
(cbcl-storage:get-receipt <<"rcp-...">>)
```

Disconnect cleanly with Ctrl-G q.

### Scale up

```bash
fly scale memory 1024               # 1 GB
fly scale count 1                   # single instance (default)
fly machines clone <machine-id>     # horizontal copy (agents stick to
                                    # their original machine; no cluster
                                    # setup yet — that's SPEC-003)
```

For now keep `fly scale count 1`. BEAM distribution across Fly
machines is a follow-on (the router's SPEC-003 work). A single
machine on a `shared-cpu-1x` 512MB VM holds ~10k WebSocket
connections comfortably.

### Rotate secrets

```bash
# Generate new secrets (same script as first-time setup)
# Then:
fly secrets set CBCL_SECRETS_JSON="$(cat /tmp/new-secrets.json)"
fly deploy                  # triggers a restart so app picks them up
```

Distribute the new plaintext to the agents + bridge out-of-band,
then retire the old credentials.

### Volume for persistence (when ready)

Current deployment is stateful but **ephemeral** — ETS in memory,
lost on every restart. Receipt history doesn't survive a redeploy.

When we migrate to SQLite or Mnesia persistence (part of SPEC-001
REQ-001/002 proper implementation):

```bash
fly volumes create cbcl_data --region iad --size 3
```

Then add to `fly.toml`:

```toml
[mounts]
  source      = "cbcl_data"
  destination = "/app/data"
```

And update `config/sys.config`:

```erlang
{cbcl_router, [
  {storage_path, "/app/data/router.db"},
  ...
]}.
```

Not part of the first deploy. A known follow-up.

## Rollback

```bash
fly releases                # list history
fly deploy --image <sha>    # redeploy a previous image
```

Or `fly releases rollback` for the immediate previous.

## Cost estimate

- `shared-cpu-1x` 512MB machine, always-on: ~$3/month
- Bandwidth: ~$0 for small-business traffic (100GB free)
- DNS + TLS: included
- **Total: ~$3-5/month** for a production-ready single-machine deploy

Scale to two machines (HA pair) when you're ready for it: ~$6/month.

## Troubleshooting

### Deploy fails at build step

Usually a transient Fly builder issue. Retry with:

```bash
fly deploy --local-only         # build on your machine, push to Fly
```

### Machine keeps restarting

`fly logs` will show why. Most common: app crash on startup. Check
your `CBCL_SECRETS_JSON` is valid JSON:

```bash
fly ssh console -C 'echo "$CBCL_SECRETS_JSON" | head -c 200'
```

### WebSocket agents can't connect

Check that:

1. Your agent is using `wss://` (not `ws://`) — Fly's
   `force_https = true` redirects plain WS.
2. The `Authorization: Bearer shr_<key>.<secret>` header matches a
   key you set via `fly secrets set`.
3. `curl https://your-app.fly.dev/healthz` returns 200.

### The app lost its state after a redeploy

Expected. Until the volume + persistence work lands, every deploy
wipes ETS. Agents just reconnect and the new state accumulates.

## What's next

Once the router is live on Fly, the natural follow-ons are:

1. Wire a real agent (e.g. `scripts/echo_agent.py` from a laptop
   connecting to `wss://cbcl-lfe-router.fly.dev/agent/v1`).
2. Write the elf-slack-bridge companion service — probably a second
   Fly app that translates Slack webhooks into CBCL ingress POSTs.
3. Persistence swap (ETS → sqlite + volume).
4. Multi-machine cluster (SPEC-003 CALM replication).
