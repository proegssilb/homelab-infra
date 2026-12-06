#!/usr/bin/env python3
"""Merge the Coder template's Pi settings (JSON on stdin) into a Pi settings.json.

  pi_settings.py ~/.pi/agent/settings.json < template.json

Pi writes that file too (/trust decisions, `pi install`, /settings), so the template can't own it
whole. The template's keys win; a null value removes the key. For the resource lists ("packages",
"extensions") the template owns only the entries under /opt/pi-packages/ (what it installs): those
are replaced by its list, the user's own entries are kept. Stdlib only; test: pi_settings_test.py.
"""
import json
import os
import sys
import tempfile

OWNED_PREFIX = "/opt/pi-packages/"
LISTS = ("packages", "extensions")


def owned(entry):
    source = entry.get("source") if isinstance(entry, dict) else entry
    return isinstance(source, str) and source.startswith(OWNED_PREFIX)


def merge(current, template):
    out = dict(current)
    for key, value in template.items():
        if key in LISTS:
            kept = [e for e in out.get(key) or [] if not owned(e)]
            merged = kept + list(value or [])
            if merged:
                out[key] = merged
            else:
                out.pop(key, None)
        elif value is None:
            out.pop(key, None)
        else:
            out[key] = value
    return out


def main(path):
    template = json.load(sys.stdin)
    try:
        with open(path) as f:
            current = json.load(f)
    except FileNotFoundError:
        current = {}
    except ValueError:
        sys.exit(f"{path} isn't valid JSON; fix or remove it, then restart the workspace")
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".settings.")
    with os.fdopen(fd, "w") as f:
        json.dump(merge(current, template), f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


if __name__ == "__main__":
    main(sys.argv[1])
