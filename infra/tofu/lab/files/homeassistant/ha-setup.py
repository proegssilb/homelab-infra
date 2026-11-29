#!/usr/bin/python3
"""ha-setup: put homeassistant's pushed config onto its data disk. Run by the push with Home
Assistant and Zigbee2MQTT stopped (it edits .storage files HA rewrites from memory).

Reads /etc/homeassistant/setup.json (non-secret settings, pushed) and the secrets the push
staged as one file each in /run/homelab-ha/ (tmpfs; removed here once used). Does what the
Ansible role did:
  - copies the pushed configuration.yaml / mosquitto.conf / resolv.conf into place;
  - writes secrets.yaml (recorder URL, OIDC secret) and Zigbee2MQTT's configuration.yaml;
  - installs the pinned hass-oidc-auth release (sha256-checked, marker file) when it differs;
  - owns only the reverse-proxy keys in .storage/http (HA 2026.x ignores http: in YAML);
  - seeds the UI-managed automations/scripts/scenes files and, only if none exists, the MQTT
    config entry (HA Container has no Supervisor to discover the broker).
Leaves every other custom component alone (HA's marketplace manages those).
"""
import hashlib
import io
import json
import os
import shutil
import tempfile
import urllib.parse
import urllib.request
import zipfile
from datetime import datetime, timezone

ETC = os.environ.get("HA_SETUP_ETC", "/etc/homeassistant")  # overridable for tests
RUN = os.environ.get("HA_SETUP_RUN", "/run/homelab-ha")
CONF = json.load(open(f"{ETC}/setup.json"))
DATA = CONF["data_dir"]
CFG = f"{DATA}/config"
STORE = f"{CFG}/.storage"


def secret(name):
    with open(f"{RUN}/{name}") as f:
        return f.read().strip()


def write(path, content, mode=0o644, owner=None):
    """Atomic write; returns True when the content changed."""
    try:
        if open(path).read() == content:
            os.chmod(path, mode)
            return False
    except FileNotFoundError:
        pass
    d = os.path.dirname(path)
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".ha-setup.")
    with os.fdopen(fd, "w") as f:
        f.write(content)
    os.chmod(tmp, mode)
    if owner:
        os.chown(tmp, *owner)
    os.replace(tmp, path)
    return True


def hex_bytes(h):
    assert len(h) % 2 == 0 and all(c in "0123456789abcdefABCDEF" for c in h), "not a hex string"
    return "[" + ", ".join(str(int(h[i:i + 2], 16)) for i in range(0, len(h), 2)) + "]"


# Directories (as the role made them).
for d in ("config/custom_components", "zigbee2mqtt", "mosquitto/config"):
    os.makedirs(f"{DATA}/{d}", mode=0o755, exist_ok=True)
os.makedirs(f"{DATA}/mosquitto/data", mode=0o750, exist_ok=True)
os.chown(f"{DATA}/mosquitto/data", 1883, 1883)
os.makedirs(STORE, mode=0o700, exist_ok=True)

# Pushed, non-secret files.
for src, dst in (("configuration.yaml", f"{CFG}/configuration.yaml"),
                 ("mosquitto.conf", f"{DATA}/mosquitto/config/mosquitto.conf"),
                 ("resolv.conf", f"{DATA}/resolv.conf")):
    write(dst, open(f"{ETC}/{src}").read())

# secrets.yaml (HA's !secret values). JSON strings are valid YAML scalars.
db_url = "postgresql://{u}:{p}@{h}/{n}".format(
    u=CONF["db_user"], p=urllib.parse.quote(secret("db_pass"), safe=""), h=CONF["db_host"], n=CONF["db_name"])
write(f"{CFG}/secrets.yaml",
      "# Written by ha-setup (Tofu push); values from Bitwarden.\n"
      f"recorder_db_url: {json.dumps(db_url)}\noidc_client_secret: {json.dumps(secret('oidc_client_secret'))}\n",
      0o600)

# Zigbee2MQTT: the network key and extended PAN ID as byte arrays, the PAN ID as a number.
z = CONF["z2m"]
write(f"{DATA}/zigbee2mqtt/configuration.yaml", f"""# Written by ha-setup (Tofu push): settings changed in the Z2M frontend are reverted on the
# next push; per-device names/options go to devices.yaml/groups.yaml, which it leaves alone.
version: 5

homeassistant:
  enabled: true

mqtt:
  base_topic: zigbee2mqtt
  server: mqtt://127.0.0.1:1883

serial:
  port: {json.dumps(f"tcp://{secret('z2m_coordinator_host')}:{z['port']}")}
  adapter: {z['adapter']}

advanced:
  channel: {z['channel']}
  network_key: {hex_bytes(secret('z2m_network_key'))}
  pan_id: {int(secret('z2m_pan_id'), 16)}
  ext_pan_id: {hex_bytes(secret('z2m_ext_pan_id'))}
  log_output:
    - console

frontend:
  enabled: true
  port: {z['frontend_port']}
  auth_token: {json.dumps(secret('z2m_frontend_auth_token'))}

devices: devices.yaml
groups: groups.yaml
""", 0o600)

# hass-oidc-auth: the release zip (the source tarball lacks the built CSS). The marker records
# version + checksum, so a change to either replaces the whole directory.
oidc = CONF["oidc_auth"]
dest = f"{CFG}/custom_components/auth_oidc"
want = f"{oidc['version']} {oidc['sha256']}"
try:
    have = open(f"{dest}/.ansible-version").read().strip()
except FileNotFoundError:
    have = ""
if have != want:
    url = f"https://github.com/christiaangoossens/hass-oidc-auth/releases/download/v{oidc['version']}/hass-oidc-auth.zip"
    blob = urllib.request.urlopen(url, timeout=60).read()
    got = hashlib.sha256(blob).hexdigest()
    if got != oidc["sha256"]:
        raise SystemExit(f"hass-oidc-auth {oidc['version']}: sha256 {got} != pinned {oidc['sha256']}")
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    zipfile.ZipFile(io.BytesIO(blob)).extractall(dest)
    write(f"{dest}/.ansible-version", want + "\n")
    print(f"installed hass-oidc-auth {oidc['version']}")

# .storage/http: own only the proxy keys; keep anything set in the UI.
http_path = f"{STORE}/http"
try:
    cur = json.load(open(http_path))
except FileNotFoundError:
    cur = {}
proxy = {"use_x_forwarded_for": True, "trusted_proxies": CONF["trusted_proxies"]}
defaults = {"server_port": 8123, "cors_allowed_origins": ["https://cast.home-assistant.io"],
            "login_attempts_threshold": -1, "ip_ban_enabled": True, "ssl_profile": "modern",
            "use_x_frame_options": True, "created_at": "1970-01-01T00:00:00+00:00",
            "error": None, "error_message": None}
data = cur.get("data", {})
pending = data.get("pending")
desired = {"version": 2, "minor_version": 2, "key": "http", "data": {
    "stable": {**defaults, **data.get("stable", {}), **proxy},
    # A pending config that already failed its trial is never applied again; a live trial
    # (a UI change awaiting confirmation) keeps proxy trust.
    "pending": {**pending, **proxy} if isinstance(pending, dict) and pending.get("error") is None else None,
    "yaml_migration_done": True}}
if desired != cur:
    write(http_path, json.dumps(desired, indent=2) + "\n", 0o600)
    print("updated .storage/http proxy trust")

# UI-managed YAML: only seeded, so configuration.yaml's !include resolves.
for f in ("automations.yaml", "scripts.yaml", "scenes.yaml"):
    if not os.path.exists(f"{CFG}/{f}"):
        write(f"{CFG}/{f}", "")

# MQTT config entry, only when none exists (a later UI reconfigure is kept).
ce_path = f"{STORE}/core.config_entries"
try:
    store = json.load(open(ce_path))
except FileNotFoundError:
    store = {"version": 1, "minor_version": 5, "key": "core.config_entries", "data": {"entries": []}}
if not any(e.get("domain") == "mqtt" for e in store["data"]["entries"]):
    now = datetime.now(timezone.utc).isoformat()
    store["data"]["entries"].append({
        "entry_id": hashlib.sha1(b"homeassistant-mqtt").hexdigest().upper()[:26],
        "domain": "mqtt", "title": "127.0.0.1", "data": {"broker": "127.0.0.1", "port": 1883},
        "options": {}, "version": 2, "minor_version": 1, "source": "user", "unique_id": None,
        "disabled_by": None, "discovery_keys": {}, "subentries": [],
        "pref_disable_new_entities": False, "pref_disable_polling": False,
        "created_at": now, "modified_at": now})
    write(ce_path, json.dumps(store, indent=2) + "\n")
    print("seeded the MQTT config entry")

shutil.rmtree(RUN, ignore_errors=True)
