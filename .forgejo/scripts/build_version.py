#!/usr/bin/env python3
"""The version a build publishes its disk image under, unique per build.

    build_version.py BASE PACKAGE_URL FILE

BASE (<sha12>, or branch-<sha12>) the first time a commit is built. Once PACKAGE_URL/BASE/FILE
exists, the build is a rebuild of the same commit (the weekly run, when main hasn't moved) and
gets BASE-<YYYYMMDDHHMM> (UTC): Forgejo refuses to replace a published file (409), and mustn't,
since :stable, installs and blade02's mirror may still use it. Prints the version.

Anything but "there" or "not there" from the registry is an error: better here than after the
build and its tests.
"""
import datetime
import sys
import urllib.error
import urllib.request


def published(url: str) -> bool:
    try:
        with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60):
            return True
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return False
        raise


def build_version(base: str, package_url: str, file: str, now: datetime.datetime) -> str:
    if not published(f"{package_url}/{base}/{file}"):
        return base
    return f"{base}-{now:%Y%m%d%H%M}"


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    try:
        print(build_version(*sys.argv[1:], datetime.datetime.now(datetime.timezone.utc)))
    except OSError as e:
        sys.exit(f"build_version: can't tell whether {sys.argv[1]} is published: {e}")
