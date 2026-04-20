#!/usr/bin/env python3
"""Minimum CBCL echo agent for cbcl-lfe-router.

Connects to ws://127.0.0.1:18080/agent/v1 with a shared-secret credential,
registers capability 'elf:echo', replies to every dispatched ask with an
`(reply @router "ok" :thread <id> :text "echo: <original>")` frame.

Env:
  CBCL_ROUTER_WS — default ws://127.0.0.1:18080/agent/v1
  AGENT_SECRET   — default shr_dev-agent.also-change-me
  AGENT_ID       — default echo-1

This is intentionally shell-friendly: stdout is the transcript; stderr is
operator-readable status.
"""
import asyncio
import os
import re
import sys
from typing import Optional

import websockets


ROUTER_WS = os.environ.get("CBCL_ROUTER_WS", "ws://127.0.0.1:18080/agent/v1")
SECRET    = os.environ.get("AGENT_SECRET",   "shr_dev-agent.also-change-me")
AGENT_ID  = os.environ.get("AGENT_ID",       "echo-1")


def hello_frame() -> bytes:
    return (
        f'(lang cbcl-router '
        f'(tell @router "hello" '
        f':agent-id "{AGENT_ID}" '
        f':capabilities ("elf:echo") '
        f':dialects ("sha256:placeholder")))'
    ).encode()


def reply_frame(thread: str, text: str) -> bytes:
    return (
        f'(lang elf '
        f'(reply @router "ok" '
        f':thread "{thread}" '
        f':text "{text}"))'
    ).encode()


def extract_kw(frame: str, key: str) -> Optional[str]:
    m = re.search(rf':{re.escape(key)}\s+"([^"]*)"', frame)
    return m.group(1) if m else None


async def main() -> None:
    headers = [("Authorization", f"Bearer {SECRET}")]
    print(f"[echo-agent] connecting to {ROUTER_WS} as {AGENT_ID}",
          file=sys.stderr, flush=True)
    async with websockets.connect(ROUTER_WS, additional_headers=headers) as ws:
        print(f"[echo-agent] upgraded; state={ws.state}", file=sys.stderr, flush=True)
        await ws.send(hello_frame())
        print("[echo-agent] sent hello; waiting for asks",
              file=sys.stderr, flush=True)
        while True:
            frame = await ws.recv()
            text = frame.decode() if isinstance(frame, (bytes, bytearray)) else frame
            print(f"<-- {text}", flush=True)
            if "(ask " in text:
                thread = (
                    extract_kw(text, "thread")
                    or extract_kw(text, "receipt-id")
                    or "unknown"
                )
                content_text = extract_kw(text, "text") or ""
                reply = reply_frame(thread, f"echo: {content_text}")
                await ws.send(reply)
                print(f"--> {reply.decode()}", flush=True)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
    except websockets.exceptions.ConnectionClosed as e:
        print(f"[echo-agent] connection closed: {e}", file=sys.stderr)
        sys.exit(1)
