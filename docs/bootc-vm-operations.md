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

`tofu/infer01.tf`: ai-engine on both cards and Ollama on CPU, on `images/bootc-gpu` (bootc-base at a
pinned digest plus the pinned NVIDIA driver). It is the one uptime-sensitive VM, so nothing about
it moves on a timer:

- It tracks `bootc-gpu:pinned`, which only the `bootc-gpu-pin` workflow moves (Forgejo → Actions →
  bootc-gpu-pin → Run workflow, version = a release build's `<sha12>`; the workflow refuses a build
  without a published disk, i.e. one whose boot test didn't pass). bootc-base's canary/stable
  promotion never reaches it.
- Nightly runs only **stage** what `:pinned` points at (`update_reboot = false`). Applying it is a
  planned reboot: `ssh admin@infer01.<zone> sudo systemctl reboot` at a quiet moment (no agent turn
  running; the coding model takes a few minutes to load). greenboot's required check
  (`50-infer01.sh`: every card seen by `nvidia-smi`, ai-engine answering) rolls a bad update back.
  `BootcUpdateStuck` fires when a moved pin hasn't been booted for 2 days: that's the reminder.
- **A new driver or base**: bump `BASE_DIGEST` (normally to what `:stable` points at) and/or
  `NVIDIA_VERSION` + `NVIDIA_SHA256` in `images/bootc-gpu/Containerfile`, merge, wait for the
  `bootc-gpu` run (it checks the module against the image's kernel and boot-tests the disk without
  a card), then pin and reboot as above. Rollback after a bad boot that greenboot didn't catch:
  `sudo bootc rollback && sudo systemctl reboot`. Volta's last driver branch is 580.
- **A new ai-engine**: bump `AIE_COMMIT` in `images/apps/ai-engine/Containerfile` (a commit on
  ai-engine's main), merge, wait for the `ai-engine` run, set `local.infer01_images.ai_engine` to the
  `<sha12>` it pushed and apply: the push restarts ai-engine only because its unit changed
  (`restart-if-changed`); other pushes leave the loaded models alone.
- The cards are cluster PCI mappings (`infer01-gpu0`, `infer01-gpu1`) made from the tfvar `infer01.gpus`;
  the VM is pinned to the node that has them (no HA, no migration). UEFI without enrolled keys:
  Secure Boot is off, since the NVIDIA module isn't signed.
- The models disk (`/var/lib/aie`: `store/` = ai-engine's models, `home/` = its state and
  placements, `ollama/` = Ollama's models) is local to the node (fast model loads) and out of
  vzdump: models download again. It belongs to ai-engine's container user, `aie` (61435, pinned in
  both images); the container never runs as root.
- No chat UI: Open WebUI was dropped (heavier than wanted); what fills that slot is undecided.

### GPU VM cutover (one-time; delete this section once the ollama VM is gone)

The ollama VM (VM 100, hand-made) stays untouched until the last step, so rollback until then is
"start VM 100 again". Only one VM can hold the cards, so ai-engine is down from step 5 to step 7
(minutes, plus the first model load).

1. **Builds and pins.** After the merge: the `bootc-gpu` run on main published `bootc-gpu-disk/<sha12>`;
   run `bootc-gpu-pin` with it. The `ai-engine` run pushed `ai-engine:<sha12>`; set
   `local.infer01_images.ai_engine = "${local.registry}/minifig/ai-engine:<sha12>"` (commit).
   The API key: `scripts/bw-run -- scripts/bw-generate.py ai_engine/api_key` (already there if
   ai.<domain> was set up on the old VM).
2. **The cards' IDs**, on grunt: `lspci -nnD | grep -i nvidia` (path, vendor:device) and
   `pvesh get /nodes/grunt/hardware/pci --pci-class-blacklist ""` (iommugroup, subsystem
   vendor/device). Check the storage: `infer01.os_datastore` must be one grunt has (cephfs too, for
   the install disk), and `models_datastore` needs `models_size` free.
3. **The VM without its cards**, next to the running old VM. tfvars:
   `infer01 = { enabled = true, memory = 6144, os_datastore = "...", models_datastore = "..." }`
   (no `gpus`: the old VM holds them; little memory: both VMs share grunt's 64 GiB). `just plan`
   (only infer01, its disk download, DNS record and firewall should be new; no other VM changes),
   then `just cluster-up`. It runs Ollama only.
4. **Copy the models** while the old VM still serves (through the workstation: the new VM takes
   SSH only from `admin_sources`):
   `ssh ollama 'sudo tar -C /srv/ollama/ai-engine/store -cf - .' | ssh admin@infer01.<zone> 'sudo tar -C /var/lib/aie/store -xf -'`
   (~140 GB), the same for `/var/lib/ai-engine/placements` into `/var/lib/aie/home/placements`,
   then hand them to ai-engine's user (the disk's one-time `chown` ran before the copy):
   `ssh admin@infer01.<zone> sudo chown -R 61435:61435 /var/lib/aie/store /var/lib/aie/home`.
   Ollama's embedding model: `ssh admin@infer01.<zone> sudo podman exec ollama ollama pull qwen3-embedding:0.6b`,
   then recreate the CPU copy from the old VM's Modelfile
   (`ollama show --modelfile qwen3-embedding-cpu` there; `ollama create qwen3-embedding-cpu -f -` here).
5. **Hand the cards over.** Stop the old VM and keep it from starting: `qm set 100 --onboot 0`, then
   `qm shutdown 100` (on grunt). tfvars: add `gpus = [...]` from step 2, drop `memory` (back to
   53248). `just plan` (the PCI mappings, hostpci and memory on infer01, its push), `just cluster-up`:
   the VM restarts with the cards and the push starts ai-engine.
6. **Check** on infer01: `nvidia-smi` shows both cards, `curl -s localhost:11435/api/tags` lists the
   models, `sudo systemctl status greenboot-healthcheck` succeeded after the restart, and
   `curl -s localhost:11436/ui/` answers.
7. **Point the clients at it** (one commit, one apply): `aiengine` and the Ollama upstream in
   `tofu/mcpgw.tf` → `http://infer01.${var.zone}:11435/v1` / `:11434`; the `ai` vhost's upstream in
   `files/proxy/vhosts_apps.yml` → `infer01.{{ lab_dns_zone }}:11436`. Check a model call from a
   workspace and the UI at ai.<domain>.
8. **Retire the old VM** after a few days: remove `ollama_firewall.tf`, make `infer01.enabled`
   default to true in `variables.tf` (so `just bootstrap` builds it), remove the hand-made VM 100
   in Proxmox (and the UniFi DHCP name `ollama.<domain>`), delete this section.

Rollback before step 8: `qm set 100 --onboot 1`, stop infer01 (`qm shutdown 121`), start VM 100,
revert step 7's commit and apply.

## Retiring data

Deliberate, never a side effect: lift protection in Proxmox **first**, then remove the disk (or the
whole VM) from the config and apply. With protection still on, the apply fails: for a removed disk
Tofu then forgets it while it stays attached; for a removed VM bpg has already shut it down when the
delete is refused (an outage, no data loss). A disk removed from the config becomes `unusedN` on the
VM, not deleted: deleting it for good is a separate step in Proxmox, after a final backup.

Rollback for anything above: restore the VM's vzdump (OS disk and data disks as they were).
