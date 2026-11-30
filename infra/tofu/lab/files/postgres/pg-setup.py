#!/usr/bin/python3
"""Roles and databases of a Postgres VM (pg01, coderdb), applied by the push after PostgreSQL
starts (files/postgres/; tofu/lab/<vm>.tf pushes it with a setup.json beside it).

Idempotent: creates each app's login role and database (owned by the role) if missing, sets the
role's password from Bitwarden on every run, and creates the extensions an app needs. Passwords
come from <secrets_dir>/<app> (setup.json; written by the push, deleted here) and reach psql on stdin,
never on a command line. Prints no secrets. A restored database keeps its data: nothing here
drops or rewrites anything but passwords.
"""
import json
import os
import subprocess
import sys
import time

CFG = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "setup.json")))
SECRETS = CFG["secrets_dir"]


def psql(sql: str, db: str = "postgres") -> None:
    r = subprocess.run(["podman", "exec", "-i", "postgres", "psql", "-U", "postgres", "-X", "-q",
                        "-v", "ON_ERROR_STOP=1", "-d", db], input=sql, text=True, capture_output=True)
    if r.returncode:
        # psql echoes the failing statement; never print it (it may hold a password).
        sys.exit(f"psql on {db} failed (rc {r.returncode})")


def lit(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


def wait_ready() -> None:
    for _ in range(120):
        if subprocess.run(["podman", "exec", "postgres", "pg_isready", "-q", "-U", "postgres", "-h", "/var/run/postgresql"]).returncode == 0:
            return
        time.sleep(5)
    sys.exit("PostgreSQL not ready within 10 min")


def main() -> int:
    wait_ready()
    for app, spec in CFG["apps"].items():
        path = f"{SECRETS}/{app}"
        with open(path) as f:
            password = f.read().strip()
        try:
            psql(
                f"SELECT format('CREATE ROLE %I LOGIN', {lit(app)}) "
                f"WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = {lit(app)})\\gexec\n"
                f'ALTER ROLE "{app}" LOGIN PASSWORD {lit(password)};\n'
                f"SELECT format('CREATE DATABASE %I OWNER %I', {lit(app)}, {lit(app)}) "
                f"WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = {lit(app)})\\gexec\n"
            )
        finally:
            os.remove(path)
        for ext in spec.get("extensions", []):
            psql(f'CREATE EXTENSION IF NOT EXISTS "{ext}";\n', db=app)
        print(f"{app}: role, database{', extensions' if spec.get('extensions') else ''} ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
