#!/bin/bash
# Build the Coder workspace base disk: the pinned Debian cloud image (source.conf) plus what
# every workspace needs before Coder's first SSH (tofu/lab/files/coder/proxmox-vm): the QEMU
# guest agent (the Proxmox provider waits for it), curl and sudo (the agent install),
# systemd-timesyncd (the template points it at egress01) and git. Then boot-test.py boots
# the result under cloud-init, as a clone would, and checks it through the guest agent.
#
# Runs as root inside the pinned Debian container with /dev/kvm (CI:
# .forgejo/workflows/workspace-base.yml, BUILDER). Output: OUT/workspace-base.qcow2. Locally:
#   podman run --rm --device /dev/kvm --security-opt label=disable \
#     -v "$PWD/images/workspace-base:/src:ro" -v "$PWD/out:/out" <BUILDER> bash /src/build.sh /out
# The image's packages are whatever Debian ships on the day of the
# build (--update): the base image is pinned, the security updates aren't.
set -euo pipefail
src=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: build.sh OUTDIR}
# shellcheck source=source.conf
. "$src/source.conf"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  libguestfs-tools linux-image-amd64 qemu-system-x86 qemu-utils genisoimage python3 curl ca-certificates >/dev/null

mkdir -p "$out"
cd "$out"
rm -f base.qcow2 workspace-base.qcow2
curl -fsSL --retry 3 -o base.qcow2 "$DEBIAN_URL"
echo "$DEBIAN_SHA512  base.qcow2" | sha512sum -c --quiet -

# No snippet, no first-boot installs: a workspace has no internet (only egress01's proxy,
# which apt isn't configured for until Coder's first SSH).
export LIBGUESTFS_BACKEND=direct
virt-customize -a base.qcow2 --network \
  --update \
  --install qemu-guest-agent,curl,sudo,systemd-timesyncd,git,ca-certificates \
  --run-command 'apt-get clean && rm -rf /var/lib/apt/lists/*' \
  --truncate /etc/machine-id

# Every clone must get its own machine-id (systemd makes one at first boot when it's empty).
if [ -n "$(virt-cat -a base.qcow2 /etc/machine-id)" ]; then echo "machine-id baked into the image" >&2; exit 1; fi

qemu-img convert -c -O qcow2 base.qcow2 workspace-base.qcow2
rm -f base.qcow2
python3 "$src/boot-test.py" workspace-base.qcow2
ls -l workspace-base.qcow2
