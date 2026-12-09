#!/usr/bin/env python3
"""Which bootc-base-disk version matches an image tag (normally :stable).

CI publishes each release build's disk as generic package bootc-base-disk, version = the
first 12 characters of the commit (.forgejo/workflows/bootc-base.yml), and labels the image
with that commit (org.opencontainers.image.revision). So the disk for a tag is the tag's
revision label, cut to 12. New VMs install from the disk :stable points at
(docs/bootc-lab-design.md): a newer disk would be "updated" backwards on first boot.

Called by Tofu as an `external` data source (tofu/main.tf): reads {"registry", "repository",
"tag"} as JSON on stdin, prints {"version": "<sha12>"}. Anonymous pull; the token stays here,
never in state. Also runnable by hand:
  echo '{"registry":"code.example.com","repository":"minifig/bootc-base","tag":"stable"}' \
    | scripts/bootc-stable-version.py
"""
import json
import sys
import urllib.parse
import urllib.request

MANIFEST_TYPES = ", ".join([
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


def get_json(url, headers=None):
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


def stable_version(registry, repository, tag):
    base = f"https://{registry}"
    scope = urllib.parse.urlencode({"service": "container_registry", "scope": f"repository:{repository}:pull"})
    token = get_json(f"{base}/v2/token?{scope}")["token"]
    auth = {"Authorization": f"Bearer {token}"}
    manifest = get_json(f"{base}/v2/{repository}/manifests/{tag}", {**auth, "Accept": MANIFEST_TYPES})
    if "config" not in manifest:
        # CI tags with --prefer-index=false, so the tag is the build's own manifest; an
        # index here means it was retagged some other way.
        raise SystemExit(f"{repository}:{tag} is not a single-image manifest ({manifest.get('mediaType')})")
    config = get_json(f"{base}/v2/{repository}/blobs/{manifest['config']['digest']}", auth)
    revision = (config.get("config", {}).get("Labels") or {}).get("org.opencontainers.image.revision", "")
    if len(revision) < 12:
        raise SystemExit(f"{repository}:{tag} has no org.opencontainers.image.revision label")
    return revision[:12]


def main():
    q = json.load(sys.stdin)
    try:
        version = stable_version(q["registry"], q["repository"], q["tag"])
    except OSError as e:  # urllib errors: the registry is down or the tag is missing
        raise SystemExit(f"can't read {q['registry']}/{q['repository']}:{q['tag']}: {e}. "
                         "In a rebuild from scratch, set the tfvar install_disk_version.")
    json.dump({"version": version}, sys.stdout)


if __name__ == "__main__":
    main()
