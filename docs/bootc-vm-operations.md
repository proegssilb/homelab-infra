# Operating bootc VMs

Day-2 procedures for the VMs in `tofu/` (`modules/bootc_vm`). Adding a VM: CLAUDE.md "Adding a
new VM". Why it's built this way: `docs/bootc-lab-design.md`.

## Data disks

Data disks must survive every rebuild: the apps are single-instance, so there's no second copy
while one is offline. A VM's `data_disks` are **its own disks** (`scsi2`, `scsi3`, ...), and the VM
is the long-lived object:

- Tofu never replaces or destroys a bootc VM (`prevent_destroy`): a change bpg can't make in place
  (in practice only `vm_id`) or a `-replace` fails the plan.
- Proxmox `protection` is on for every VM with data: removing the VM or any of its drives is refused,
  in the API and the UI. A volume deleted straight through the storage API is not covered.
- vzdump of the VM includes its data disks; a VM with data joins a backup pool (`pool_id`:
  `ha-prod` with HA, `la-prod` without), since the nightly jobs target pools.

Each disk can have a `mount` (and an `owner` for the mount point). The module writes a mount unit
that requires `homelab-prepare-disk@scsiN` (pushed from `modules/bootc_vm/files/`, never baked into
the image): it formats a disk only if its first and last MiB are zeros, leaves any filesystem alone,
and refuses unknown data. The whole filesystem gets the container SELinux context at mount, so
Quadlets bind-mount it **without `:Z`**.

- **Adding a disk** is one apply.
- **Handing a disk to a container's user**: `chown = "<uid>:<gid>"` on the disk. The next push
  chowns the whole disk once and records it in `<mount>/.homelab-owner`, so later pushes skip it
  (see `garage-apps.tf`).
- **tmpfiles and data paths**: a data disk mounted at a path the base image's `usr/lib/tmpfiles.d/`
  names gets that line's owner and mode back at every boot (tmpfiles runs after the mounts). Image
  lines for such paths set them only on creation (`:` prefix); a VM that needs more pushes its own
  `/etc/tmpfiles.d/` line (obs01). Check new data paths against that file. A push can't catch this:
  **test a reboot**.

## A fresh OS

`scripts/bw-run --env-map secrets.env.map -- scripts/reinstall-os.py <vmid>` (dry run; add `--yes`)
swaps only the OS disk (`scsi1`) for a new import of the install disk, in place, and leaves every
other drive alone. It refuses a VM with no data disk unless `--stateless`. Then re-push:
`tofu -chdir=tofu apply -replace=module.<vm>.terraform_data.push`.

The install disk is the `bootc-base-disk` version `:stable` points at (`install_disk_version` in
`tofu/main.tf`, read from the registry by `scripts/disk-version.py` on each plan; the
tfvar `install_disk_version` overrides it). After a promotion the next apply downloads the new
disk and removes the old one. That never rebuilds existing VMs (`ignore_changes` on
`import_from`); a VM installed from an older disk updates itself from its channel.

## Re-addressing or renaming a VM

Find every client first: `grep -rn <name>` across `tofu/` and `ansible/`, UniFi policies pinning its
address, settings made by hand in appliance UIs (UniFi's remote syslog target was one). Create the
new DNS record **before** clients switch (targeted apply of its `dns_a_record_set.bootc` entry):
a client that looks the name up first caches NXDOMAIN for the zone's negative TTL (5 min).

## Verifying a VM

On the VM (`ssh admin@<ip>`): `bootc status` tracks `bootc-base:<channel>`, greenboot `success`, the
app's units active, no failed units, `/var/log/qemu-ga/ssh-host-key.pub` matches the host key. From
outside: the name resolves through the gateway, the Prometheus target is up, the HA resource exists,
`just plan` is a no-op. After any change to mounts or data paths: reboot it and check again.

## The GPU VM (infer01)

`tofu/infer01.tf`: llama.cpp's own server on both cards. The one lab VM that is Debian 13 instead of
bootc: the driver is a DKMS package, and another llama.cpp is a compile on the VM. It is also
the one uptime-sensitive VM, so nothing disruptive happens on a timer.

- The push drops files and starts `infer01-setup.service` (`files/infer01/setup.sh`): packages, driver,
  llama.cpp, models, then `llama-server`. It also runs at every boot, and skips what's done. On a new
  VM it takes the better part of an hour, after the apply has finished:
  `ssh admin@infer01.<zone> sudo journalctl -fu infer01-setup`.
- **Models** are `local.infer01_models`: files at a fixed Hugging Face revision with their SHA-256, and
  llama-server options. Every model answers on :8090 under its name; one that isn't loaded is loaded on
  the first request, unloading idle ones if the VRAM is short. For a quick trial, put a GGUF in
  `/srv/models/by-hand/` and restart `llama-server`: it's served under its file name.
- **A new llama.cpp**: change `infer01_llama_commit`, and `ui_tag`/`ui_sha256` in
  `files/infer01/build-llama.sh` (the web UI of the same commit), and apply. It compiles next to the old one in
  `/opt/llama.cpp/`, then restarts the server. Rollback: set the old commit back and apply (no compile
  while its directory is still there). A patch in `files/infer01/patches` that no longer applies stops
  the build, and the old server keeps running: delete the patch if the new version has the fix.
- **Kernel, driver, CUDA**: unattended-upgrades leaves them alone. Planned, at a quiet moment:
  `sudo apt update && sudo apt upgrade`, check that `dkms status` lists the new kernel, reboot. The
  driver isn't from Debian (it has no 580) but NVIDIA's packages listed in `files/infer01/driver.tsv`.
  A new one: change that list (`Packages` in NVIDIA's `cuda/repos/debian12`) and apply, which installs
  it and **reboots the VM**. Volta's last driver branch is 580 (support ends June 2028), and
  CUDA 13 doesn't support Volta.
- llama-server refuses to start unless `nvidia-smi` sees every card (llama.cpp would otherwise quietly
  run on the CPU).
- The cards are cluster PCI mappings made by hand (Datacenter > Resource Mappings), named in the tfvar
  `infer01.gpus`: Tofu's token may use mappings but not change them. After swapping a card, fix its mapping;
  the VM is pinned to the node that has them (no HA, no migration). UEFI, Secure Boot off.
- The models disk (`/srv/models`) is local to the node and out of vzdump: models download again.
- **Observability**: obs01 scrapes llama-server's `/metrics` on :8090 (job `infer01`: tokens, KV-cache,
  queue depth per model; that port is opened to obs01 only for the scrape). journald ships to Loki as
  `job="syslog"` via rsyslog → obs02:1514, the same path as the hypervisors (request logs carry URLs
  and slot activity, not prompt bodies). GPU use rides node_exporter's textfile collector, refreshed by
  `gpu-metrics.timer` from an `nvidia-smi` query.
- `scripts/reinstall-os.py` is for bootc VMs: its default install disk is the wrong one here.

### Retiring the old ollama VM (one-time; delete this section once it's gone)

infer01 took over the cards and every client on 2026-12-31. VM 100 is off, with onboot 0; the two can't
run at once (same cards).

- **Going back**: `qm shutdown 121`, `qm start 100`, revert "point everything on the ollama VM at
  infer01" and apply.
- **Retiring it**: copy off what's worth keeping from `/srv/ollama`, or mark its last vzdump protected
  (la-prod's nightly job keeps two). Then remove `ollama_firewall.tf`, make `infer01.enabled` default to
  true in `variables.tf` (so `just bootstrap` builds it), delete VM 100 in Proxmox (keep the PCI
  mappings) and its UniFi DHCP name, and the unused Bitwarden item `ai_engine/api_key`.

## Retiring data

Deliberate, never a side effect: lift protection in Proxmox **first**, then remove the disk (or the
whole VM) from the config and apply. With protection still on, the apply fails: for a removed disk
Tofu then forgets it while it stays attached; for a removed VM bpg has already shut it down when the
delete is refused (an outage, no data loss). A disk removed from the config becomes `unusedN` on the
VM, not deleted: deleting it for good is a separate step in Proxmox, after a final backup.

Rollback for anything above: restore the VM's vzdump (OS disk and data disks as they were).
