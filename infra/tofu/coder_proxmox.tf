# Proxmox access for Coder (dev.<domain>) to create workspace VMs.
#
# Fence: coder@pve has VM rights only inside the "coder" pool, so it can never
# touch a lab VM. Workspace VMIDs are kept in 1000–1999 by the Coder template
# (files/coder/proxmox-vm), not by Proxmox — PVE ACLs cannot express a VMID range.
#
# The password is Bitwarden pets/coder_proxmox_password; the coder VM reads the same value
# (coder/coder_proxmox_password, coder.tf).

# The `coder` SDN zone and its VNets (agents, agentsvc) are in sdn.tf.

# ── Workspace clone source ─────────────────────────────────────────────────────
# Coder clones every workspace from template VM 903. Its disk is the CI-built
# workspace base (images/workspace-base, .forgejo/workflows/workspace-base.yml):
# the pinned Debian cloud image plus the guest agent and the tools the Coder
# template relies on, boot-tested before it's published. No vendor snippet, no
# hand-made template behind it. Its NIC is on the agents VNet because cloning
# checks SDN.Use on the source's bridge, and coder@pve must not be able to use
# vmbr0. A new version replaces VM 903; existing workspaces keep their disks
# (the Coder template ignores `clone` after creation), new ones get the new base.

locals {
  coder_template_vmid = 903
  coder_template_node = var.coder_workspace_nodes.template_node # also the Coder template's clone source (coder.tf)
  # The newest release version the workflow published (it boot-tested it first), read on each
  # plan, so a new image needs no code change: the next apply replaces VM 903.
  workspace_disk_version = coalesce(var.workspace_disk_version, one(data.external.workspace_disk[*].result.version))
}

# scripts/disk-version.py; skipped when the tfvar workspace_disk_version is set (a rebuild
# from scratch, before Forgejo has the package).
data "external" "workspace_disk" {
  count   = var.workspace_disk_version == null ? 1 : 0
  program = ["python3", "${path.module}/../scripts/disk-version.py"]
  query = {
    registry = "code.${var.domain}"
    owner    = "minifig"
    package  = "workspace-base-disk"
  }
}

# One copy on shared cephfs; content type "import" so a VM disk can be made from it.
resource "proxmox_download_file" "workspace_base" {
  content_type = "import"
  datastore_id = "cephfs"
  node_name    = local.coder_template_node
  url          = coalesce(var.workspace_disk_url, "https://code.${var.domain}/api/packages/minifig/generic/workspace-base-disk/${local.workspace_disk_version}/workspace-base.qcow2")
  file_name    = "workspace-base-${local.workspace_disk_version}.qcow2"
  # A version's disk never changes, so its name is enough (and Forgejo sends no
  # Content-Length on HEAD for the provider's size check).
  overwrite = false

  lifecycle {
    # Where the file came from doesn't matter once it's on cephfs; switching to the DR
    # URL (or back) mustn't re-download it.
    ignore_changes = [url]
  }
}

resource "proxmox_virtual_environment_vm" "coder_template" {
  name        = "coder-template"
  description = "Clone source for Coder workspaces (NIC on the agents VNet). Disk: workspace-base-disk ${local.workspace_disk_version}. Managed by Tofu (coder_proxmox.tf)."
  node_name   = local.coder_template_node
  vm_id       = local.coder_template_vmid
  template    = true
  started     = false
  on_boot     = false

  scsi_hardware = "virtio-scsi-single"

  cpu {
    cores = 2
    type  = "x86-64-v2-AES"
  }

  memory {
    dedicated = 2048
  }

  # scsi1, like the bootc VMs: the Coder template resizes scsi1 on each clone.
  disk {
    datastore_id = var.datastore
    interface    = "scsi1"
    import_from  = proxmox_download_file.workspace_base.id
    size         = 3
    file_format  = "raw"
    iothread     = true
    discard      = "on"
  }

  boot_order = ["scsi1"]

  network_device {
    bridge   = proxmox_sdn_vnet.agents.id # sdn.tf
    model    = "virtio"
    firewall = true
  }

  # Debian's cloud kernel logs to ttyS0 too; the console is there when a clone won't boot.
  serial_device {}

  agent {
    enabled = true
    trim    = true
  }

  operating_system {
    type = "l26"
  }

  # The VNet's bridge exists on the nodes only once the SDN config is applied.
  depends_on = [proxmox_sdn_applier.coder]

  lifecycle {
    # A new disk version makes a new template. The provider plans an import_from change as an
    # in-place update, and what it does then to an existing template's disk isn't documented.
    replace_triggered_by = [proxmox_download_file.workspace_base]
  }
}

resource "proxmox_virtual_environment_pool" "coder" {
  pool_id = "coder"
  comment = "Coder workspace VMs (VMID 1000-1999). Managed by Coder, not tofu."
}

# Everything a workspace VM's lifecycle needs, applied only on /pool/coder.
# Pool.Allocate: the provider sets pool membership through the pool-edit API.
# Safe to grant here — adding a VM to a pool also needs VM.Allocate on that VM,
# which coder@pve only has for VMs already in this pool.
# Pool.Audit: the provider reads a VM's pool back by listing pools; without it
# the VM looks pool-less and every update re-adds it ("already a pool member").
resource "proxmox_virtual_environment_role" "coder_workspaces" {
  role_id = "CoderWorkspaces"
  privileges = [
    "Pool.Allocate",
    "Pool.Audit",
    "VM.Allocate",
    "VM.Audit",
    "VM.Clone",
    "VM.Config.CDROM",
    "VM.Config.CPU",
    "VM.Config.Cloudinit",
    "VM.Config.Disk",
    "VM.Config.HWType",
    "VM.Config.Memory",
    "VM.Config.Network",
    "VM.Config.Options",
    "VM.Console",
    "VM.GuestAgent.Audit",
    "VM.Migrate",
    "VM.PowerMgmt",
  ]
}

# Read + clone the cloud-init template; nothing else on it.
resource "proxmox_virtual_environment_role" "coder_template" {
  role_id    = "CoderTemplate"
  privileges = ["VM.Audit", "VM.Clone"]
}

# Shared resources a new VM consumes: disk space, the bridge, node listing.
resource "proxmox_virtual_environment_role" "coder_resources" {
  role_id    = "CoderResources"
  privileges = ["Datastore.AllocateSpace", "Datastore.Audit", "SDN.Use", "Sys.Audit"]
}

resource "proxmox_virtual_environment_user" "coder" {
  user_id  = "coder@pve"
  comment  = "Coder workspace provisioner (pool-fenced to /pool/coder)"
  password = var.coder_proxmox_password
}

locals {
  coder_acls = {
    pool     = { path = "/pool/${proxmox_virtual_environment_pool.coder.pool_id}", role = proxmox_virtual_environment_role.coder_workspaces.role_id }
    template = { path = "/vms/${proxmox_virtual_environment_vm.coder_template.vm_id}", role = proxmox_virtual_environment_role.coder_template.role_id }
    storage  = { path = "/storage/${var.datastore}", role = proxmox_virtual_environment_role.coder_resources.role_id }
    # The only network coder@pve may attach a NIC to (no vmbr0, no other VLAN,
    # and in particular not agentsvc). Never grant on /sdn/zones/coder itself:
    # with propagate it would cover agentsvc too.
    agents_vnet = { path = "/sdn/zones/${proxmox_sdn_zone_vlan.coder.id}/${proxmox_sdn_vnet.agents.id}", role = proxmox_virtual_environment_role.coder_resources.role_id }
  }
}

resource "proxmox_acl" "coder" {
  for_each  = local.coder_acls
  user_id   = proxmox_virtual_environment_user.coder.user_id
  path      = each.value.path
  role_id   = each.value.role
  propagate = true

  lifecycle {
    # Proxmox drops the ACLs on /vms/903 when the VM is deleted, so replacing the
    # template (a new workspace-base version) must recreate the grant in the same apply.
    replace_triggered_by = [proxmox_virtual_environment_vm.coder_template]
  }
}
