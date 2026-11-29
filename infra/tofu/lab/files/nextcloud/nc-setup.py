#!/usr/bin/python3
"""Nextcloud's settings, applied by the push after the containers start (tofu/lab/nextcloud.tf).

Idempotent: every run sets the same values. Waits for Nextcloud to finish installing (first
start) or upgrading (image update), then sets the system settings, enables and disables apps,
points Nextcloud Office at Collabora and configures the Authentik login. Settings come from
/etc/nextcloud/setup.json (rendered by Tofu); the OIDC client secret from
/run/homelab-nextcloud/oidc_client_secret (written from Bitwarden by the push, deleted here).
Never prints a secret: a failing occ call reports only its subcommand.
"""
import json
import os
import subprocess
import sys
import time
import urllib.request

CFG = json.load(open("/etc/nextcloud/setup.json"))
SECRET_FILE = "/run/homelab-nextcloud/oidc_client_secret"


def occ(*args: str, tolerate: str = "") -> str:
    r = subprocess.run(["podman", "exec", "-u", "www-data", "nextcloud-app", "php", "occ", "--no-interaction", *args],
                       text=True, capture_output=True)
    if r.returncode and tolerate and tolerate in r.stdout + r.stderr:
        print(f"occ {args[0]} {args[1]}: {tolerate} (left as is)")
        return ""
    if r.returncode:
        sys.exit(f"occ {args[0]} failed (rc {r.returncode}): {(r.stdout + r.stderr).strip()[-400:]}")
    return r.stdout


def wait_ready() -> None:
    deadline = time.time() + 900
    last = None
    while time.time() < deadline:
        try:
            with urllib.request.urlopen("http://127.0.0.1:8080/status.php", timeout=5) as resp:
                last = json.load(resp)
            if last.get("installed") and not last.get("maintenance") and not last.get("needsDbUpgrade"):
                return
        except Exception as e:  # not up yet
            last = str(e)
        time.sleep(5)
    sys.exit(f"Nextcloud not ready within 15 min: {last}")


def main() -> int:
    wait_ready()

    for key, value in CFG["system"].items():
        kind = "boolean" if isinstance(value, bool) else "integer" if isinstance(value, int) else "string"
        val = str(value).lower() if isinstance(value, bool) else str(value)
        occ("config:system:set", key, f"--type={kind}", f"--value={val}")
    occ("background:cron")

    apps = json.loads(occ("app:list", "--output=json"))
    for app in CFG["apps_disable"]:
        if app in apps["enabled"]:
            # Some shipped apps are always on in newer Nextcloud; their settings handle those.
            occ("app:disable", app, tolerate="can't be disabled")
    for app in CFG["apps_enable"]:
        if app in apps["disabled"]:
            occ("app:enable", app)
        elif app not in apps["enabled"]:
            occ("app:install", app)

    for app, settings in CFG["app_config"].items():
        for key, value in settings.items():
            occ("config:app:set", app, key, f"--value={value}")

    for key, value in CFG["richdocuments"].items():
        occ("config:app:set", "richdocuments", key, f"--value={value}")
    occ("richdocuments:activate-config")

    oidc = CFG["oidc"]
    with open(SECRET_FILE) as f:
        secret = f.read().strip()
    try:
        occ("user_oidc:provider", oidc["name"],
            f"--clientid={oidc['client_id']}", f"--clientsecret={secret}",
            f"--discoveryuri={oidc['discovery_uri']}", f"--scope={oidc['scope']}",
            "--unique-uid=0", "--mapping-uid=preferred_username",
            "--mapping-display-name=name", "--mapping-email=email")
    finally:
        os.remove(SECRET_FILE)
    # 0 = the login page sends people straight to Authentik; the local admin logs in at
    # /login?direct=1 (break-glass when Authentik is down).
    occ("config:app:set", "user_oidc", "allow_multiple_user_backends", "--value=0")
    print("nextcloud settings applied")
    return 0


if __name__ == "__main__":
    sys.exit(main())
