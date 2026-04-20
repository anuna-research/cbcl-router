#!/usr/bin/env bash
# End-to-end demo: boot router, connect echo agent, POST an ask,
# wait for the reply to land, GET the receipt, assert both messages
# are present, tear down. Exits 0 on success.

set -euo pipefail

cd "$(dirname "$0")/.."

LOG_DIR="${TMPDIR:-/tmp}/cbcl-lfe-demo"
mkdir -p "$LOG_DIR"
ROUTER_LOG="$LOG_DIR/router.log"
AGENT_LOG="$LOG_DIR/agent.log"
: > "$ROUTER_LOG"
: > "$AGENT_LOG"

cleanup() {
    local code=$?
    [[ -n "${AGENT_PID:-}" ]] && kill "$AGENT_PID" 2>/dev/null || true
    [[ -n "${SHELL_PID:-}" ]] && kill "$SHELL_PID" 2>/dev/null || true
    [[ -n "${TAIL_PID:-}" ]] && kill "$TAIL_PID" 2>/dev/null || true
    wait 2>/dev/null || true
    if [[ $code -ne 0 ]]; then
        echo ""
        echo "=== demo FAILED (exit $code) ==="
        echo "router log tail:"
        tail -20 "$ROUTER_LOG" || true
        echo "agent log tail:"
        tail -20 "$AGENT_LOG" || true
    fi
    exit $code
}
trap cleanup EXIT INT TERM

step() { echo "→ $*"; }

step "compile"
rebar3 compile >/dev/null 2>&1

step "start router"
# rebar3 shell reads stdin; we keep it open with a long-lived tail,
# otherwise backgrounding SIGTTINs the process.
tail -f /dev/null &
TAIL_PID=$!
# shellcheck disable=SC2094
( tail -f /dev/null | rebar3 shell ) >"$ROUTER_LOG" 2>&1 &
SHELL_PID=$!

# Wait for the listening banner (up to 30 s).
for _ in $(seq 1 60); do
    if grep -q 'listening on 127.0.0.1:18080' "$ROUTER_LOG"; then
        break
    fi
    sleep 0.5
done
grep -q 'listening on 127.0.0.1:18080' "$ROUTER_LOG" \
    || { echo "!! router did not come up"; exit 1; }

step "start echo agent"
python3 scripts/echo_agent.py >"$AGENT_LOG" 2>&1 &
AGENT_PID=$!

# Wait for the agent's hello (up to 5 s).
for _ in $(seq 1 20); do
    grep -q 'sent hello' "$AGENT_LOG" && break
    sleep 0.25
done
grep -q 'sent hello' "$AGENT_LOG" \
    || { echo "!! echo agent did not register"; exit 1; }

step "POST ask"
RESPONSE=$(curl -fsS -X POST http://127.0.0.1:18080/ingress/v1/messages \
    -H "Authorization: Bearer shr_dev-bridge.change-me" \
    -H "Content-Type: application/cbcl" \
    --data-binary '(lang elf (ask @router "echo" :text "hello fleet"))')

RECEIPT=$(printf '%s' "$RESPONSE" | python3 -c 'import json,sys; print(json.load(sys.stdin)["receipt_id"])')
DISPATCHED_TO=$(printf '%s' "$RESPONSE" | python3 -c 'import json,sys; print(json.load(sys.stdin)["dispatched_to"])')
echo "   receipt_id     = $RECEIPT"
echo "   dispatched_to  = $DISPATCHED_TO"

step "wait for reply"
# Poll the receipt until we see 2 lines (ask + reply), up to 5 s.
for _ in $(seq 1 20); do
    LINES=$(curl -fsS "http://127.0.0.1:18080/receipts/$RECEIPT" \
              2>/dev/null | grep -c . || true)
    if [[ "$LINES" -ge 2 ]]; then break; fi
    sleep 0.25
done
[[ "$LINES" -ge 2 ]] \
    || { echo "!! reply never landed (got $LINES lines)"; exit 1; }

step "GET receipt"
echo "   --- $RECEIPT ---"
curl -fsS "http://127.0.0.1:18080/receipts/$RECEIPT" | sed 's/^/   /'

step "verify ask + reply present"
BODY=$(curl -fsS "http://127.0.0.1:18080/receipts/$RECEIPT")
echo "$BODY" | grep -q '(ask @router "echo"' \
    || { echo "!! ask missing from receipt"; exit 1; }
echo "$BODY" | grep -q '(reply @router "ok"' \
    || { echo "!! reply missing from receipt"; exit 1; }
echo "   both present ✓"

echo ""
echo "=== demo OK ==="
