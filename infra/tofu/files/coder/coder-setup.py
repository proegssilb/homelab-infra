#!/usr/bin/python3
"""Coder's Owner account and workspace template, applied by the push (tofu/coder.tf).

1. Waits for Coder to answer.
2. coder-admin: the Owner the push logs in as (and the break-glass login). A fresh database has no
   users, and Coder makes whoever reaches it first the Owner, so this also claims that at once.
   Created straight in the database (`coder server create-admin-user` in the container, which
   has the DB URL); a login that fails with another password means Bitwarden and Coder disagree:
   fix with `coder reset-password coder-admin` in the container.
3. Pushes the template only when its source or variables changed since the last successful push
   (sha256 of both, recorded in /var/lib/coder/template.pushed). A session for this push only,
   logged out again: no long-lived Owner token anywhere.
4. Coder Agents: makes sure the providers and models in setup.json's `agents` exist (created
   when missing, a provider's base URL put back when it differs). Models and providers added in
   the UI are left alone.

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
        # Coder's error bodies: a message and field validations, no secrets.
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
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
                        "--message", "Pushed by Tofu (tofu/coder.tf)"],
                       env=env, capture_output=True, text=True)
    # The CLI prints the plan (no secrets: the variables file holds none); show its tail.
    print("\n".join((r.stdout + r.stderr).strip().splitlines()[-15:]))
    if r.returncode:
        sys.exit(f"template push failed (rc {r.returncode})")


def why(body: dict) -> str:
    return "; ".join([body.get("message", "")] + [f"{v.get('field')}: {v.get('detail')}" for v in body.get("validations") or []])


def ensure_agents(token: str) -> None:
    status, org = api("GET", "/api/v2/organizations/default", token=token)
    if status != 200:
        sys.exit(f"default organization: HTTP {status}")
    for p in CFG.get("agents", {}).get("providers", []):
        status, have = api("GET", f"/api/v2/ai/providers/{p['name']}", token=token)
        if status == 404:
            # The lab's server ignores the key; Coder's OpenAI client wants one. Not a secret.
            status, have = api("POST", "/api/v2/ai/providers", {
                "type": p["type"], "name": p["name"], "display_name": p["display_name"],
                "enabled": True, "base_url": p["base_url"], "api_keys": [p["api_key"]]}, token)
            if status != 201:
                sys.exit(f"Coder Agents provider {p['name']}: create failed (HTTP {status}: {why(have)})")
            print(f"Coder Agents provider {p['name']}: created")
        elif status != 200:
            sys.exit(f"Coder Agents provider {p['name']}: HTTP {status}")
        elif have["base_url"] != p["base_url"] or not have["enabled"]:
            status, have = api("PATCH", f"/api/v2/ai/providers/{p['name']}",
                               {"base_url": p["base_url"], "enabled": True}, token)
            if status != 200:
                sys.exit(f"Coder Agents provider {p['name']}: update failed (HTTP {status}: {why(have)})")
            print(f"Coder Agents provider {p['name']}: updated")
        status, listed = api("GET", f"/api/v2/organizations/{org['id']}/chats/models", token=token)
        if status != 200:
            sys.exit(f"Coder Agents models: HTTP {status}: {why(listed)}")
        for m in p["models"]:
            if any(x["model"] == m["model"] and x["ai_provider_id"] == have["id"] for x in listed.get("models") or []):
                continue
            status, body = api("POST", f"/api/v2/organizations/{org['id']}/chats/models",
                               {"ai_provider_id": have["id"], **m}, token)
            if status != 201:
                sys.exit(f"Coder Agents model {m['model']}: create failed (HTTP {status}: {why(body)})")
            print(f"Coder Agents model {m['model']}: created")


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
        ensure_agents(token)
    finally:
        api("POST", "/api/v2/users/logout", {}, token)
    return 0


if __name__ == "__main__":
    sys.exit(main())
