#!/usr/bin/python3
"""Forgejo's Authentik login source and the Actions runner's registration, applied by the push
after Forgejo starts (tofu/forgejo.tf). Idempotent, like the Ansible role it replaces.

1. Authentik: adds the OAuth2 source "Authentik" if missing (client secret from
   /run/homelab-forgejo/oidc_client_secret), else keeps its scopes current.
2. The runner: `forgejo-cli actions register` with the shared secret
   (/run/homelab-forgejo/runner_secret), so a runner holding the same secret connects with no
   one-time token. Same secret -> same runner. --keep-labels: without it, register blanks the
   runner's labels until it restarts (it declares them only then), and no job matches it.
   --scope: only repos of CFG["runner_owner"] may use it.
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


def runner_labels():
    """The labels Forgejo holds for the runner, as a set (empty: not registered, or blanked)."""
    r = subprocess.run(["podman", "exec", "-i", "forgejo-db", "psql", "-U", "forgejo", "-d", "forgejo",
                        "-At", "-v", "ON_ERROR_STOP=1", "-v", f"name={CFG['runner_name']}"],
                       input="SELECT agent_labels FROM action_runner WHERE name = :'name' "
                             "AND coalesce(deleted, 0) = 0;",
                       text=True, capture_output=True)
    if r.returncode:
        sys.exit(f"reading the runner's labels failed (rc {r.returncode}): {r.stderr.strip()[:200]}")
    return {label for row in r.stdout.splitlines() for label in json.loads(row or "[]") or [] if label}


def user_exists(name):
    r = subprocess.run(["podman", "exec", "-i", "forgejo-db", "psql", "-U", "forgejo", "-d", "forgejo",
                        "-At", "-v", "ON_ERROR_STOP=1", "-v", f"name={name}"],
                       input="SELECT count(*) FROM \"user\" WHERE lower_name = lower(:'name');",
                       text=True, capture_output=True)
    if r.returncode:
        sys.exit(f"looking up the user {name} failed (rc {r.returncode}): {r.stderr.strip()[:200]}")
    return r.stdout.strip() != "0"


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
    # --secret-stdin takes no value since Forgejo 17 (it was a string flag before): with a "-"
    # after it, --keep-labels was silently ignored and the runner lost its labels.
    before = runner_labels()
    # Only the owner's repos may use the runner. On an empty Forgejo the owner has no account yet
    # and --scope would fail the push: register for everyone then; the next push narrows it.
    scope = ["--scope", CFG["runner_owner"]] if user_exists(CFG["runner_owner"]) else []
    if not scope:
        print(f"warning: no user {CFG['runner_owner']} yet, so any repo can use runner "
              f"{CFG['runner_name']}: push again after their first login")
    reg = forgejo("forgejo-cli", "actions", "register", "--name", CFG["runner_name"],
                  "--secret-stdin", "--keep-labels", *scope, stdin=runner)
    if reg.returncode:
        sys.exit(f"runner registration failed (rc {reg.returncode})")
    if before and not runner_labels():
        sys.exit(f"registering runner {CFG['runner_name']} blanked its labels, so no CI job will start: "
                 f"restart forgejo-runner.service on it")
    print(f"runner {CFG['runner_name']}: registered")
    return 0


if __name__ == "__main__":
    sys.exit(main())
