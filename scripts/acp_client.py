#!/usr/bin/env python3
"""Drive one turn of an ACP (Agent Client Protocol) agent from a brief file, headless.

Used by the `agy` lane: Antigravity's CLI exposes a stdio JSON-RPC server (`agy acp`),
and a structured protocol beats screen-scraping a print mode -- the session id, the
model switch, every tool call and the final message all arrive as typed messages.

    acp_client.py --agent-cmd "agy acp --dangerously-skip-permissions" --cwd <worktree>
                  --brief <file> --out <run>.out --session-id-file <run>.session-id
                  [--model <id>] [--read-only] [--resume <session id>]

stdout  one JSON line per `session/update` (the transcript; dispatch redirects it to .log,
        so log growth keeps meaning "alive")
.out    the assistant text after the LAST tool call -- the deliverable, not the narration
.session-id  written as soon as the session exists, so a relay never scrapes a transcript
exit    0 = the turn ended normally (stopReason end_turn); 1 = any other stop reason;
        2 = protocol or setup failure (no session, model switch refused, agent died)

Permissions: the write lane starts the agent with its own skip-permissions flag and this
client approves anything it is still asked. The read-only lane starts the agent WITHOUT
that flag and approves only tool calls whose ACP kind is read / search / think / fetch;
edit, delete, move, execute and other are rejected. A reviewer on this lane therefore
cannot run shell commands either -- that is the price of not being able to tell a
read-only command from a writing one.

The client advertises no fs or terminal capability: the agent uses its own tools.
"""

from __future__ import annotations

import argparse
import json
import shlex
import subprocess
import sys
import threading
from pathlib import Path

READ_ONLY_KINDS = {"read", "search", "think", "fetch"}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--agent-cmd", required=True, help="command that starts the ACP server on stdio")
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--brief", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--session-id-file", required=True)
    ap.add_argument("--model")
    ap.add_argument("--read-only", action="store_true")
    ap.add_argument("--resume", help="session id to load instead of creating a new session")
    args = ap.parse_args()

    brief = Path(args.brief).resolve()
    pointer = (f"Read the file {brief} -- it is your complete brief for this run. Follow every requirement "
               "in it. When done, answer in the form its delivery section asks for; your final message IS the deliverable.")
    proc = subprocess.Popen(shlex.split(args.agent_cmd), cwd=args.cwd, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=sys.stderr, text=True, bufsize=1)
    replies: dict[int, dict] = {}
    waiting: dict[int, threading.Event] = {}
    final: list[str] = []
    lock = threading.Lock()
    counting = threading.Event()  # session/load replays history; only count chunks of OUR turn

    def send(msg: dict) -> None:
        with lock:
            proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
            proc.stdin.flush()

    def answer_permission(msg: dict) -> None:
        params = msg.get("params", {})
        options = params.get("options", [])
        kind = (params.get("toolCall") or {}).get("kind")
        allow = not args.read_only or kind in READ_ONLY_KINDS
        prefix = "allow" if allow else "reject"
        pick = next((o for o in options if o.get("kind") == f"{prefix}_once"), None) or next(
            (o for o in options if str(o.get("kind", "")).startswith(prefix)), None)
        outcome = {"outcome": "selected", "optionId": pick["optionId"]} if pick else {"outcome": "cancelled"}
        send({"jsonrpc": "2.0", "id": msg["id"], "result": {"outcome": outcome}})

    def reader() -> None:
        for line in proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                print(json.dumps({"non_json": line}), flush=True)
                continue
            if "method" in msg and "id" in msg:  # a request from the agent
                if msg["method"] == "session/request_permission":
                    answer_permission(msg)
                else:
                    send({"jsonrpc": "2.0", "id": msg["id"],
                          "error": {"code": -32601, "message": f"client does not implement {msg['method']}"}})
            elif msg.get("method") == "session/update":
                print(json.dumps(msg["params"], ensure_ascii=False), flush=True)
                update = msg["params"].get("update", {})
                kind = update.get("sessionUpdate")
                if counting.is_set() and kind == "agent_message_chunk":
                    final.append((update.get("content") or {}).get("text") or "")
                elif kind in ("tool_call", "tool_call_update"):
                    final.clear()
            elif msg.get("id") in waiting:
                replies[msg["id"]] = msg
                waiting[msg["id"]].set()
        for event in waiting.values():
            event.set()

    def call(i: int, method: str, params: dict, timeout: float | None = 300) -> dict:
        waiting[i] = threading.Event()
        send({"jsonrpc": "2.0", "id": i, "method": method, "params": params})
        if not waiting[i].wait(timeout):
            raise TimeoutError(f"{method}: no reply within {timeout}s")
        reply = replies.get(i)
        if reply is None:
            raise RuntimeError(f"{method}: the agent exited before replying")
        if "error" in reply:
            raise RuntimeError(f"{method}: {reply['error']}")
        return reply["result"]

    threading.Thread(target=reader, daemon=True).start()
    code = 2
    try:
        call(1, "initialize", {"protocolVersion": 1,
                               "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False}})
        if args.resume:
            call(2, "session/load", {"sessionId": args.resume, "cwd": args.cwd, "mcpServers": []}, timeout=600)
            session, offered = args.resume, None
        else:
            created = call(2, "session/new", {"cwd": args.cwd, "mcpServers": []})
            session, offered = created["sessionId"], created
        Path(args.session_id_file).write_text(session)
        if args.model:
            models = [m.get("modelId") for m in ((offered or {}).get("models") or {}).get("availableModels", [])]
            if offered is not None and models and args.model not in models:
                raise RuntimeError(f"model {args.model!r} is not offered; available: {', '.join(models)}")
            try:
                call(3, "session/set_model", {"sessionId": session, "modelId": args.model})
            except RuntimeError:
                # Agents that expose the model as a config option instead of the models API.
                call(4, "session/set_config_option", {"sessionId": session, "configId": "model", "value": args.model})
        counting.set()
        result = call(5, "session/prompt", {"sessionId": session, "prompt": [{"type": "text", "text": pointer}]}, timeout=None)
        print(json.dumps({"stopReason": result.get("stopReason")}), flush=True)
        code = 0 if result.get("stopReason") == "end_turn" else 1
    except Exception as exc:  # noqa: BLE001 -- every failure must still end in an exit code
        print(json.dumps({"client_error": f"{type(exc).__name__}: {exc}"}), flush=True)
    finally:
        Path(args.out).write_text("".join(final))
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
    return code


if __name__ == "__main__":
    sys.exit(main())
