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
`tofu/main.tf`, read from the registry by `scripts/bootc-stable-version.py` on each plan; the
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

## Retiring data

Deliberate, never a side effect: lift protection in Proxmox **first**, then remove the disk (or the
whole VM) from the config and apply. With protection still on, the apply fails: for a removed disk
Tofu then forgets it while it stays attached; for a removed VM bpg has already shut it down when the
delete is refused (an outage, no data loss). A disk removed from the config becomes `unusedN` on the
VM, not deleted: deleting it for good is a separate step in Proxmox, after a final backup.

Rollback for anything above: restore the VM's vzdump (OS disk and data disks as they were).
