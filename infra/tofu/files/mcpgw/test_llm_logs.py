"""Tests for llm_logs (fake values only). Run: python3 -m unittest tofu/files/mcpgw/test_llm_logs.py"""

import contextlib
import io
import json
import os
import sqlite3
import sys
import tempfile
import unittest
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import llm_logs  # noqa: E402

# The tables as agentgateway v1.7.0 creates them (schema read on mcpgw, 2026-12-04).
SCHEMA = """
CREATE TABLE request_logs (
  id TEXT PRIMARY KEY,
  started_at TEXT NOT NULL,
  completed_at TEXT NOT NULL,
  duration_ms INTEGER NOT NULL,
  trace_id TEXT,
  span_id TEXT,
  http_status INTEGER,
  error TEXT,
  gen_ai_operation_name TEXT,
  gen_ai_provider_name TEXT,
  gen_ai_request_model TEXT,
  gen_ai_response_model TEXT,
  input_tokens INTEGER,
  output_tokens INTEGER,
  total_tokens INTEGER,
  cost REAL,
  agentgateway_user TEXT,
  agentgateway_group TEXT,
  user_agent_name TEXT,
  has_payload INTEGER NOT NULL,
  attributes_json TEXT NOT NULL,
  cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER, reasoning_tokens INTEGER,
  time_to_first_token_ms REAL, time_per_output_token_ms REAL
);
CREATE TABLE request_log_payloads (
  log_id TEXT PRIMARY KEY REFERENCES request_logs(id) ON DELETE CASCADE,
  request_prompt_json TEXT,
  response_completion_json TEXT
);
"""

NOW = datetime(2026, 1, 31, 12, 0, 0, 123456, tzinfo=timezone.utc)


def ts(dt):
    return dt.isoformat(timespec="microseconds")


class LogDB(unittest.TestCase):
    def setUp(self):
        fd, self.db = tempfile.mkstemp(suffix=".db")
        os.close(fd)
        self.addCleanup(os.remove, self.db)
        con = sqlite3.connect(self.db)
        con.executescript(SCHEMA)
        con.close()

    def add(self, completed, session=None, input_tokens=100, prompt=None, model="fake-model", attrs=None):
        attrs = dict(attrs or {}, **({"agentgateway.session": session} if session else {}))
        con = sqlite3.connect(self.db)
        with con:
            log_id = str(uuid.uuid4())
            con.execute(
                "INSERT INTO request_logs (id, started_at, completed_at, duration_ms, gen_ai_request_model,"
                " input_tokens, output_tokens, cache_read_input_tokens, reasoning_tokens, has_payload,"
                " attributes_json) VALUES (?, ?, ?, 2000, ?, ?, 10, 50, 0, ?, ?)",
                (log_id, ts(completed - timedelta(seconds=2)), ts(completed), model, input_tokens,
                 int(prompt is not None), json.dumps(attrs)),
            )
            if prompt is not None:
                con.execute(
                    "INSERT INTO request_log_payloads VALUES (?, ?, ?)",
                    (log_id, json.dumps(prompt), json.dumps({"content": "fake"})),
                )
        con.close()
        return log_id

    def count(self, table):
        con = sqlite3.connect(self.db)
        n = con.execute(f"SELECT count(*) FROM {table}").fetchone()[0]
        con.close()
        return n


class Prune(LogDB):
    def test_prune_deletes_old_rows_and_their_payloads(self):
        self.add(NOW - timedelta(days=31), prompt={"messages": []})
        self.add(NOW - timedelta(days=1), prompt={"messages": []})
        self.assertEqual(llm_logs.prune(self.db, 30, NOW), 1)
        self.assertEqual(self.count("request_logs"), 1)
        self.assertEqual(self.count("request_log_payloads"), 1)

    def test_prune_cutoff_format(self):
        cutoff = NOW - timedelta(days=30)
        keep = self.add(cutoff + timedelta(seconds=1))
        self.add(cutoff - timedelta(seconds=1))
        self.assertEqual(llm_logs.prune(self.db, 30, NOW), 1)
        con = sqlite3.connect(self.db)
        self.assertEqual([r[0] for r in con.execute("SELECT id FROM request_logs")], [keep])
        con.close()

    def test_prune_removes_orphan_payloads(self):
        self.add(NOW - timedelta(days=1), prompt={"messages": []})
        con = sqlite3.connect(self.db)
        with con:
            con.execute("INSERT INTO request_log_payloads VALUES (999, '{}', '{}')")
        con.close()
        llm_logs.prune(self.db, 30, NOW)
        self.assertEqual(self.count("request_log_payloads"), 1)


class Sessions(LogDB):
    def test_sessions_groups_and_none(self):
        recent = datetime.now(timezone.utc) - timedelta(hours=1)
        self.add(recent, session="ses_a", input_tokens=6000)
        self.add(recent, session="ses_a", input_tokens=98000)
        self.add(recent, input_tokens=5)
        got = {s["session"]: s for s in llm_logs.sessions(self.db, 30)}
        self.assertEqual(set(got), {"ses_a", "(none)"})
        self.assertEqual(got["ses_a"]["requests"], 2)
        self.assertEqual(got["ses_a"]["max_input"], 98000)
        self.assertEqual(got["ses_a"]["sum_cached"], 100)
        self.assertEqual(got["(none)"]["requests"], 1)

    def test_session_requests(self):
        recent = datetime.now(timezone.utc) - timedelta(hours=1)
        self.add(recent, session="ses_a", prompt={"messages": []})
        self.add(recent)
        rows = llm_logs.session_requests(self.db, "ses_a")
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["model"], "fake-model")
        self.assertEqual(rows[0]["has_payload"], 1)
        self.assertEqual(len(llm_logs.session_requests(self.db, "(none)")), 1)


class Breakdown(unittest.TestCase):
    def test_breakdown_resolves_tool_names(self):
        prompt = {"messages": [
            {"role": "system", "content": "fake system prompt"},
            {"role": "user", "content": "read the fake file"},
            {"role": "assistant", "content": None,
             "tool_calls": [{"id": "c1", "type": "function",
                             "function": {"name": "read_file", "arguments": "{}"}}]},
            {"role": "tool", "tool_call_id": "c1", "content": "x" * 4000},
        ]}
        rows = llm_logs.prompt_breakdown(json.dumps(prompt))
        self.assertEqual([r["label"] for r in rows], ["system", "user", "tool_call:read_file", "read_file"])
        self.assertEqual(rows[-1]["est_tokens"], 1000)
        self.assertTrue(all(len(r["preview"]) <= 80 for r in rows))

    def test_breakdown_anthropic_messages(self):
        prompt = {"system": [{"type": "text", "text": "fake"}], "messages": [
            {"role": "assistant", "content": [{"type": "tool_use", "id": "t1", "name": "grep", "input": {"q": "x"}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "abcd"}]},
        ]}
        rows = llm_logs.prompt_breakdown(json.dumps(prompt))
        self.assertEqual([r["label"] for r in rows], ["system", "tool_call:grep", "grep"])
        self.assertEqual(rows[0]["chars"], 4)
        self.assertEqual(rows[2]["chars"], 4)

    def test_breakdown_content_parts_and_unknown_shapes(self):
        odd = {"foo": "bar"}
        no_content = {"role": "assistant"}
        prompt = {"messages": [
            {"role": "user", "content": [{"type": "text", "text": "abc"}]},
            no_content,
            odd,
        ]}
        rows = llm_logs.prompt_breakdown(json.dumps(prompt))
        self.assertEqual(rows[0]["chars"], 3)
        self.assertEqual(rows[1]["chars"], len(json.dumps(no_content)))
        self.assertEqual(rows[2]["chars"], len(json.dumps(odd)))
        # Not a request body at all: one row, sized from the JSON.
        self.assertEqual(len(llm_logs.prompt_breakdown('"just a string"')), 1)
        self.assertEqual(len(llm_logs.prompt_breakdown("not json")), 1)

    def test_breakdown_agentgateway_parts(self):
        # The shape agentgateway v1.7.0 stores (seen on mcpgw, 2026-12-04): a list of
        # {"role", "parts"}; tool parts in the spellings agentgateway may use.
        prompt = [
            {"role": "system", "parts": [{"type": "text", "text": "fake system " * 10}]},
            {"role": "assistant", "parts": [{"type": "tool_call", "id": "c9", "name": "read_file",
                                             "arguments": {"path": "fake"}}]},
            {"role": "tool", "parts": [{"type": "tool_result", "tool_call_id": "c9", "content": "x" * 400}]},
        ]
        rows = llm_logs.prompt_breakdown(json.dumps(prompt))
        self.assertEqual(rows[0]["label"], "system")
        self.assertEqual(rows[0]["chars"], len("fake system " * 10))
        self.assertTrue(rows[0]["preview"].startswith("fake system"))
        self.assertEqual(rows[1]["label"], "tool_call:read_file")
        self.assertEqual(rows[2]["label"], "read_file")
        self.assertEqual(rows[2]["chars"], 400)


class CLI(LogDB):
    def run_cli(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = llm_logs.main(["--db", self.db, *args])
        return rc, out.getvalue()

    def test_request_without_payload(self):
        log_id = self.add(NOW)
        rc, out = self.run_cli("request", str(log_id))
        self.assertEqual(rc, 0)
        self.assertIn("no payload", out)

    def test_request_with_payload(self):
        log_id = self.add(NOW, prompt={"messages": [{"role": "user", "content": "fake question"}]})
        rc, out = self.run_cli("request", str(log_id))
        self.assertEqual(rc, 0)
        self.assertIn("fake question", out)

    def test_request_reports_unaccounted_input(self):
        # Tool definitions aren't in the stored prompt: the gap to the billed input shows them.
        log_id = self.add(NOW, input_tokens=1000, prompt=[{"role": "user", "parts": [{"type": "text", "text": "y" * 400}]}])
        rc, out = self.run_cli("request", str(log_id))
        self.assertEqual(rc, 0)
        self.assertIn("unaccounted≈900", out)

    def test_request_shows_tool_defs_and_body_size(self):
        log_id = self.add(NOW, prompt=[{"role": "user", "parts": [{"type": "text", "text": "q"}]}],
                          attrs={"tool_defs": ["read_file", "write_file"], "request_bytes": 54321})
        rc, out = self.run_cli("request", str(log_id))
        self.assertEqual(rc, 0)
        self.assertIn("tool definitions: 2 (read_file, write_file)", out)
        self.assertIn("request body=54321 bytes", out)

    def test_prune_command(self):
        self.add(NOW - timedelta(days=400))
        rc, _ = self.run_cli("prune", "--days", "30")
        self.assertEqual(rc, 0)
        self.assertEqual(self.count("request_logs"), 0)


if __name__ == "__main__":
    unittest.main()
