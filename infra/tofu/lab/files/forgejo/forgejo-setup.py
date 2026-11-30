#!/usr/bin/python3
"""Forgejo's Authentik login source and the Actions runner's registration, applied by the push
after Forgejo starts (tofu/lab/forgejo.tf). Idempotent, like the Ansible role it replaces.

1. Authentik: adds the OAuth2 source "Authentik" if missing (client secret from
   /run/homelab-forgejo/oidc_client_secret), else keeps its scopes current.
2. The runner: `forgejo-cli actions register` with the shared secret
   (/run/homelab-forgejo/runner_secret), so a runner holding the same secret connects with no
   one-time token. Same secret -> same runner. --keep-labels: without it, register blanks the
   runner's labels until it reconnects.
Secrets reach the CLI on stdin or in its argv inside the container only (the role did the
same for add-oauth), are deleted here, and are never printed.
"""
import json
import os
import re
import subprocess
import sys
import time

CFG = json.load(open("/etc/forgejo/setup.json"))
SECRETS = "/run/homelab-forgejo"


def forgejo(*args, stdin=None):
    return subprocess.run(["podman", "exec", "-i", "--user", "1000", "forgejo-app", "forgejo", *args],
                          input=stdin, text=True, capture_output=True)


def secret(name):
    path = f"{SECRETS}/{name}"
    with open(path) as f:
        value = f.read().strip()
    os.remove(path)
    return value


def main() -> int:
    oidc = secret("oidc_client_secret")
    runner = secret("runner_secret")
    for _ in range(120):
        r = forgejo("admin", "auth", "list")
        if r.returncode == 0:
            break
        time.sleep(5)
    else:
        sys.exit("forgejo admin auth list kept failing for 10 min")

    m = re.search(r"^(\d+)\s+Authentik\s", r.stdout, re.M)
    if m:
        u = forgejo("admin", "auth", "update-oauth", "--id", m.group(1), "--scopes", CFG["scopes"])
        if u.returncode:
            sys.exit(f"update-oauth failed (rc {u.returncode})")
        print(f"Authentik source {m.group(1)}: scopes current")
    else:
        a = forgejo("admin", "auth", "add-oauth", "--name", "Authentik", "--provider", "openidConnect",
                    "--key", CFG["oidc_client_id"], "--secret", oidc,
                    "--auto-discover-url", CFG["oidc_discovery_url"], "--scopes", CFG["scopes"])
        if a.returncode:
            sys.exit(f"add-oauth failed (rc {a.returncode}); output withheld")
        print("Authentik source: added")

    # forgejo-cli takes stdin verbatim and wants exactly the secret (40 characters, no newline).
    # --secret-stdin is a string flag whose value is ignored: "-" keeps it from swallowing the
    # next argument.
    reg = forgejo("forgejo-cli", "actions", "register", "--name", CFG["runner_name"],
                  "--secret-stdin", "-", "--keep-labels", stdin=runner)
    if reg.returncode:
        sys.exit(f"runner registration failed (rc {reg.returncode})")
    print(f"runner {CFG['runner_name']}: registered")
    return 0


if __name__ == "__main__":
    sys.exit(main())
