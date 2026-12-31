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
- `scripts/reinstall-os.py` is for bootc VMs: its default install disk is the wrong one here.

### GPU VM cutover (one-time; delete this section once the ollama VM is gone)

Only one VM can hold the cards. Everything slow (packages, compile, 37 GB of models) happens before
they move, so the models are away from step 3 to step 5: minutes.

1. **Before**: the cards' IDs, on grunt: `lspci -nnD | grep -i nvidia` (path, vendor:device) and
   `pvesh get /nodes/grunt/hardware/pci --pci-class-blacklist ""` (iommugroup, subsystem
   vendor/device). And room for a second VM: the old one leaves grunt about 4 GiB of RAM, too little to
   start infer01 next to it without risking the OOM killer. It uses a fraction of its own, so shrink it:
   `qm set 100 --memory 40960`, then `qm shutdown 100 && qm start 100` (its models are away meanwhile).
2. **The VM without its cards**, next to the running old VM. tfvars:
   `infer01 = { enabled = true, memory = 12288 }` (no `gpus`). `just plan` (only infer01, its DNS record
   and its firewall should be new), then `just cluster-up`. Wait for the setup log to end in
   "done; no cards attached".
3. **Hand the cards over.** `qm set 100 --onboot 0`, `qm shutdown 100` (on grunt). tfvars: add `gpus`
   from step 1, drop `memory` (back to 53248). `just plan` (the PCI mappings, infer01's hostpci and
   memory, its push), `just cluster-up`.
4. **Check** on infer01: `nvidia-smi` shows both cards, `curl -s localhost:8090/v1/models` lists qwen4 and
   qwen3-embedding as loaded, and a chat request answers.
5. **Point the clients at it**: apply the commit after infer01's ("point everything on the ollama VM at
   infer01"): the gateway's local models, Coder Agents, the workspace template and `ai.<zone>`. In
   Coder's UI, delete the old "Lab Ollama" provider (the push only adds). Then the Bitwarden item
   `ai_engine/api_key` has no user left.
6. **Retire the old VM**: copy off what's worth keeping from `/srv/ollama`, or mark its last
   vzdump protected (la-prod's nightly job keeps two), then
   remove `ollama_firewall.tf`, make `infer01.enabled` default to true in `variables.tf` (so
   `just bootstrap` builds it), delete VM 100 in Proxmox and its UniFi DHCP name, delete this section.

Rollback before step 6: `qm shutdown 121`, `qm set 100 --onboot 1`, start VM 100, revert step 5's commit
and apply.

## Retiring data

Deliberate, never a side effect: lift protection in Proxmox **first**, then remove the disk (or the
whole VM) from the config and apply. With protection still on, the apply fails: for a removed disk
Tofu then forgets it while it stays attached; for a removed VM bpg has already shut it down when the
delete is refused (an outage, no data loss). A disk removed from the config becomes `unusedN` on the
VM, not deleted: deleting it for good is a separate step in Proxmox, after a final backup.

Rollback for anything above: restore the VM's vzdump (OS disk and data disks as they were).
