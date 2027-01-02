#!/bin/bash
# Make a plain Debian 13 VM the lab's inference VM (tofu/infer01.tf): NVIDIA's driver, CUDA from
# Debian, llama.cpp at a pinned commit, the models. Run by infer01-setup.service at boot and after
# every push; each step does nothing when it's already done. The first run compiles llama.cpp and
# downloads the models: follow it with `journalctl -fu infer01-setup`.
set -euo pipefail
conf=/etc/infer01
# shellcheck source=/dev/null
. "$conf/setup.env" # LLAMA_COMMIT, GPU_COUNT
export DEBIAN_FRONTEND=noninteractive
log() { echo "setup: $*"; }

# ── packages ─────────────────────────────────────────────────────────────────────────────────
# The driver is NVIDIA's own packages, from the list driver.tsv (SHA-256, file name): Debian 13 has
# no 580, the last branch for these cards. They're NVIDIA's builds for Debian 12, whose repository
# apt on Debian 13 refuses (SHA-1 in its key), hence files checked by hash. In one transaction with
# CUDA, which would otherwise pull in Debian's older driver libraries.
packages=(
  linux-image-cloud-amd64 linux-headers-cloud-amd64
  nvidia-cuda-toolkit nvidia-cuda-dev
  build-essential g++-13 cmake git libssl-dev
  curl ca-certificates prometheus-node-exporter rsyslog unattended-upgrades
)
driver=$(sed -n 's/.*nvidia-kernel-dkms_\(.*\)-1_amd64.deb$/\1/p' "$conf/driver.tsv")
installed=$(dpkg-query -W -f='${db:Status-Status}\n' "${packages[@]}" 2>/dev/null | grep -cx installed || true)
if [ "$installed" -ne "${#packages[@]}" ] || ! cmp -s "$conf/driver.tsv" /var/lib/infer01-driver.tsv; then
  log "installing packages and driver $driver"
  debs=/var/cache/infer01-driver
  rm -rf "$debs" && install -d "$debs"
  while IFS=$'\t' read -r sha deb; do
    curl -fsSL --retry 5 -o "$debs/$deb" "https://developer.download.nvidia.com/compute/cuda/repos/debian12/x86_64/$deb"
    echo "$sha  $debs/$deb" | sha256sum -c --quiet -
  done < "$conf/driver.tsv"
  # Only for nvidia-smi: the package itself conflicts with Debian's CUDA (over OpenCL).
  dpkg-deb --fsys-tarfile "$debs"/nvidia-driver-cuda_*.deb | tar -xO ./usr/bin/nvidia-smi > "$debs/nvidia-smi"
  install -m 0755 "$debs/nvidia-smi" /usr/local/bin/nvidia-smi
  rm "$debs"/nvidia-driver-cuda_*.deb
  apt-get -o DPkg::Lock::Timeout=900 update -q
  apt-get -o DPkg::Lock::Timeout=900 install -y -q --no-install-recommends "${packages[@]}" "$debs"/*.deb
  rm -rf "$debs"
  cp "$conf/driver.tsv" /var/lib/infer01-driver.tsv
fi

id llama >/dev/null 2>&1 || useradd --system --user-group --home-dir /srv/models/home --no-create-home \
  --shell /usr/sbin/nologin llama
install -d -m 0755 -o llama -g llama /srv/models/home /srv/models/gguf /srv/models/by-hand

# ── driver ───────────────────────────────────────────────────────────────────────────────────
# DKMS builds the module for the newest kernel. The disk image may have booted an older one, whose
# headers Debian no longer has: reboot once into the newest. Likewise when a new driver version was
# just installed over the loaded one. Never in a loop.
if [ "$GPU_COUNT" -gt 0 ]; then
  if ! modinfo nvidia >/dev/null 2>&1 || [ "$(cat /sys/module/nvidia/version 2>/dev/null || echo "$driver")" != "$driver" ]; then
    newest=$(linux-version list | linux-version sort | tail -1)
    if [ ! -e /var/lib/infer01-rebooted ] && modinfo -k "$newest" nvidia >/dev/null 2>&1; then
      log "rebooting from $(uname -r) into $newest with NVIDIA driver $driver"
      touch /var/lib/infer01-rebooted
      systemctl reboot
      exit 0
    fi
    log "driver $driver isn't usable on the running kernel $(uname -r); see: dkms status" >&2
    exit 1
  fi
  rm -f /var/lib/infer01-rebooted
  modprobe nvidia
  systemctl enable --now nvidia-persistenced
fi

# ── llama.cpp ────────────────────────────────────────────────────────────────────────────────
# One directory per build, named by the commit and the patches; `current` points at the one in use,
# so going back is setting the old commit again (docs). Compiled as the llama user, installed as
# root, so the service can't change its own program.
patches=("$conf"/patches/*.patch)
[ -e "${patches[0]}" ] || patches=()
build=${LLAMA_COMMIT:0:12}-$(cat "$conf/build-llama.sh" "${patches[@]}" | sha256sum | cut -c1-8)
if [ ! -x "/opt/llama.cpp/$build/bin/llama-server" ]; then
  log "building llama.cpp $build (tens of minutes)"
  work=/var/cache/llama-build
  rm -rf "$work" && install -d -m 0755 -o llama -g llama "$work"
  # A CUDA compile job takes up to 2 GB; the VM has few while the ollama VM still runs (cutover).
  jobs=$(($(awk '/^MemTotal/ {print $2}' /proc/meminfo) / 2000000))
  [ "$jobs" -le "$(nproc)" ] || jobs=$(nproc)
  [ "$jobs" -ge 1 ] || jobs=1
  (cd "$work" && nice runuser -u llama -- env HOME="$work" JOBS="$jobs" "$conf/build-llama.sh" "$LLAMA_COMMIT" "$work" "${patches[@]}")
  rm -rf "/opt/llama.cpp/$build.new"
  install -d "/opt/llama.cpp/$build.new/bin"
  install -m 0755 "$work"/src/build/bin/{llama-server,llama-bench,llama-cli} "/opt/llama.cpp/$build.new/bin/"
  mv -T "/opt/llama.cpp/$build.new" "/opt/llama.cpp/$build"
  rm -rf "$work"
fi
ln -sfnT "$build" /opt/llama.cpp/current

# ── models ───────────────────────────────────────────────────────────────────────────────────
# models.tsv: sha256, URL (at a fixed revision), path under /srv/models/gguf. Checked once, when
# downloaded; a file whose hash in the list changed is fetched again.
while IFS=$'\t' read -r sha url path; do
  [ -n "$sha" ] || continue
  dest=/srv/models/gguf/$path
  [ -f "$dest" ] && [ "$(cat "$dest.sha256" 2>/dev/null)" = "$sha" ] && continue
  if [ -f "$dest" ] && echo "$sha  $dest" | sha256sum -c --quiet - 2>/dev/null; then
    echo "$sha" > "$dest.sha256" # copied in by hand
    continue
  fi
  log "downloading $path"
  runuser -u llama -- mkdir -p "$(dirname "$dest")"
  runuser -u llama -- curl -fsSL --retry 10 --retry-all-errors -C - -o "$dest.$sha.part" "$url"
  if ! echo "$sha  $dest.$sha.part" | sha256sum -c --quiet -; then
    rm -f "$dest.$sha.part"
    log "$path: wrong SHA-256" >&2
    exit 1
  fi
  mv "$dest.$sha.part" "$dest"
  echo "$sha" > "$dest.sha256"
done < "$conf/models.tsv"

# ── logging and GPU metrics ───────────────────────────────────────────────────────────────
# journald to Loki: rsyslog forwards everything it sees (journald's syslog stream, the kernel log)
# to Alloy on obs02, which writes job="syslog" (files/loki/syslog.alloy) — the same action as the
# hypervisors' drop-in. obs02 has no VM firewall, so nothing inbound is opened here. llama-server's
# request logs carry URLs and slot activity at the default verbosity, not prompt bodies.
if ! cmp -s "$conf/rsyslog-forward.conf" /etc/rsyslog.d/90-forward-obs.conf; then
  install -m 0644 "$conf/rsyslog-forward.conf" /etc/rsyslog.d/90-forward-obs.conf
  if systemctl is-active -q rsyslog; then
    systemctl restart rsyslog
  fi
fi
systemctl enable --now rsyslog

# node_exporter's textfile collector, fed by gpu-metrics.timer (nvidia-smi every 30s). The ARGS
# line is what the bootc VMs get from Ansible (roles/node_exporter); Debian's default file has none.
install -d /var/lib/prometheus/node-exporter
node_default=/etc/default/prometheus-node-exporter
node_args='ARGS="--collector.processes --collector.textfile.directory=/var/lib/prometheus/node-exporter"'
if [ "$(cat "$node_default" 2>/dev/null)" != "$node_args" ]; then
  printf '%s\n' "$node_args" > "$node_default"
  systemctl restart prometheus-node-exporter
fi
# A timer without cards would only log nvidia-smi failures.
if [ "$GPU_COUNT" -gt 0 ]; then
  systemctl enable --now gpu-metrics.timer
else
  systemctl disable --now gpu-metrics.timer
fi

# ── service ──────────────────────────────────────────────────────────────────────────────────
# Without its cards (cutover) the VM only prepares: the models belong on the GPUs, not in RAM.
if [ "$GPU_COUNT" -eq 0 ]; then
  systemctl disable --now llama-server.service
  log "done; no cards attached, so llama-server stays off"
  exit 0
fi
# A restart unloads the models for minutes: only when the build, the unit or the presets changed.
sum=$(cat /etc/systemd/system/llama-server.service "$conf/models.ini" "$conf/check-gpus" <(echo "$build") | sha256sum | cut -d' ' -f1)
systemctl enable llama-server.service
if ! systemctl is-active -q llama-server.service || [ "$(cat /var/lib/infer01-running 2>/dev/null)" != "$sum" ]; then
  log "(re)starting llama-server"
  systemctl restart --no-block llama-server.service
  echo "$sum" > /var/lib/infer01-running
fi
log "done"
