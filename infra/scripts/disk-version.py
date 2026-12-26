#!/usr/bin/env python3
"""Which version of a disk package Tofu installs from, so no version is pinned in code.

Called by Tofu as an `external` data source: reads a JSON query on stdin, prints
{"version": "<version>"}. Two kinds of query:

  {"registry", "repository", "tag"}   the bootc install disk (tofu/main.tf): the version the
      image tag (normally :stable) was built from. CI publishes each release build's disk as
      generic package bootc-base-disk, version = the commit's first 12 characters, plus a
      timestamp for a rebuild of the same commit (.forgejo/workflows/bootc-base.yml), and labels
      the image with it (org.opencontainers.image.version; an image without that label counts as
      its commit's first build). New VMs install from the disk :stable points at
      (docs/bootc-lab-design.md): a newer one would be "updated" backwards on first boot.

  {"registry", "owner", "package"}    the newest release version of a generic package
      (branch-* builds skipped), e.g. workspace-base-disk (tofu/coder_proxmox.tf). CI
      publishes a release version only after its boot test passes.

Anonymous reads; the registry token stays here, never in state. Runnable by hand:
  echo '{"registry":"code.example.com","repository":"minifig/bootc-base","tag":"stable"}' \
    | scripts/disk-version.py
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


def tag_version(registry, repository, tag):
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
    labels = config.get("config", {}).get("Labels") or {}
    version = labels.get("org.opencontainers.image.version") or labels.get("org.opencontainers.image.revision", "")[:12]
    if not version:
        raise SystemExit(f"{repository}:{tag} has no org.opencontainers.image.version or .revision label")
    return version


def newest_release(registry, owner, package):
    releases, page = [], 1
    while True:
        q = urllib.parse.urlencode({"type": "generic", "q": package, "limit": 50, "page": page})
        batch = get_json(f"https://{registry}/api/v1/packages/{owner}?{q}")
        if not batch:
            break
        releases += [p for p in batch if p["name"] == package and not p["version"].startswith("branch-")]
        page += 1
    if not releases:
        raise SystemExit(f"{owner}/{package}: no release versions on {registry}")
    return max(releases, key=lambda p: p["created_at"])["version"]


def main():
    q = json.load(sys.stdin)
    what = f"{q['repository']}:{q['tag']}" if "tag" in q else f"{q['owner']}/{q['package']}"
    try:
        if "tag" in q:
            version = tag_version(q["registry"], q["repository"], q["tag"])
        else:
            version = newest_release(q["registry"], q["owner"], q["package"])
    except OSError as e:  # urllib errors: Forgejo is down, or the tag/package is missing
        raise SystemExit(f"can't read {what} on {q['registry']}: {e}. In a rebuild from scratch, "
                         "set the tfvars install_disk_version / workspace_disk_version.")
    json.dump({"version": version}, sys.stdout)


if __name__ == "__main__":
    main()
