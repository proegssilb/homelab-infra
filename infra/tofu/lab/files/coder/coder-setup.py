#!/usr/bin/python3
"""Coder's Owner account and workspace template, applied by the push (tofu/lab/coder.tf).

1. Waits for Coder to answer.
2. coder-admin: the Owner the push logs in as (and the break-glass login). A fresh database has no
   users, and Coder makes whoever reaches it first the Owner, so this also claims that at once.
   Created straight in the database (`coder server create-admin-user` in the container, which
   has the DB URL); a login that fails with another password means Bitwarden and Coder disagree:
   fix with `coder reset-password coder-admin` in the container.
3. Pushes the template only when its source or variables changed since the last successful push
   (sha256 of both, recorded in /var/lib/coder/template.pushed). A session for this push only,
   logged out again: no long-lived Owner token anywhere.

The password comes from /run/homelab-coder/admin_password (written by the push, deleted here)
and reaches Coder in a JSON body or the container's environment, never a command line. Prints
no secrets.
"""
import hashlib
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

CFG = json.load(open("/etc/coder/setup.json"))
URL = "http://127.0.0.1:7080"
SECRET = "/run/homelab-coder/admin_password"
TEMPLATE_DIR = "/etc/coder/templates"
STATE = "/var/lib/coder/template.pushed"


def api(method: str, path: str, body=None, token=None) -> tuple[int, dict]:
    req = urllib.request.Request(URL + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Content-Type": "application/json",
                                          **({"Coder-Session-Token": token} if token else {})})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        return e.code, {}


def wait_healthy() -> None:
    for _ in range(120):
        try:
            with urllib.request.urlopen(URL + "/healthz", timeout=5) as r:
                if r.status == 200:
                    return
        except (urllib.error.URLError, OSError):
            pass
        time.sleep(5)
    sys.exit("Coder not answering /healthz within 10 min")


def login(password: str) -> str | None:
    status, body = api("POST", "/api/v2/users/login", {"email": CFG["admin_email"], "password": password})
    if status == 201:
        return body["session_token"]
    if status == 401:
        return None
    sys.exit(f"coder-admin login: unexpected HTTP {status}")


def create_admin(password: str) -> None:
    env = dict(os.environ, CODER_USERNAME=CFG["admin_username"], CODER_EMAIL=CFG["admin_email"],
               CODER_PASSWORD=password)
    r = subprocess.run(["podman", "exec", "-e", "CODER_USERNAME", "-e", "CODER_EMAIL", "-e", "CODER_PASSWORD",
                        "coder", "coder", "server", "create-admin-user"],
                       env=env, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"create-admin-user failed (rc {r.returncode}); output withheld")
    print("coder-admin: created (Owner)")


def wanted_state() -> str:
    h = hashlib.sha256()
    for name in sorted(os.listdir(TEMPLATE_DIR)):
        path = os.path.join(TEMPLATE_DIR, name)
        if os.path.isdir(path):
            for sub in sorted(os.listdir(path)):
                h.update(f"{name}/{sub}\n".encode())
                h.update(open(os.path.join(path, sub), "rb").read())
        else:
            h.update(f"{name}\n".encode())
            h.update(open(path, "rb").read())
    return h.hexdigest()


def push_template(token: str) -> None:
    name = CFG["template"]
    env = dict(os.environ, CODER_URL=URL, CODER_SESSION_TOKEN=token)
    # The token goes in through the environment (-e NAME inherits it), never argv.
    r = subprocess.run(["podman", "exec", "-e", "CODER_URL", "-e", "CODER_SESSION_TOKEN", "coder",
                        "coder", "templates", "push", name,
                        "--directory", f"/coder-templates/{name}", "--yes",
                        "--variables-file", f"/coder-templates/{name}.vars.yml",
                        "--message", "Pushed by Tofu (tofu/lab/coder.tf)"],
                       env=env, capture_output=True, text=True)
    # The CLI prints the plan (no secrets: the variables file holds none); show its tail.
    print("\n".join((r.stdout + r.stderr).strip().splitlines()[-15:]))
    if r.returncode:
        sys.exit(f"template push failed (rc {r.returncode})")


def main() -> int:
    with open(SECRET) as f:
        password = f.read().strip()
    os.remove(SECRET)
    wait_healthy()

    token = login(password)
    if token is None:
        create_admin(password)
        token = login(password)
        if token is None:
            sys.exit("coder-admin exists with another password (fix with coder reset-password)")
    try:
        want = wanted_state()
        have = open(STATE).read().strip() if os.path.exists(STATE) else ""
        if want == have:
            print(f"template {CFG['template']}: unchanged")
        else:
            push_template(token)
            with open(STATE, "w") as f:
                f.write(want + "\n")
            print(f"template {CFG['template']}: pushed")
    finally:
        api("POST", "/api/v2/users/logout", {}, token)
    return 0


if __name__ == "__main__":
    sys.exit(main())
