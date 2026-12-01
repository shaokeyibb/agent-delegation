#!/usr/bin/env python3
"""Drive one turn of an ACP (Agent Client Protocol) agent from a brief file, headless.

    acp_client.py --lane <agy|cursor|omp|grok> --exe <binary> --cwd <worktree>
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
whose tool kind is not read / search / think / fetch. A policy of "print" does not
speak ACP: it runs print_argv (plus the model and effort flags the lane names) and
the brief path as one prompt, the same shape as a print-mode lane. A policy of
"unsupported" refuses to start: the server was measured completing edits without
ever sending session/request_permission, so a kind filter would not be a read-only
lane. --effort is forwarded only when the lane names an effort config or a print
effort flag; otherwise it is ignored.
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
# model "config" sets that option directly: the server has no session/set_model.
# effort_config, when set, is the config id --effort is written to. effort_default
# is that value when --effort is omitted. write_argv replaces argv on the write lane
# (a flag that must sit between subcommands). read_only_mode / write_mode are
# session/set_mode ids; read-only still rejects permission kinds outside read,
# search, think, and fetch.
# resume is the JSON-RPC method. read_only "kinds" filters permission requests;
# "config" also sets read_only_config before the prompt. "print" runs print_argv
# instead of ACP (print_model_flag / print_effort_flag carry --model and --effort).
# write_config is set on the write lane so a relay leaves a read-only mode.
# "unsupported" exits 2 before launch; read_only_reason, when set, is the client_error text.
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
    "omp": {
        "argv": ("acp",),
        "skip": (),
        "model": "config",
        "effort_config": "thinking",
        "resume": "session/load",
        # ACP edit calls are not asked, and mode=plan writes a plan file then the
        # requested file. Read-only falls back to the print lane that refuses mutations.
        "read_only": "print",
        "print_argv": ("-p", "--approval-mode", "always-ask"),
        "print_model_flag": "--model",
        "print_effort_flag": "--thinking",
    },
    "grok": {
        "argv": ("agent", "stdio"),
        # Without this flag every write tool is denied before a permission request
        # ("tool not pre-approved") and the file does not appear. Ask mode still
        # refuses writes when the flag is present, and the read-only lane omits it.
        "write_argv": ("agent", "--always-approve", "stdio"),
        "skip": (),
        "model": "set_model",
        "effort_config": "reasoning_effort",
        "effort_default": "high",
        "resume": "session/load",
        "read_only": "mode",
        "read_only_mode": "ask",
        "write_mode": "default",
    },
}


def prompt_pointer(brief: str) -> str:
    return (f"Read the file {brief} -- it is your complete brief for this run. Follow every requirement "
            "in it. When done, answer in the form its delivery section asks for; your final message IS the deliverable.")


def run_print(lane: dict, args: argparse.Namespace, pointer: str) -> int:
    """A declared print fallback. stdout is the log; .out is its last 400 lines."""
    cmd = [args.exe, *lane["print_argv"]]
    if args.model and lane.get("print_model_flag"):
        cmd.extend([lane["print_model_flag"], args.model])
    if args.effort and lane.get("print_effort_flag"):
        cmd.extend([lane["print_effort_flag"], args.effort])
    cmd.append(pointer)
    # No ACP session exists on this path. Drop a stale id so a relay cannot resume
    # some earlier ACP run under this name.
    sid = Path(args.session_id_file)
    if sid.exists():
        sid.unlink()
    proc = subprocess.Popen(cmd, cwd=args.cwd, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
    lines: list[str] = []
    assert proc.stdout is not None
    for line in proc.stdout:
        sys.stdout.write(line)
        sys.stdout.flush()
        lines.append(line)
    code = proc.wait()
    Path(args.out).write_text("".join(lines[-400:]))
    return code if code is not None else 1


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lane", required=True, choices=sorted(LANES))
    ap.add_argument("--exe", required=True, help="agent executable, already resolved by the shell")
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--brief", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--session-id-file", required=True)
    ap.add_argument("--model")
    ap.add_argument("--effort", help="forwarded when the lane names an effort config; ignored otherwise")
    ap.add_argument("--read-only", action="store_true")
    ap.add_argument("--resume", help="session id to load instead of creating a new session")
    args = ap.parse_args()
    lane = LANES[args.lane]
    brief = Path(args.brief).resolve()
    pointer = prompt_pointer(str(brief))
    if args.read_only and lane["read_only"] == "print":
        return run_print(lane, args, pointer)
    if args.read_only and lane["read_only"] == "unsupported":
        Path(args.out).write_text("")
        reason = lane.get("read_only_reason") or (
            f"{args.lane} completes edits without session/request_permission; "
            "refusing --read-only rather than reporting a lane that cannot block writes")
        print(json.dumps({"client_error": reason}), flush=True)
        return 2
    argv = lane["write_argv"] if not args.read_only and lane.get("write_argv") else lane["argv"]
    cmd = [args.exe, *argv, *(lane["skip"] if not args.read_only else ())]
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
        elif args.model and lane["model"] == "config":
            call(3, "session/set_config_option", {"sessionId": session, "configId": "model", "value": args.model})
        effort = args.effort or lane.get("effort_default")
        if effort and lane.get("effort_config"):
            call(7, "session/set_config_option",
                 {"sessionId": session, "configId": lane["effort_config"], "value": effort})
        mode = lane.get("read_only_config") if args.read_only else lane.get("write_config")
        if mode:
            call(6, "session/set_config_option", {"sessionId": session, "configId": mode[0], "value": mode[1]})
        mode_id = lane.get("read_only_mode") if args.read_only else lane.get("write_mode")
        if mode_id:
            call(8, "session/set_mode", {"sessionId": session, "modeId": mode_id})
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
