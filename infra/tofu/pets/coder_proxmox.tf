# Proxmox access for Coder (dev.<domain>) to create workspace VMs.
#
# Fence: coder@pve has VM rights only inside the "coder" pool, so it can never
# touch a lab VM. Workspace VMIDs are kept in 1000–1999 by the Coder template
# (tofu/lab/files/coder/proxmox-vm), not by Proxmox — PVE ACLs cannot express a VMID range.
#
# The password is Bitwarden pets/coder_proxmox_password; the coder VM reads the same value
# (coder/coder_proxmox_password, tofu/lab/coder.tf).

# ── SDN ────────────────────────────────────────────────────────────────────────
# The `coder` SDN zone and its VNets (agents, agentsvc) live in tofu/lab/sdn.tf since Phase 5
# (lab is applied first in `just bootstrap`, and egress01 there sits on agentsvc); this file
# names them by id.

# ── Workspace clone source ─────────────────────────────────────────────────────
# Coder clones workspaces from this, not from the lab template: cloning checks
# SDN.Use on the source's NIC bridge, and the lab template's NIC is on vmbr0,
# which coder@pve must not be able to use. This copy's NIC is already on the
# agents VNet, so cloning needs nothing beyond the VNet grant below.
# Stopped template: the Ansible inventory only lists running VMs.

locals {
  coder_template_vmid = 903
  coder_template_node = var.template_node != "" ? var.template_node : var.proxmox_node
}

resource "proxmox_virtual_environment_vm" "coder_template" {
  name        = "coder-template"
  description = "Clone source for Coder workspaces (NIC on the agents VNet). Managed by tofu/pets/coder_proxmox.tf."
  node_name   = local.coder_template_node
  vm_id       = local.coder_template_vmid
  template    = true
  started     = false
  on_boot     = false

  clone {
    vm_id        = var.template_id
    node_name    = local.coder_template_node
    full         = true
    datastore_id = var.datastore
  }

  network_device {
    bridge   = "agents" # SDN VNet (tofu/lab/sdn.tf; lab is applied first)
    model    = "virtio"
    firewall = true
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
    agents_vnet = { path = "/sdn/zones/coder/agents", role = proxmox_virtual_environment_role.coder_resources.role_id }
  }
}

resource "proxmox_acl" "coder" {
  for_each  = local.coder_acls
  user_id   = proxmox_virtual_environment_user.coder.user_id
  path      = each.value.path
  role_id   = each.value.role
  propagate = true
}
