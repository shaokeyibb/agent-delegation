#!/usr/bin/env python3
"""Drive one turn of an ACP (Agent Client Protocol) agent from a brief file, headless.

    acp_client.py --lane <agy|cursor> --exe <binary> --cwd <worktree>
                  --brief <file> --out <run>.out --session-id-file <run>.session-id
                  [--model <id>] [--effort <level>] [--read-only] [--resume <session id>]

stdout  one JSON line per `session/update` (the transcript; dispatch redirects it to .log,
        so log growth keeps meaning "alive")
.out    the assistant text after the LAST tool call -- the deliverable, not the narration
.session-id  written as soon as the session exists, so a relay never scrapes a transcript
exit    0 = the turn ended normally (stopReason end_turn); 1 = any other stop reason;
        2 = protocol or setup failure (no session, model switch refused, agent died)

Per-CLI differences (startup args, the permission-skip flag, how the model is selected,
how a session is resumed, what the read-only lane does) live in LANES. The shell passes
--lane and does not branch on them.

The write lane starts the agent with its skip flag when it has one, and this client
approves anything it is still asked. A read-only policy of "config" sets the config
option named in the table before the prompt and still refuses any permission request
whose tool kind is not read / search / think / fetch. A policy of "unsupported" refuses
to start: the server was measured completing edits without ever sending
session/request_permission, so a kind filter would not be a read-only lane.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import threading
from pathlib import Path

READ_ONLY_KINDS = {"read", "search", "think", "fetch"}

# argv is appended to the executable. skip is appended on the write lane only.
# model "set_model" tries session/set_model, then session/set_config_option id "model".
# resume is the JSON-RPC method. read_only "kinds" filters permission requests;
# "config" also sets read_only_config before the prompt. write_config is set on the
# write lane so a relay leaves a read-only mode.
LANES = {
    "agy": {
        "argv": ("acp",),
        "skip": ("--dangerously-skip-permissions",),
        "model": "set_model",
        "resume": "session/load",
        "read_only": "unsupported",
    },
    "cursor": {
        "argv": ("acp",),
        "skip": (),
        "model": "set_model",
        "resume": "session/load",
        "read_only": "config",
        "read_only_config": ("mode", "ask"),
        "write_config": ("mode", "agent"),
    },
}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lane", required=True, choices=sorted(LANES))
    ap.add_argument("--exe", required=True, help="agent executable, already resolved by the shell")
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--brief", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--session-id-file", required=True)
    ap.add_argument("--model")
    ap.add_argument("--effort", help="accepted and ignored; these lanes carry effort in the model id")
    ap.add_argument("--read-only", action="store_true")
    ap.add_argument("--resume", help="session id to load instead of creating a new session")
    args = ap.parse_args()
    lane = LANES[args.lane]
    if args.read_only and lane["read_only"] == "unsupported":
        Path(args.out).write_text("")
        print(json.dumps({"client_error": f"{args.lane} completes edits without session/request_permission; "
                          "refusing --read-only rather than reporting a lane that cannot block writes"}), flush=True)
        return 2

    brief = Path(args.brief).resolve()
    pointer = (f"Read the file {brief} -- it is your complete brief for this run. Follow every requirement "
               "in it. When done, answer in the form its delivery section asks for; your final message IS the deliverable.")
    cmd = [args.exe, *lane["argv"], *(lane["skip"] if not args.read_only else ())]
    proc = subprocess.Popen(cmd, cwd=args.cwd, stdin=subprocess.PIPE,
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
            created = call(2, lane["resume"], {"sessionId": args.resume, "cwd": args.cwd, "mcpServers": []}, timeout=600)
            session = created.get("sessionId") or args.resume
        else:
            created = call(2, "session/new", {"cwd": args.cwd, "mcpServers": []})
            session = created["sessionId"]
        Path(args.session_id_file).write_text(session)
        if args.model and lane["model"] == "set_model":
            models = [m.get("modelId") for m in ((created or {}).get("models") or {}).get("availableModels", [])]
            if models and args.model not in models:
                raise RuntimeError(f"model {args.model!r} is not offered; available: {', '.join(models)}")
            try:
                call(3, "session/set_model", {"sessionId": session, "modelId": args.model})
            except RuntimeError:
                # Agents that expose the model as a config option instead of the models API.
                call(4, "session/set_config_option", {"sessionId": session, "configId": "model", "value": args.model})
        mode = lane.get("read_only_config") if args.read_only else lane.get("write_config")
        if mode:
            call(6, "session/set_config_option", {"sessionId": session, "configId": mode[0], "value": mode[1]})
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
