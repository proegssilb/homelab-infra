#!/usr/bin/env python3
"""agentgateway's database access log (full LLM prompts and completions, MCP tool arguments).

  prune [--days 30]   delete requests older than that, their payloads with them
                      (mcpgw-prune-logs.timer; no VACUUM: at a steady 30 days the freed pages
                      are reused, and VACUUM would lock agentgateway's writers out)
  sessions [--days N] per Kilo session: requests, largest prompt, cached and output tokens
  session <id>        that session request by request ("(none)": requests without one)
  request <log_id>    one request's prompt message by message: role, tool, size, preview

Run on mcpgw with sudo, on demand: the output is the private content, so it isn't exported
anywhere. Read commands open the database read-only. Stdlib only (python3 -I).
"""
import argparse
import json
import sqlite3
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

DEFAULT_DB = "/var/lib/agentgateway_logs/requests.db"
NO_SESSION = "(none)"
SESSION = """CASE WHEN json_valid(attributes_json)
  THEN json_extract(attributes_json, '$."agentgateway.session"') END"""

# request_logs columns as agentgateway v1.7.0 writes them (checked on mcpgw, 2026-12-04).
COLUMNS = {
    "model": "COALESCE(gen_ai_response_model, gen_ai_request_model)",
    "input": "input_tokens",
    "output": "output_tokens",
    "cached": "cache_read_input_tokens",
    "reasoning": "reasoning_tokens",
}


def _cutoff(now, days):
    # Same format agentgateway writes (2026-12-03T05:18:16.081377+00:00), so text order is time order.
    return (now.astimezone(timezone.utc) - timedelta(days=days)).isoformat(timespec="microseconds")


def _ro(db_path):
    con = sqlite3.connect(Path(db_path).resolve().as_uri() + "?mode=ro", uri=True, timeout=30)
    con.row_factory = sqlite3.Row
    return con


def prune(db_path, days, now):
    """Delete requests completed before now - days (and their payloads); returns requests deleted."""
    # timeout: agentgateway writes to the same file; wait for its lock rather than fail.
    con = sqlite3.connect(db_path, timeout=30)
    try:
        # Off by default in SQLite: without it the payloads' ON DELETE CASCADE does nothing.
        con.execute("PRAGMA foreign_keys=ON")
        with con:
            n = con.execute(
                "DELETE FROM request_logs WHERE COALESCE(completed_at, started_at) < ?",
                (_cutoff(now, days),),
            ).rowcount
            # Payloads whose request is gone anyway (written without the cascade).
            con.execute("DELETE FROM request_log_payloads WHERE log_id NOT IN (SELECT id FROM request_logs)")
    finally:
        con.close()
    return n


def sessions(db_path, days):
    con = _ro(db_path)
    c = COLUMNS
    try:
        rows = con.execute(
            f"""SELECT COALESCE({SESSION}, ?) AS session, count(*) AS requests,
                  min(started_at) AS first, max(started_at) AS last, max({c['input']}) AS max_input,
                  sum({c['cached']}) AS sum_cached, sum({c['output']}) AS sum_output
                FROM request_logs WHERE started_at >= ? GROUP BY 1 ORDER BY first""",
            (NO_SESSION, _cutoff(datetime.now(timezone.utc), days)),
        ).fetchall()
    finally:
        con.close()
    return [dict(r) for r in rows]


def session_requests(db_path, session):
    con = _ro(db_path)
    c = COLUMNS
    try:
        rows = con.execute(
            f"""SELECT id, started_at, {c['model']} AS model, {c['input']} AS input,
                  {c['cached']} AS cached, {c['output']} AS output, {c['reasoning']} AS reasoning,
                  has_payload
                FROM request_logs WHERE COALESCE({SESSION}, ?) = ? ORDER BY started_at, id""",
            (NO_SESSION, session),
        ).fetchall()
    finally:
        con.close()
    return [dict(r) for r in rows]


def _size(value):
    return len(value) if isinstance(value, str) else len(json.dumps(value))


def _text(value):
    """The readable text of a content value (string, content-part list, or anything else as JSON)."""
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return "".join(_part_text(p) for p in value)
    return "" if value is None else json.dumps(value)


# Tool parts: Anthropic's spelling and the ones agentgateway's normalized "parts" may use.
CALL_TYPES = {"tool_use", "tool_call", "tool-call"}
RESULT_TYPES = {"tool_result", "tool-result"}


def _first(d, *keys):
    return next((d[k] for k in keys if d.get(k) is not None), None)


def _part_text(part):
    if isinstance(part, dict):
        kind = part.get("type")
        if kind == "text" and isinstance(part.get("text"), str):
            return part["text"]
        if kind in RESULT_TYPES:
            return _text(_first(part, "content", "output", "result"))
        if kind in CALL_TYPES:
            return json.dumps(_first(part, "input", "arguments", "args"))
    return part if isinstance(part, str) else json.dumps(part)


def _row(rows, role, label, text):
    rows.append({
        "index": len(rows), "role": role, "label": label, "chars": len(text),
        "est_tokens": len(text) // 4, "preview": " ".join(text.split())[:80],
    })


def _message(rows, msg, tool_names):
    if not isinstance(msg, dict) or "role" not in msg:
        _row(rows, "?", "?", json.dumps(msg))
        return
    role = str(msg["role"])
    content = msg.get("content")
    if content is None and isinstance(msg.get("parts"), list):
        content = msg["parts"]  # agentgateway's normalized form ({"role", "parts"})
    parts = content if isinstance(content, list) else []
    calls = msg.get("tool_calls") or []
    # OpenAI tool calls, Anthropic tool_use blocks: remember ids so results get the tool's name.
    called = []
    for call in calls if isinstance(calls, list) else []:
        if isinstance(call, dict):
            name = (call.get("function") or {}).get("name") or "?"
            tool_names[call.get("id")] = name
            called.append(name)
    for p in parts:
        if isinstance(p, dict) and p.get("type") in CALL_TYPES:
            name = _first(p, "name", "tool_name", "toolName") or "?"
            tool_names[_first(p, "id", "tool_call_id", "toolCallId")] = name
            called.append(name)
    results = [tool_names.get(_first(p, "tool_use_id", "tool_call_id", "toolCallId"), "tool_result")
               for p in parts if isinstance(p, dict) and p.get("type") in RESULT_TYPES]

    if called:
        label = "tool_call:" + ",".join(called)
    elif results:
        label = ",".join(results)
    elif role == "tool":
        label = tool_names.get(msg.get("tool_call_id")) or msg.get("name") or "tool"
    else:
        label = role

    if content is None and not calls:
        text = json.dumps(msg)  # no content to size: count the whole message
    else:
        text = _text(content) + (json.dumps(calls) if calls else "")
    _row(rows, role, label, text)


def prompt_breakdown(prompt_json):
    """One row per part of the prompt: role, label (tool name for calls and results), size."""
    rows = []
    try:
        prompt = json.loads(prompt_json)
    except (TypeError, ValueError):
        _row(rows, "?", "unparsed", str(prompt_json))
        return rows
    if isinstance(prompt, dict) and isinstance(prompt.get("messages"), list):
        messages = prompt["messages"]
        # Anthropic /v1/messages keeps the system prompt outside the messages.
        if prompt.get("system"):
            _row(rows, "system", "system", _text(prompt["system"]))
        if prompt.get("tools"):
            _row(rows, "tools", f"tools ({_count(prompt['tools'])} definitions)", json.dumps(prompt["tools"]))
    elif isinstance(prompt, list):
        messages = prompt
    else:
        _row(rows, "?", "?", json.dumps(prompt))
        return rows
    tool_names = {}
    for msg in messages:
        _message(rows, msg, tool_names)
    return rows


def _count(value):
    return len(value) if isinstance(value, list) else 1


def _table(rows, columns):
    widths = {c: max([len(c)] + [len(str(r[c] if r[c] is not None else "")) for r in rows]) for c in columns}
    print("  ".join(c.ljust(widths[c]) for c in columns))
    for r in rows:
        print("  ".join(str(r[c] if r[c] is not None else "").ljust(widths[c]) for c in columns))


def _request(db_path, log_id):
    con = _ro(db_path)
    c = COLUMNS
    try:
        req = con.execute(
            f"""SELECT id, started_at, completed_at, {c['model']} AS model, {c['input']} AS input,
                  {c['cached']} AS cached, {c['output']} AS output, has_payload,
                  COALESCE({SESSION}, ?) AS session
                FROM request_logs WHERE id = ?""",
            (NO_SESSION, log_id),
        ).fetchone()
        payload = con.execute(
            "SELECT request_prompt_json, response_completion_json FROM request_log_payloads WHERE log_id = ?",
            (log_id,),
        ).fetchone()
        attrs_row = con.execute("SELECT attributes_json FROM request_logs WHERE id = ?", (log_id,)).fetchone()
    finally:
        con.close()
    if req is None:
        print(f"no request {log_id}", file=sys.stderr)
        return 1
    print(" ".join(f"{k}={req[k]}" for k in req.keys()))
    # Fields added in config.yaml.tftpl's accessLog.database (absent on older rows).
    try:
        attrs = json.loads(attrs_row["attributes_json"]) if attrs_row else {}
    except (TypeError, ValueError):
        attrs = {}
    tools = attrs.get("tool_defs")
    if isinstance(tools, list):
        print(f"tool definitions: {len(tools)} ({', '.join(str(t) for t in tools)})")
    if attrs.get("request_bytes") is not None:
        print(f"request body={attrs['request_bytes']} bytes")
    if not req["has_payload"] or payload is None or payload["request_prompt_json"] is None:
        print("no payload")
        return 0
    rows = prompt_breakdown(payload["request_prompt_json"])
    _table(rows, ["index", "role", "label", "chars", "est_tokens", "preview"])
    completion = payload["response_completion_json"] or ""
    print(f"total prompt chars={sum(r['chars'] for r in rows)}  completion chars={len(completion)}")
    # agentgateway stores the messages only: tool definitions (and reasoning) aren't in the payload,
    # so the gap between the billed input and the messages' estimate is mostly the tool schemas.
    if req["input"] is not None:
        explained = sum(r["est_tokens"] for r in rows)
        print(f"billed input={req['input']}  messages≈{explained}  unaccounted≈{req['input'] - explained}"
              " (tool definitions and template overhead: not stored)")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--db", default=DEFAULT_DB)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("prune")
    p.add_argument("--days", type=int, default=30)
    p = sub.add_parser("sessions")
    p.add_argument("--days", type=int, default=30)
    p = sub.add_parser("session")
    p.add_argument("session")
    p = sub.add_parser("request")
    p.add_argument("log_id")
    args = ap.parse_args(argv)

    if args.cmd == "prune":
        n = prune(args.db, args.days, datetime.now(timezone.utc))
        print(f"pruned {n} requests older than {args.days} days")
    elif args.cmd == "sessions":
        _table(sessions(args.db, args.days),
               ["session", "requests", "first", "last", "max_input", "sum_cached", "sum_output"])
    elif args.cmd == "session":
        _table(session_requests(args.db, args.session),
               ["id", "started_at", "model", "input", "cached", "output", "reasoning", "has_payload"])
    else:
        return _request(args.db, args.log_id)
    return 0


if __name__ == "__main__":
    sys.exit(main())
