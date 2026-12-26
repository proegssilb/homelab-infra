"""Tests for the bootc disk versions, against a simulated Forgejo: what a build publishes under
(.forgejo/scripts/build_version.py) and which disk an image tag means (disk-version.py, and the
copy in blade02's mirror). Run: python3 infra/scripts/test_disk_version.py"""
import datetime
import importlib.util
import io
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SHA = "516fd183c1424d0c65c664c2085a2e46a01524e2"
NOW = datetime.datetime(2026, 12, 28, 4, 17, tzinfo=datetime.timezone.utc)
VERSION, REVISION = "org.opencontainers.image.version", "org.opencontainers.image.revision"


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem.replace("-", "_"), path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


build = load(ROOT / ".forgejo/scripts/build_version.py")
disk = load(ROOT / "infra/scripts/disk-version.py")


def mirror_tag_version():
    """The mirror's tag_version, cut out of its Jinja template (the function has no Jinja)."""
    src = (ROOT / "infra/ansible/roles/bootc_disk_mirror/templates/bootc-disk-mirror.py.j2").read_text()
    body = src[src.index("def tag_version("):src.index("def mirror(")]
    space = {"FORGEJO": "https://r", "get_json": None, "sys": __import__("sys"), "urllib": urllib}
    exec(body, space)
    return space


def registry(labels):
    def get_json(url, headers=None):
        if "/token" in url:
            return {"token": "t"}
        if "/manifests/" in url:
            return {"config": {"digest": "sha256:0"}}
        return {"config": {"Labels": labels}}
    return get_json


class BuildVersion(unittest.TestCase):
    def version(self, base, status):
        def urlopen(req, timeout):
            self.assertEqual(req.get_method(), "HEAD")
            self.assertEqual(req.full_url, f"https://r/pkg/{base}/d.qcow2")
            if status != 200:
                raise urllib.error.HTTPError(req.full_url, status, "", {}, io.BytesIO())
            return mock.MagicMock()
        with mock.patch.object(build.urllib.request, "urlopen", urlopen):
            return build.build_version(base, "https://r/pkg", "d.qcow2", NOW)

    def test_first_build(self):
        self.assertEqual(self.version(SHA[:12], 404), "516fd183c142")

    def test_rebuild_of_a_published_commit(self):
        self.assertEqual(self.version(SHA[:12], 200), "516fd183c142-202612280417")

    def test_branch_rebuild_still_looks_like_a_branch(self):
        self.assertEqual(self.version("branch-" + SHA[:12], 200), "branch-516fd183c142-202612280417")

    def test_registry_trouble_is_an_error(self):
        with self.assertRaises(urllib.error.HTTPError):
            self.version(SHA[:12], 502)


class TagVersion(unittest.TestCase):
    def both(self, labels):
        with mock.patch.object(disk, "get_json", registry(labels)):
            tofu = disk.tag_version("r", "o/bootc-base", "stable")
        space = mirror_tag_version()
        space["get_json"] = registry(labels)
        self.assertEqual(space["tag_version"]("o/bootc-base", "stable"), tofu)
        return tofu

    def test_first_build(self):
        self.assertEqual(self.both({VERSION: SHA[:12], REVISION: SHA}), SHA[:12])

    def test_rebuild(self):
        self.assertEqual(self.both({VERSION: SHA[:12] + "-202612280417", REVISION: SHA}),
                         "516fd183c142-202612280417")

    def test_image_without_the_version_label(self):
        self.assertEqual(self.both({REVISION: SHA}), SHA[:12])

    def test_no_labels(self):
        with self.assertRaises(SystemExit):
            self.both(None)


if __name__ == "__main__":
    unittest.main()
