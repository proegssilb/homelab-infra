#!/usr/bin/python3
"""Keep the Forgejo deploy-key proxy's source allowlist at the Coder server's address.

Resolves the name given as the first argument (coder.<lab zone>) and writes one `allow` line
per IPv4 address to /etc/nginx/dynamic/forgejo-keys-allow.conf; nginx reloads only when the
list changed, and never with --no-reload (the push: it restarts nginx right after, and a reload
there would read config files the push just wrote before the restart relabels them for the
container, so it fails). No answer (no Coder server yet, e.g. early in a bootstrap) writes an empty
file: the deploy-key server's `deny all` then refuses everyone. Run by proxy-coder-allow.timer
and once per push, before nginx starts.
"""
import ipaddress
import os
import socket
import subprocess
import sys

PATH = "/etc/nginx/dynamic/forgejo-keys-allow.conf"


def resolve(name):
    try:
        infos = socket.getaddrinfo(name, None, socket.AF_INET, socket.SOCK_STREAM)
    except socket.gaierror:
        return []
    return sorted({str(ipaddress.IPv4Address(i[4][0])) for i in infos})


def main():
    name = sys.argv[1]
    reload = "--no-reload" not in sys.argv[2:]
    addrs = resolve(name)
    body = f"# {name}, written by proxy-coder-allow (empty: not resolvable).\n"
    body += "".join(f"allow {a};\n" for a in addrs)
    try:
        with open(PATH) as f:
            if f.read() == body:
                return
    except FileNotFoundError:
        pass
    tmp = PATH + ".tmp"
    with open(tmp, "w") as f:
        f.write(body)
    os.chmod(tmp, 0o644)
    os.replace(tmp, PATH)
    print(f"allowlist for {name}: {addrs or 'empty'}")
    if reload and subprocess.run(["systemctl", "is-active", "--quiet", "nginx.service"]).returncode == 0:
        subprocess.run(["systemctl", "reload", "nginx.service"], check=True)


if __name__ == "__main__":
    main()
