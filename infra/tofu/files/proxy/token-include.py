#!/usr/bin/python3
"""Write a token from stdin as an nginx include: `set $<var> "<scheme> <value>";`.

Usage: token-include.py <var> <path> [min-length] [scheme]. The scheme defaults to `token`
(Forgejo's); `Bearer` for an upstream_bearer_secret vhost (proxy.tf). Refuses anything but letters and digits
(an nginx string can't then be broken out of) and values shorter than min-length. The file
is 0600 root; nginx's master (root) reads it at start and reload.
"""
import os
import re
import sys

var, path = sys.argv[1], sys.argv[2]
min_len = int(sys.argv[3]) if len(sys.argv) > 3 else 1
scheme = sys.argv[4] if len(sys.argv) > 4 else "token"
value = sys.stdin.read().strip()
if not re.fullmatch(r"[A-Za-z0-9]+", value) or len(value) < min_len:
    sys.exit(f"{var}: not {min_len}+ letters/digits; refusing to write it")
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write(f'set ${var} "{scheme} {value}";\n')
os.replace(tmp, path)
