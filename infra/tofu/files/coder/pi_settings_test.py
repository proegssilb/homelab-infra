"""Tests for proxmox-vm/pi_settings.py (run from this directory:
python3 -m unittest pi_settings_test). Kept outside the template dir so it isn't pushed to Coder."""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "proxmox-vm"))
import pi_settings as s  # noqa: E402


class Merge(unittest.TestCase):
    def test_template_keys_win_user_keys_kept(self):
        out = s.merge({"defaultModel": "x", "theme": "dark"}, {"defaultModel": "qwen4"})
        self.assertEqual(out, {"defaultModel": "qwen4", "theme": "dark"})

    def test_null_removes(self):
        self.assertEqual(s.merge({"defaultModel": "x", "theme": "dark"}, {"defaultModel": None}), {"theme": "dark"})

    def test_lists_replace_only_owned_entries(self):
        current = {"packages": ["npm:mine@1", "/opt/pi-packages/pi-continuity/0.4.0",
                                {"source": "/opt/pi-packages/old", "extensions": []}]}
        out = s.merge(current, {"packages": ["/opt/pi-packages/pi-continuity/0.5.0"]})
        self.assertEqual(out["packages"], ["npm:mine@1", "/opt/pi-packages/pi-continuity/0.5.0"])

    def test_empty_list_drops_key_when_nothing_left(self):
        out = s.merge({"extensions": ["/opt/pi-packages/a.ts"]}, {"extensions": []})
        self.assertNotIn("extensions", out)
        out = s.merge({"extensions": ["~/mine.ts", "/opt/pi-packages/a.ts"]}, {"extensions": []})
        self.assertEqual(out["extensions"], ["~/mine.ts"])


if __name__ == "__main__":
    unittest.main()
