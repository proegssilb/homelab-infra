"""Tests for proxmox-vm/issue_queue.py (run from this directory:
python3 -m unittest issue_queue_test). Kept outside the template dir so it isn't pushed to Coder."""
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "proxmox-vm"))
import issue_queue as q  # noqa: E402


def issue(n, title="t", body="b"):
    return {"number": n, "title": title, "body": body, "url": f"https://github.com/o/r/issues/{n}"}


class References(unittest.TestCase):
    def test_closing_keywords(self):
        for text in ["Fixes #3", "fixes #3.", "Closes: #3", "resolved #3", "Fix #3 and more", "CLOSE #3"]:
            self.assertTrue(q.references(text, 3), text)

    def test_other_issues_and_mentions(self):
        for text in ["Fixes #30", "Fixes #13", "see #3", "#3", "prefixes #3", "", None]:
            self.assertFalse(q.references(text, 3), text)


class Pending(unittest.TestCase):
    def test_oldest_first_and_skips(self):
        issues = [issue(9), issue(2), issue(5), issue(7), issue(4)]
        prs = [
            {"number": 1, "body": "Fixes #5", "headRefName": "x"},
            {"number": 2, "body": None, "headRefName": "issue-7"},
        ]
        state = {"4": {"status": "blocked"}, "9": {"status": "running"}}
        self.assertEqual([i["number"] for i in q.pending(issues, prs, state)], [2, 9])

    def test_finished_states(self):
        state = {str(n): {"status": s} for n, s in [(1, "done"), (2, "failed"), (3, "blocked"), (4, "running")]}
        self.assertEqual([i["number"] for i in q.pending([issue(n) for n in (1, 2, 3, 4, 5)], [], state)], [4, 5])


class SessionId(unittest.TestCase):
    def test_top_level_and_nested(self):
        self.assertEqual(q.session_id(["not json\n", json.dumps({"type": "step", "sessionID": "ses_a"})]), "ses_a")
        self.assertEqual(q.session_id([json.dumps({"type": "text", "part": {"sessionID": "ses_b"}})]), "ses_b")

    def test_none(self):
        self.assertIsNone(q.session_id([]))
        self.assertIsNone(q.session_id(["[]", json.dumps({"type": "x"})]))


class RefuseLogin(unittest.TestCase):
    def test_owner_refused_case_insensitive(self):
        self.assertIn("owner", q.refuse_login("Alice", "alice/repo"))

    def test_bot_allowed(self):
        self.assertIsNone(q.refuse_login("alice-bot", "alice/repo"))


class Prompt(unittest.TestCase):
    def test_contents(self):
        p = q.prompt_for(issue(12, "Crash on load", "It aborts."),
                         [{"author": {"login": "bob"}, "body": " Also on CPU. "}], "o/r", "main")
        for part in ["#12", "o/r", "Crash on load", "It aborts.", "Comment by bob:\nAlso on CPU.",
                     "branch issue-12, based on main", q.BLOCKED_FILE, "Don't push"]:
            self.assertIn(part, p)

    def test_empty_body_no_comments(self):
        p = q.prompt_for(issue(1, body=None), [], "o/r", "main")
        self.assertIn("(no description)", p)
        self.assertNotIn("Comments:", p)


if __name__ == "__main__":
    unittest.main()
