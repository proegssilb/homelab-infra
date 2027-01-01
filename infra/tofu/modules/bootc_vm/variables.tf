variable "name" {
  description = "VM name; also its hostname (Proxmox cloud-init)."
  type        = string
}

variable "vmid" {
  description = "Proxmox VM ID. Drives the MAC and the static address (last octet), so it must stay outside the subnet's DHCP pool."
  type        = number
}

variable "node_name" {
  description = "Proxmox node for initial placement (HA and migrations may move it later)."
  type        = string
}

variable "cores" {
  type    = number
  default = 2
}

variable "memory" {
  description = "RAM in MiB."
  type        = number
  default     = 2048
}

variable "disk_size" {
  description = "OS disk size in GiB (the install image is grown to this; bootc-generic-growpart expands the filesystem)."
  type        = number
  default     = 20
}

variable "datastore" {
  description = "Storage for the OS disk and the cloud-init drive."
  type        = string
}

variable "data_disks" {
  description = <<-EOT
    Data disks after the OS disk (scsi2, scsi3, ...): the VM's own disks. The VM is never replaced
    (prevent_destroy) and is protected in Proxmox when it has any, so they survive OS rebuilds
    (scripts/reinstall-os.py swaps only the OS disk) and go into the VM's vzdump. Each:
      size, datastore  as for any Proxmox disk;
      mount            optional mount point (letters, digits, _ and /; no dashes, so the systemd
                       unit name is just the path with / -> -). Mounted with the container SELinux
                       context, so Quadlets bind-mount it without :Z relabelling;
      owner            optional "uid:gid" for the mount point itself (not recursive);
      chown            optional "uid:gid" to hand the whole filesystem to, once (an adopted disk
                       whose files belong to an old VM's service user). Done on the next push,
                       then recorded in <mount>/.homelab-owner, so later pushes don't walk a big
                       disk again; changing the value runs it again. Skips lost+found and other
                       filesystems mounted below it. Needs mount;
      backup           optional, default true. false: left out of vzdump, for data that may be
                       lost, e.g. logs.
    A blank disk gets ext4 on first mount (homelab-prepare-disk refuses anything not blank).
    Removing or shrinking a disk is refused (protection; Proxmox never shrinks): retiring data is
    deliberate (docs/bootc-vm-operations.md).
  EOT
  type = list(object({
    size      = number
    datastore = string
    mount     = optional(string)
    owner     = optional(string)
    chown     = optional(string)
    backup    = optional(bool, true)
  }))
  default = []

  validation {
    condition     = alltrue([for d in var.data_disks : d.mount == null || can(regex("^/var/[a-z0-9_]+(/[a-z0-9_]+)*$", d.mount))])
    error_message = "data_disks[*].mount must be under /var and use only [a-z0-9_] path components (no dashes)."
  }
  validation {
    condition     = alltrue([for d in var.data_disks : d.owner == null || can(regex("^[0-9]+:[0-9]+$", d.owner))])
    error_message = "data_disks[*].owner must be numeric uid:gid."
  }
  validation {
    condition     = alltrue([for d in var.data_disks : d.chown == null || (d.mount != null && can(regex("^[0-9]+:[0-9]+$", d.chown)))])
    error_message = "data_disks[*].chown must be numeric uid:gid, on a disk with a mount."
  }
}

variable "registry_mirror" {
  description = <<-EOT
    host:port of the lab's pull-through registry cache (Zot on aptcache01), or null. Podman then
    pulls each upstream in registry_mirror_upstreams through <mirror>/<upstream> first and falls
    back to the upstream itself when the cache doesn't answer, so nothing depends on it being up.
  EOT
  type        = string
  default     = null
}

variable "registry_mirror_upstreams" {
  description = "Upstream registries pulled through registry_mirror (each must be a sync source in Zot's config)."
  type        = list(string)
  default     = ["docker.io", "ghcr.io", "quay.io"]
}

variable "pci_mappings" {
  description = <<-EOT
    Proxmox cluster PCI resource mappings to pass through (hostpci0, hostpci1, ...), e.g. GPUs:
    {mapping, pcie (needs machine q35), rombar}. The VM then can't migrate: pin it, no HA.
  EOT
  type = list(object({
    mapping = string
    pcie    = optional(bool, true)
    rombar  = optional(bool, true)
  }))
  default = []
}

variable "machine" {
  description = "Proxmox machine type (q35 for PCIe passthrough), or null for Proxmox's default (i440fx)."
  type        = string
  default     = null
}

variable "bios" {
  description = <<-EOT
    seabios (Proxmox's default) or ovmf (UEFI; large-BAR passthrough devices want it). ovmf adds an
    EFI vars disk on `datastore` without pre-enrolled keys, so Secure Boot is off (an out-of-tree
    kernel module such as NVIDIA's isn't signed). The bootc disk boots either way.
  EOT
  type        = string
  default     = "seabios"
  validation {
    condition     = contains(["seabios", "ovmf"], var.bios)
    error_message = "bios must be seabios or ovmf."
  }
}

variable "usb_mappings" {
  description = "Proxmox cluster USB mapping names to pass through (the VM then can't migrate: pin it, no HA)."
  type        = list(string)
  default     = []
}

variable "firewall" {
  description = "Turn on the Proxmox firewall on the VM's NIC. The rules and options are the caller's (proxmox_virtual_environment_firewall_*), e.g. tofu/coder.tf."
  type        = bool
  default     = false
}

variable "install_disk_id" {
  description = "Proxmox file ID of the bootc-base install disk (an `import` file, e.g. from proxmox_download_file)."
  type        = string
}

variable "image" {
  description = "Image repository the VM tracks, without tag (e.g. <registry>/<owner>/bootc-base)."
  type        = string
}

variable "channel" {
  description = <<-EOT
    Image tag the VM tracks and updates from: canary or stable (bootc-base's promotion), or
    pinned: a tag that only moves by a deliberate step, for an image outside the canary/stable
    flow (none now).
  EOT
  type        = string
  default     = "stable"
  validation {
    condition     = contains(["canary", "stable", "pinned"], var.channel)
    error_message = "channel must be canary, stable or pinned."
  }
}

variable "update_reboot" {
  description = <<-EOT
    true: the nightly update reboots into what it fetched (bootc upgrade --apply in the window).
    false: it only stages the update (bootc upgrade, no --apply); the VM runs on until someone
    reboots it, for an uptime-sensitive VM whose reboots are planned (docs/bootc-vm-operations.md).
    greenboot still rolls a failed update back on that reboot.
  EOT
  type        = bool
  default     = true
}

variable "update_window" {
  description = "systemd OnCalendar for the update reboot. Null = channel default (canary 07:00, stable 08:00 from the image)."
  type        = string
  default     = null
}

variable "network" {
  description = "Static addressing: subnet CIDR (the VMID is the host part), gateway, DNS servers and search domain, the DHCP pool's first/last host numbers (the VM's address must be outside), and the Proxmox bridge."
  type = object({
    subnet      = string
    gateway     = string
    dns_servers = list(string)
    domain      = string
    dhcp_first  = number
    dhcp_last   = number
    bridge      = optional(string, "vmbr0")
  })
}

variable "admin_ssh_key" {
  description = "SSH public key for the `admin` user (also how the push reaches the VM)."
  type        = string
}

variable "user_keys" {
  description = <<-EOT
    Per-person SSH accounts: username -> public key, created on every push by files/homelab-users.sh
    (no sudo). Public keys are not secrets, like admin_ssh_key; who may reach the VM at all is gated
    by the tailnet ACLs, not here (docs/tailscale-ssh.md). Removing an entry revokes that person's
    logins on the next push (removing the account itself is manual day-2). Empty: nothing pushed, so
    the VM's push spec stays as if this variable didn't exist.
  EOT
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for u in keys(var.user_keys) : can(regex("^[a-z_][a-z0-9_-]{0,31}$", u)) && !contains(["admin", "root"], u)])
    error_message = "user_keys usernames must be plain ([a-z_][a-z0-9_-]*, at most 32 chars) and never admin or root."
  }

  validation {
    condition     = alltrue([for k in values(var.user_keys) : can(regex("^(ssh-|ecdsa-|sk-)[A-Za-z0-9+/=]+", k))])
    error_message = "user_keys values must be SSH public keys (ssh-*, ecdsa-* or sk-* prefix)."
  }
}

variable "loki_url" {
  description = "Loki base URL for Alloy (written to /etc/alloy/endpoints.env)."
  type        = string
}

variable "tags" {
  description = "Extra Proxmox tags. `bootc` is always added (the Ansible inventory skips it); `observe` is added for Prometheus discovery."
  type        = list(string)
  default     = []
}

variable "files" {
  description = <<-EOT
    Extra files pushed to the VM after first boot: {path, mode, and either content or source}.
    source = a local file read by the push at apply time (big static files such as dashboards and
    rule files; only its hash goes into the push spec). Non-secret only.
  EOT
  type = list(object({
    path    = string
    content = optional(string)
    source  = optional(string)
    mode    = optional(string, "0644")
  }))
  default = []

  validation {
    condition     = alltrue([for f in var.files : (f.content == null) != (f.source == null)])
    error_message = "Each file needs exactly one of content or source."
  }
}

variable "pg_dumps" {
  description = <<-EOT
    Postgres containers to dump nightly (files/pg-dump: pg_dump -Fc per database plus the roles,
    into dest; metric pg_backup_last_success_timestamp_seconds for PostgresBackupStale). Each:
    container = the Quadlet's container name (podman exec target; its unit is <container>.service),
    dest = a directory on a data disk or the NFS backup share, keep_days, user = the superuser
    the container trusts on its local socket.
  EOT
  type = list(object({
    container = string
    dest      = string
    keep_days = optional(number, 14)
    user      = optional(string, "postgres")
  }))
  default = []

  validation {
    condition     = alltrue([for d in var.pg_dumps : can(regex("^[a-z0-9][a-z0-9_-]*$", d.container))])
    error_message = "pg_dumps[*].container must be a plain container name ([a-z0-9_-])."
  }
  validation {
    condition     = alltrue([for d in var.pg_dumps : can(regex("^/var/[a-z0-9_]+(/[a-z0-9_-]+)*$", d.dest))])
    error_message = "pg_dumps[*].dest must be a path under /var ([a-z0-9_-] components)."
  }
  validation {
    condition     = alltrue([for d in var.pg_dumps : d.keep_days >= 1 && can(regex("^[a-z_][a-z0-9_]*$", d.user))])
    error_message = "pg_dumps[*].keep_days must be >= 1 and user a plain role name."
  }
}

variable "pool_id" {
  description = "Proxmox pool for backups (ha-prod / la-prod, tofu/main.tf), or null. VMs with data disks need one: vzdump jobs target pools."
  type        = string
  default     = null
}

variable "run" {
  description = "Commands run as root after the files are pushed (e.g. daemon-reload, start a Quadlet)."
  type        = list(string)
  default     = []
}

variable "secrets" {
  description = "Bitwarden items pushed after `run`: {item, command}; the value goes to the command's stdin and never into Tofu state."
  type = list(object({
    item    = string
    command = string
  }))
  default = []
}

variable "run_after_secrets" {
  description = "Commands run as root after the secrets."
  type        = list(string)
  default     = []
}
