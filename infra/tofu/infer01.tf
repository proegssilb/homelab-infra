# infer01: the lab's GPU VM, replacing the hand-made ollama VM (VM 100, ollama_firewall.tf). Off
# until its cutover (tfvar infer01, docs/bootc-vm-operations.md "GPU VM cutover").
#
#   ai-engine  (github proegssilb/ai-engine; images/apps/ai-engine) on both cards: inference on
#              :11435 for mcpgw, web UI and model management on :11436 for proxy01 (ai.<domain>)
#   Ollama     CPU only, :11434 for mcpgw: the embedding models until ai-engine serves them
#
# Uptime first. The OS is images/bootc-gpu (bootc-base plus the pinned NVIDIA driver), tracked
# at bootc-gpu:pinned, a tag only a deliberate step moves; nightly runs only stage what's new
# (update_reboot = false), and a planned reboot applies it, with greenboot's rollback behind it
# (files/infer01/50-infer01.sh: every card seen, ai-engine answering). A push restarts ai-engine
# and Ollama only when their unit or settings changed (files/infer01/restart-if-changed).
#
# Pinned to the node with the cards: PCI passthrough rules out migration, so no HA. The models
# disk is the VM's own scsi2, local to the node for fast model loads (models only:
# re-downloadable, so out of vzdump and no backup pool). No chat UI here: Open WebUI was dropped
# (too heavy); what fills the local stack's chat slot is undecided.

locals {
  infer01_enabled = var.infer01.enabled
  infer01_vmid    = 121
  infer01_data    = "/var/lib/aie"
  infer01_files   = "${path.module}/files/infer01"
  infer01_images = {
    # Built by .forgejo/workflows/ai-engine.yml from images/apps/ai-engine (pinned ai-engine
    # commit, CUDA 12.4, sm_70). Null until the first release build: set the <sha12> it pushed.
    ai_engine = null
    ollama    = "docker.io/ollama/ollama:0.40.21@sha256:8079c3b9ed3c128e1eb2f5f59157f5ad895b7050eb8a9fcd4c06f496b282c3fd"
  }
  infer01_has_gpus = length(var.infer01.gpus) > 0
  gpu_image        = "${local.registry}/minifig/bootc-gpu"
  # The coding model's window (what Ollama, then ai-engine on the old VM, served qwen4 at).
  infer01_n_ctx = 262144
}

# The disk the VM is installed from: the bootc-gpu build :pinned points at (CI publishes each
# release build's disk as bootc-gpu-disk), so the VM boots its driver from the start.
data "external" "gpu_disk" {
  count   = local.infer01_enabled && var.gpu_disk_version == null ? 1 : 0
  program = ["python3", "${path.module}/../scripts/disk-version.py"]
  query = {
    registry   = local.registry
    repository = "minifig/bootc-gpu"
    tag        = "pinned"
  }
}

resource "proxmox_download_file" "bootc_gpu" {
  count        = local.infer01_enabled ? 1 : 0
  content_type = "import"
  datastore_id = "cephfs"
  node_name    = var.proxmox_node
  url = coalesce(var.gpu_disk_url,
  "https://${local.registry}/api/packages/minifig/generic/bootc-gpu-disk/${coalesce(var.gpu_disk_version, one(data.external.gpu_disk[*].result.version))}/bootc-gpu.qcow2")
  file_name = "bootc-gpu-${coalesce(var.gpu_disk_version, one(data.external.gpu_disk[*].result.version))}.qcow2"
  overwrite = false

  lifecycle {
    ignore_changes = [url]
  }
}

# The cards, as cluster PCI resource mappings (one per card; IDs from the tfvar, read on the node).
resource "proxmox_hardware_mapping_pci" "infer01" {
  for_each = local.infer01_enabled ? { for i, g in var.infer01.gpus : "infer01-gpu${i}" => g } : {}

  name    = each.key
  comment = "infer01 (tofu/infer01.tf)"
  map = [{
    node         = var.infer01.node
    path         = each.value.path
    id           = each.value.id
    subsystem_id = each.value.subsystem_id
    iommu_group  = each.value.iommu_group
  }]
}

module "infer01" {
  source   = "./modules/bootc_vm"
  for_each = local.infer01_enabled ? { infer01 = local.infer01_vmid } : {}

  name      = each.key
  vmid      = each.value
  cores     = 8
  memory    = var.infer01.memory
  disk_size = 30
  tags      = ["gpu"]

  # bootc-gpu, at a tag only a deliberate step moves; staged updates, planned reboots.
  image         = local.gpu_image
  channel       = "pinned"
  update_reboot = false

  machine      = "q35"
  bios         = "ovmf"
  pci_mappings = [for k in sort(keys(proxmox_hardware_mapping_pci.infer01)) : { mapping = k }]
  firewall     = true

  data_disks = [
    # Models (ai-engine's store, Ollama's) and ai-engine's state; models re-download, so no vzdump.
    # Owned by ai-engine's container user (61435, pinned in both images); Ollama runs as root.
    { size = var.infer01.models_size, datastore = var.infer01.models_datastore, mount = local.infer01_data, backup = false, chown = "61435:61435" },
  ]

  node_name       = var.infer01.node
  datastore       = coalesce(var.infer01.os_datastore, var.datastore)
  install_disk_id = proxmox_download_file.bootc_gpu[0].id
  network         = local.common.network
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror

  files = concat(
    [
      { path = "/etc/ai-engine/config.toml", content = templatefile("${local.infer01_files}/config.toml.tftpl", { data_dir = local.infer01_data, n_ctx = local.infer01_n_ctx }) },
      # 0 while the cards aren't attached (cutover): the greenboot check has nothing to check.
      { path = "/etc/ai-engine/gpu-count", content = "${length(var.infer01.gpus)}\n" },
      { path = "/etc/homelab/restart-if-changed", content = file("${local.infer01_files}/restart-if-changed"), mode = "0755" },
      { path = "/etc/greenboot/check/required.d/50-infer01.sh", content = file("${local.infer01_files}/50-infer01.sh"), mode = "0755" },
      {
        path    = "/etc/containers/systemd/ollama.container"
        content = templatefile("${local.infer01_files}/ollama.container.tftpl", { image = local.infer01_images.ollama, data_dir = local.infer01_data })
      },
    ],
    # ai-engine only with the cards: without them it can't start.
    local.infer01_has_gpus ? [{
      path    = "/etc/containers/systemd/ai-engine.container"
      content = templatefile("${local.infer01_files}/ai-engine.container.tftpl", { image = coalesce(local.infer01_images.ai_engine, "unset"), data_dir = local.infer01_data })
    }] : [],
  )

  run = [
    "install -d -m 0755 -o 61435 -g 61435 ${local.infer01_data}/home ${local.infer01_data}/store ${local.infer01_data}/ollama",
    # A card set that changes (or goes away) leaves no stale ai-engine unit behind.
    local.infer01_has_gpus ? "true" : "rm -f /etc/containers/systemd/ai-engine.container",
    "systemctl daemon-reload",
  ]

  secrets = [
    # Pulls, deletes and placement changes need it (the web UI asks for it). Rotating it:
    # -replace the push, then restart ai-engine at a quiet moment (the push doesn't, see above).
    { item = "ai_engine/api_key", command = "tr -d '[:space:]' | podman secret create --replace ai-engine-api-key - >/dev/null" },
  ]

  run_after_secrets = concat(
    ["/etc/homelab/restart-if-changed ollama.service /etc/containers/systemd/ollama.container"],
    local.infer01_has_gpus ? [
      "/etc/homelab/restart-if-changed ai-engine.service /etc/containers/systemd/ai-engine.container /etc/ai-engine/config.toml",
      # A cold start loads the coding model (minutes); the API answers before that.
      "for i in $(seq 300); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:11435/api/version && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:11435/api/version",
    ] : [],
  )
}

# Fail the plan, not the push, while the ai-engine image has no pin yet.
resource "terraform_data" "infer01_check" {
  count = local.infer01_enabled ? 1 : 0
  input = local.infer01_images.ai_engine

  lifecycle {
    precondition {
      condition     = !local.infer01_has_gpus || local.infer01_images.ai_engine != null
      error_message = "infer01: set local.infer01_images.ai_engine (tofu/infer01.tf) to the ai-engine image the release build pushed before attaching the cards."
    }
  }
}

# Inbound DROP, plus the ollama VM's rules (ollama_firewall.tf) for the same services.
module "infer01_firewall" {
  source   = "./modules/vm_firewall"
  for_each = module.infer01

  node_name     = var.infer01.node
  vm_id         = each.value.vmid
  ip            = each.value.ip
  admin_sources = var.admin_sources
  scrape_source = module.obs01.ip

  rules = [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "11434,11435", source = module.mcpgw.ip, comment = "ai-engine inference and Ollama from the MCP gateway" },
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "11436", source = module.proxy["proxy01"].ip, comment = "ai-engine management and web UI from the reverse proxy (ai.<domain>)" },
  ]

  depends_on = [module.infer01]
}
