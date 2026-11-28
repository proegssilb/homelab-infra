#!/usr/bin/python3
"""Build the ups job's file_sd targets (obs01; tofu/lab/obs01.tf), run by the push after its secrets.

The UPS cards' addresses and snmp_exporter modules are private (Bitwarden, one item each), so
they arrive as files in SECRET_DIR (<index>-address, <index>-module); the names (the instance
labels) are public and come from NAMES_FILE, in the same order as the Bitwarden list.
"""
import json
import os

SECRET_DIR = "/etc/prometheus-sd/ups"
NAMES_FILE = "/etc/homelab/prometheus/ups-names.json"
OUTPUT_FILE = "/var/lib/prometheus-targets/ups.json"


def read(path):
    with open(path) as f:
        return f.read().strip()


groups = []
for i, name in enumerate(json.loads(read(NAMES_FILE))):
    groups.append({
        "targets": [read(f"{SECRET_DIR}/{i}-address")],
        "labels": {"__param_module": read(f"{SECRET_DIR}/{i}-module"), "instance": name},
    })

tmp = OUTPUT_FILE + ".tmp"
with open(tmp, "w") as f:
    json.dump(groups, f, indent=2)
os.chmod(tmp, 0o644)
os.replace(tmp, OUTPUT_FILE)
print(f"wrote {len(groups)} UPS targets")
