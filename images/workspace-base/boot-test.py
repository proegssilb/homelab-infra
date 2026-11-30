#!/usr/bin/env python3
"""boot-test.py DISK: boot a throwaway overlay of DISK the way a Coder workspace starts
(NoCloud seed with a `coder` user), then check it through the QEMU guest agent:
the agent answers, cloud-init finished, and the tools the template relies on are there.
A disk that fails this is never published."""
import base64
import json
import os
import socket
import subprocess
import sys
import tempfile
import time

CHECK = r"""
set -e
cloud-init status --wait >/dev/null || true
cloud-init status --long
test "$(cloud-init status | sed -n 's/^status: //p')" = done
id coder
for c in curl sudo git; do command -v "$c"; done   # dash's command -v checks only its first name
systemctl is-enabled systemd-timesyncd
systemctl is-active qemu-guest-agent
"""


class Agent:
    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(path)
        self.buf = b""

    def call(self, cmd, timeout=10, **args):
        msg = {"execute": cmd}
        if args:
            msg["arguments"] = args
        self.s.settimeout(timeout)
        self.s.sendall(json.dumps(msg).encode() + b"\n")
        while True:
            while b"\n" not in self.buf:
                chunk = self.s.recv(65536)
                if not chunk:
                    raise ConnectionError("agent socket closed")
                self.buf += chunk
            line, self.buf = self.buf.split(b"\n", 1)
            if not line.strip():
                continue
            reply = json.loads(line)
            if "error" in reply:
                raise RuntimeError(f"{cmd}: {reply['error']}")
            return reply["return"]

    def sync(self, n):
        """guest-sync until it echoes n. Requests sent before the agent started are queued in
        the serial port and answered once it's up, so drain those replies afterwards too."""
        while self.call("guest-sync", timeout=5, id=n) != n:
            pass
        self.s.settimeout(3)
        try:
            while self.s.recv(65536):
                pass
        except (socket.timeout, TimeoutError):
            pass
        self.buf = b""


def main():
    disk = os.path.abspath(sys.argv[1])
    with tempfile.TemporaryDirectory() as d:
        overlay = os.path.join(d, "test.qcow2")
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", disk, overlay, "10G"], check=True)
        with open(os.path.join(d, "meta-data"), "w") as f:
            f.write("instance-id: boot-test\nlocal-hostname: boot-test\n")
        with open(os.path.join(d, "user-data"), "w") as f:
            f.write("#cloud-config\nusers:\n  - name: coder\n    sudo: ALL=(ALL) NOPASSWD:ALL\n    shell: /bin/bash\n")
        seed = os.path.join(d, "seed.iso")
        subprocess.run(["genisoimage", "-quiet", "-output", seed, "-volid", "cidata", "-joliet", "-rock",
                        os.path.join(d, "user-data"), os.path.join(d, "meta-data")], check=True)
        qga = os.path.join(d, "qga.sock")
        console = os.path.join(d, "console.log")
        kvm = ["-enable-kvm", "-cpu", "host"] if os.access("/dev/kvm", os.W_OK) else []
        vm = subprocess.Popen([
            "qemu-system-x86_64", *kvm, "-m", "2048", "-smp", "2", "-nographic", "-monitor", "none",
            "-serial", f"file:{console}",
            # The disk on virtio-scsi like the Proxmox template (scsi1).
            "-device", "virtio-scsi-pci,id=scsi0",
            "-drive", f"file={overlay},if=none,id=os,format=qcow2",
            "-device", "scsi-hd,drive=os,bus=scsi0.0",
            "-drive", f"file={seed},if=none,id=seed,format=raw,media=cdrom,readonly=on",
            "-device", "ide-cd,drive=seed",
            "-netdev", "user,id=n0", "-device", "virtio-net-pci,netdev=n0",
            "-chardev", f"socket,id=qga0,path={qga},server=on,wait=off",
            "-device", "virtio-serial", "-device", "virtserialport,chardev=qga0,name=org.qemu.guest_agent.0",
        ])
        ok = False
        try:
            deadline = time.time() + 600
            while not os.path.exists(qga):
                time.sleep(1)
            agent = Agent(qga)
            n = 0
            while True:
                if vm.poll() is not None or time.time() > deadline:
                    raise RuntimeError("the guest agent never answered")
                n += 1
                try:
                    agent.sync(n)
                    break
                except (socket.timeout, TimeoutError):
                    continue
            print(f"guest agent up after {600 - int(deadline - time.time())} s")
            pid = agent.call("guest-exec", path="/bin/sh", arg=["-c", CHECK], **{"capture-output": True})["pid"]
            while True:
                st = agent.call("guest-exec-status", pid=pid)
                if st.get("exited"):
                    break
                if time.time() > deadline:
                    raise RuntimeError("the check didn't finish")
                time.sleep(2)
            for k in ("out-data", "err-data"):
                if st.get(k):
                    print(base64.b64decode(st[k]).decode(errors="replace"), end="")
            ok = st.get("exitcode") == 0
            try:
                agent.call("guest-shutdown", timeout=5)
            except Exception:
                pass
            try:
                vm.wait(60)
            except subprocess.TimeoutExpired:
                pass
        finally:
            if vm.poll() is None:
                vm.kill()
            if not ok:
                with open(console, errors="replace") as f:
                    print("--- console (tail) ---\n" + "".join(f.readlines()[-60:]))
    print("boot test:", "ok" if ok else "FAILED")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
