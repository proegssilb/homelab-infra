# The lab's one Tofu state: every VM (a bootc VM, docs/bootc-lab-design.md), the cluster
# settings (proxmox_firewall.tf, proxmox_metrics.tf), Coder's Proxmox objects
# (coder_proxmox.tf), the hand-made ollama VM's firewall and the Authentik apps
# (authentik_apps.tf). `just bootstrap` = Garage on blade02, then one apply of this.

locals {
  # The disk new VMs are installed from: the one :stable points at, read from the registry on
  # every plan, so a promotion needs no code change (the next apply downloads the new disk;
  # existing VMs ignore it). Never newer than :stable: a VM switches to its channel on first
  # push, so a newer disk gets "updated" backwards in the VM's first window, and can fail its
  # health checks on the older image (obs02, 2026-11-30); an older disk costs one update.
  install_disk_version = coalesce(var.install_disk_version, one(data.external.stable_disk[*].result.version))

  registry = "code.${var.domain}"
  image    = "${local.registry}/minifig/bootc-base"
  zone     = var.zone

  network  = merge(var.network, { domain = var.domain })
  dns01_ip = cidrhost(var.network.subnet, 240)

  common = {
    node_name       = var.proxmox_node
    datastore       = var.datastore
    install_disk_id = proxmox_download_file.bootc_base.id
    image           = local.image
    network         = local.network
    admin_ssh_key   = var.admin_ssh_key
    # obs02 (tofu/obs02.tf), named in the lab zone like every bootc VM.
    loki_url = "http://obs02.${var.zone}:3100"
    # Pull-through registry cache (Zot on aptcache01). VMs fall back to the upstream
    # registries when it doesn't answer, so bootstrap order doesn't matter.
    registry_mirror = "aptcache01.${var.zone}:5000"
    user_keys       = var.user_keys
  }

  # The subnet routers' lab addresses (tsrouters.tf). Tailnet SSH arrives source-NATed to one of
  # them, so the firewalled VMs allow tcp/22 from these only; the tailnet ACLs decide who actually
  # gets through (docs/tailscale-ssh.md).
  tailnet_ssh_from = [module.tsrouter["tsrouter01"].ip, module.tsrouter["tsrouter02"].ip]
}

# The disk version :stable points at (scripts/disk-version.py: the image's version label).
# Skipped when the tfvar install_disk_version is set (a rebuild from scratch, before Forgejo
# has the image).
data "external" "stable_disk" {
  count   = var.install_disk_version == null ? 1 : 0
  program = ["python3", "${path.module}/../scripts/disk-version.py"]
  query = {
    registry   = local.registry
    repository = "minifig/bootc-base"
    tag        = "stable"
  }
}

# One copy on shared cephfs serves every node.
resource "proxmox_download_file" "bootc_base" {
  content_type = "import"
  datastore_id = "cephfs"
  node_name    = var.proxmox_node
  # Forgejo normally; in a rebuild from scratch (Forgejo not up yet) blade02's DR copy
  # (roles/bootc_disk_mirror): install_disk_version = "<version>" and
  # install_disk_url = "http://<blade02>:3902/bootc-base-<version>.qcow2".
  url       = coalesce(var.install_disk_url, "https://${local.registry}/api/packages/minifig/generic/bootc-base-disk/${local.install_disk_version}/bootc-base.qcow2")
  file_name = "bootc-base-${local.install_disk_version}.qcow2"
  # A version's disk never changes, so its name is enough. Comparing the upstream size needs
  # a Content-Length that Forgejo doesn't send on HEAD ("Could not read the file metadata").
  overwrite = false

  lifecycle {
    # Where the file came from doesn't matter once it's on cephfs; switching to the
    # DR URL (or back) mustn't re-download it.
    ignore_changes = [url]
  }
}

# What scripts/reinstall-os.py imports as a VM's fresh OS disk.
output "install_disk_id" {
  value = proxmox_download_file.bootc_base.id
}

# Backup pools: the Proxmox vzdump jobs target these, so a VM holding data joins one
# ("ha-prod" with an HA rule, "la-prod" without).
resource "proxmox_virtual_environment_pool" "ha_prod" {
  pool_id = "ha-prod"
  comment = "VMs/LXCs with HA rules that need backups"
}

resource "proxmox_virtual_environment_pool" "la_prod" {
  pool_id = "la-prod"
  comment = "VMs/LXCs without HA rules that still need backups"
}

# Proxmox HA for the lab VMs that need it. resource_id comes from the module output
# plus depends_on, never a literal VMID (CLAUDE.md: proxmox_haresource dependency trap).
# canary01 isn't here: it's the VM the rollback test breaks.
locals {
  ha_vms = {
    dns01         = module.dns01.vmid
    ittools       = module.ittools.vmid
    aptcache01    = module.aptcache01.vmid
    authentik     = module.authentik.vmid
    garage-apps   = module.garage_apps.vmid
    obs01         = module.obs01.vmid
    obs02         = module.obs02.vmid
    obs03         = module.obs03.vmid
    tsrouter01    = module.tsrouter["tsrouter01"].vmid
    tsrouter02    = module.tsrouter["tsrouter02"].vmid
    proxy01       = module.proxy["proxy01"].vmid
    searxng       = module.searxng.vmid
    homepage      = module.homepage.vmid
    actual        = module.actual.vmid
    freshrss      = module.freshrss.vmid
    mealie        = module.mealie.vmid
    anamnesis     = module.anamnesis.vmid
    homeassistant = module.homeassistant.vmid
    immich        = module.immich.vmid
    nextcloud     = module.nextcloud.vmid
    pg01          = module.pg01.vmid
    coderdb       = module.coderdb.vmid
    coder         = module.coder.vmid
    mcpgw         = module.mcpgw.vmid
    egress01      = module.egress01.vmid
    forgejo       = module.forgejo.vmid
  }
}

resource "proxmox_haresource" "vm" {
  for_each    = local.ha_vms
  resource_id = "vm:${each.value}"
  state       = "started"

  depends_on = [module.dns01, module.ittools, module.aptcache01, module.authentik, module.garage_apps, module.obs01, module.obs02, module.obs03, module.tsrouter, module.proxy, module.searxng, module.homepage, module.actual, module.freshrss, module.mealie, module.anamnesis, module.homeassistant, module.immich, module.nextcloud, module.pg01, module.coderdb, module.coder, module.mcpgw, module.egress01, module.forgejo]
}
