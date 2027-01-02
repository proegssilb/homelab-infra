# infer01: the lab's inference VM, replacing the hand-made ollama VM (VM 100, ollama_firewall.tf).
# On through the tfvar infer01.enabled; day-2 in docs/bootc-vm-operations.md, "The GPU VM".
#
# Debian 13, set up like the ollama VM (Debian's CUDA, services straight on the OS, a
# models disk), but from here. Not a bootc VM: the NVIDIA driver is a DKMS package, and
# trying another llama.cpp is a commit here plus a compile on the VM, no image build.
#
#   llama-server  llama.cpp's own server on both cards, :8090, for mcpgw and Coder Agents. One
#                 port for every model in local.infer01_models; a request's `model` picks it.
#
# The push only drops files and starts infer01-setup.service (files/infer01/setup.sh): packages,
# driver, compiling llama.cpp, downloading the models, then llama-server. That takes the better part
# of an hour on a new VM, so an apply (and `just bootstrap`) doesn't wait for it:
#   ssh admin@infer01.<zone> journalctl -fu infer01-setup
#
# Uptime first: kernel, driver and CUDA updates and reboots are planned (files/infer01/
# 52-planned-updates), and llama-server restarts only when its build, unit or presets changed.
#
# Pinned to the node with the cards: PCI passthrough rules out migration, so no HA. The models disk
# is local to the node for fast loads, and out of vzdump and the backup pools: models download again.

locals {
  infer01_enabled = var.infer01.enabled
  infer01_vmid    = 121
  infer01_ip      = cidrhost(var.network.subnet, local.infer01_vmid)
  infer01_files   = "${path.module}/files/infer01"
  infer01_port    = 8090

  # llama.cpp v1.3.0, plus files/infer01/patches: the fix for slow prompt processing on Volta with
  # models like Qwen4 (ggml-org/llama.cpp#32810, not merged as of 2026-12-31). A version that has it
  # makes the patch fail to apply: delete the patch then.
  infer01_llama_commit = "f1abd29bce8675f9c57a8d970e8a520b37f87b2a"

  # The section name is what clients ask for. files: fixed revisions, the first is the one to load.
  # options: llama-server's long options, without the dashes.
  infer01_models = {
    # The lab's coding model, the same files the ollama VM serves. Two 256k slots, so qwen4-fast
    # (mcpgw.tf) doesn't wait behind an agent turn. The penalty and the thinking
    # cap keep it from going round in circles (user, 2026-12-25).
    qwen4 = {
      files = [for f in [
        { name = "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf", sha256 = "c70ce391c1a6bb464837e52c5c5648292cb48b7ab38fb01b2238ed0676b97cb8" },
        { name = "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf", sha256 = "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4" },
        ] : {
        url    = "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/d49b0dd682459a960efb39c685a03179c0d7d146/${f.name}"
        path   = "qwen4/${basename(f.name)}"
        sha256 = f.sha256
      }]
      options = {
        load-on-startup  = "true"
        ctx-size         = 2 * 262144
        parallel         = 2
        kv-unified       = "false"
        cache-type-k     = "q8_0"
        cache-type-v     = "q8_0"
        presence-penalty = "1.25"
        reasoning-budget = 8192
      }
    }
    # On the CPU, as on the ollama VM: no VRAM taken from the chat models. The same file too, so
    # existing embeddings stay comparable. An input must fit one batch, hence ubatch = context.
    qwen3-embedding = {
      files = [{
        url    = "https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf"
        path   = "qwen3-embedding/Qwen3-Embedding-0.6B-Q8_0.gguf"
        sha256 = "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439"
      }]
      options = {
        load-on-startup = "true"
        embeddings      = "true"
        pooling         = "last"
        device          = "none"
        ctx-size        = 8192
        batch-size      = 8192
        ubatch-size     = 8192
        parallel        = 1
      }
    }
  }

  infer01_push = jsonencode({
    host         = local.infer01_ip
    vmid         = local.infer01_vmid
    user         = "admin"
    wait_seconds = 900
    # Debian's guest agent isn't confined, so it reads the key where sshd keeps it.
    host_key_file = "/etc/ssh/ssh_host_ed25519_key.pub"
    files = [for f in concat(
      [
        { path = "/etc/apt/sources.list.d/debian.sources", content = file("${local.infer01_files}/debian.sources") },
        { path = "/etc/infer01/driver.tsv", content = file("${local.infer01_files}/driver.tsv") },
        { path = "/etc/apt/apt.conf.d/52-planned-updates", content = file("${local.infer01_files}/52-planned-updates") },
        # The bootc VMs' disk preparation: formats a data disk only when it's blank.
        { path = "/etc/homelab/prepare-disk", content = file("${path.module}/modules/bootc_vm/files/prepare-disk") },
        { path = "/etc/systemd/system/homelab-prepare-disk@.service", content = file("${path.module}/modules/bootc_vm/files/homelab-prepare-disk@.service") },
        { path = "/etc/systemd/system/srv-models.mount", content = file("${local.infer01_files}/srv-models.mount") },
        { path = "/etc/systemd/system/infer01-setup.service", content = file("${local.infer01_files}/infer01-setup.service") },
        { path = "/etc/systemd/system/llama-server.service", content = templatefile("${local.infer01_files}/llama-server.service.tftpl", { gpu_count = length(var.infer01.gpus), port = local.infer01_port }) },
        { path = "/etc/systemd/system/gpu-metrics.service", content = file("${local.infer01_files}/gpu-metrics.service") },
        { path = "/etc/systemd/system/gpu-metrics.timer", content = file("${local.infer01_files}/gpu-metrics.timer") },
        { path = "/etc/infer01/rsyslog-forward.conf", content = templatefile("${local.infer01_files}/rsyslog-forward.conf.tftpl", { syslog_target = "obs02.${var.zone}" }) },
        { path = "/etc/infer01/setup.env", content = "LLAMA_COMMIT=${local.infer01_llama_commit}\nGPU_COUNT=${length(var.infer01.gpus)}\n" },
        { path = "/etc/infer01/models.ini", content = templatefile("${local.infer01_files}/models.ini.tftpl", { models = local.infer01_models }) },
        { path = "/etc/infer01/models.tsv", content = join("", [for f in flatten(values(local.infer01_models)[*].files) : "${f.sha256}\t${f.url}\t${f.path}\n"]) },
        { path = "/etc/infer01/setup.sh", content = file("${local.infer01_files}/setup.sh"), mode = "0755" },
        { path = "/etc/infer01/build-llama.sh", content = file("${local.infer01_files}/build-llama.sh"), mode = "0755" },
        { path = "/etc/infer01/check-gpus", content = file("${local.infer01_files}/check-gpus"), mode = "0755" },
        { path = "/etc/infer01/gpu-metrics.sh", content = file("${local.infer01_files}/gpu-metrics.sh"), mode = "0755" },
      ],
      [for p in fileset("${local.infer01_files}/patches", "*.patch") : { path = "/etc/infer01/patches/${p}", content = file("${local.infer01_files}/patches/${p}") }],
      # The per-person accounts (user_keys): the bootc VMs' script, referenced from the module's
      # files dir (one shared script, not a copy). Only when there are keys to push.
      length(var.user_keys) == 0 ? [] : [
        { path = "/etc/homelab/users.tsv", content = join("", concat(["# Written by Tofu (tofu/infer01.tf, user_keys): username<TAB>public key.\n"], [for u, k in var.user_keys : "${u}\t${k}\n"])) },
        { path = "/etc/homelab/homelab-users.sh", content = file("${path.module}/modules/bootc_vm/files/homelab-users.sh"), mode = "0755" },
      ],
    ) : { path = f.path, mode = try(f.mode, "0644"), content_b64 = base64encode(f.content) }]
    run = concat(
      [
        # Patches removed here must go there too.
        "cd /etc/infer01/patches && for p in *.patch; do case ' ${join(" ", fileset("${local.infer01_files}/patches", "*.patch"))} ' in *\" $p \"*) ;; *) rm -f \"$p\" ;; esac; done",
        "systemctl daemon-reload",
        "systemctl enable --now srv-models.mount",
        "systemctl enable infer01-setup.service",
        "systemctl restart --no-block infer01-setup.service",
      ],
      length(var.user_keys) == 0 ? [] : ["/etc/homelab/homelab-users.sh"],
    )
  })
}

resource "proxmox_virtual_environment_vm" "infer01" {
  count = local.infer01_enabled ? 1 : 0

  name        = "infer01"
  description = "llama.cpp inference on the GPUs (Debian 13). Managed by Tofu (infer01.tf)."
  node_name   = var.infer01.node
  vm_id       = local.infer01_vmid
  # lab-zone: obs01 finds it under its name in the lab zone, as it does the bootc VMs.
  tags       = ["debian", "gpu", "lab-zone", "observe"]
  protection = true

  # What the ollama VM has: UEFI and PCIe for the cards. No enrolled keys, so Secure Boot is off
  # (DKMS modules aren't signed by anyone the firmware knows).
  machine       = "q35"
  bios          = "ovmf"
  scsi_hardware = "virtio-scsi-single"

  efi_disk {
    datastore_id      = local.infer01_os_datastore
    file_format       = "raw"
    type              = "4m"
    pre_enrolled_keys = false
  }

  cpu {
    cores = 8
    type  = "host"
  }

  memory {
    dedicated = var.infer01.memory
  }

  # The Debian disk Coder workspaces are cloned from (images/workspace-base): the pinned cloud image
  # plus the guest agent, which the push needs. 60G: CUDA is ~10, a llama.cpp build ~2.
  disk {
    datastore_id = local.infer01_os_datastore
    interface    = "scsi1"
    import_from  = proxmox_download_file.workspace_base.id
    size         = 60
    file_format  = "raw"
    iothread     = true
    discard      = "on"
  }

  # Models.
  disk {
    datastore_id = var.infer01.models_datastore
    interface    = "scsi2"
    size         = var.infer01.models_size
    file_format  = "raw"
    iothread     = true
    discard      = "on"
    backup       = false
  }

  boot_order = ["scsi1"]

  dynamic "hostpci" {
    # The cards, by their cluster PCI mappings: made by hand (Tofu's token may use mappings, not
    # change them).
    for_each = { for i, name in var.infer01.gpus : i => name }
    content {
      device  = "hostpci${hostpci.key}"
      mapping = hostpci.value
      pcie    = true
      rombar  = true
    }
  }

  network_device {
    mac_address = format("02:00:00:00:%02x:%02x", floor(local.infer01_vmid / 256), local.infer01_vmid % 256)
    bridge      = "vmbr0"
    model       = "virtio"
    firewall    = true
  }

  serial_device {}

  initialization {
    datastore_id = local.infer01_os_datastore
    upgrade      = false

    user_account {
      username = "admin"
      keys     = [var.admin_ssh_key]
    }

    ip_config {
      ipv4 {
        address = "${local.infer01_ip}/${split("/", var.network.subnet)[1]}"
        gateway = var.network.gateway
      }
    }

    dns {
      domain  = var.domain
      servers = var.network.dns_servers
    }
  }

  agent {
    enabled = true
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    # As the bootc VMs (modules/bootc_vm): never replaced by accident, and a newer base disk doesn't
    # touch a VM that exists.
    prevent_destroy = true
    ignore_changes  = [disk[0].import_from]
  }
}

locals {
  infer01_os_datastore = coalesce(var.infer01.os_datastore, var.datastore)
}

resource "terraform_data" "infer01_push" {
  count            = local.infer01_enabled ? 1 : 0
  triggers_replace = [sha256(local.infer01_push)]

  provisioner "local-exec" {
    command     = "${path.module}/../scripts/push-vm.py"
    environment = { PUSH_SPEC_GZ = base64gzip(local.infer01_push) }
  }

  lifecycle {
    replace_triggered_by = [proxmox_virtual_environment_vm.infer01]
  }
}

module "infer01_firewall" {
  source = "./modules/vm_firewall"
  count  = local.infer01_enabled ? 1 : 0

  node_name           = var.infer01.node
  vm_id               = proxmox_virtual_environment_vm.infer01[0].vm_id
  ip                  = local.infer01_ip
  admin_sources       = var.admin_sources
  scrape_source       = module.obs01.ip
  tailnet_ssh_sources = local.tailnet_ssh_from

  # Appended last: PVE rules are positional (modules/vm_firewall).
  rules = [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = tostring(local.infer01_port), source = module.mcpgw.ip, comment = "llama-server from the MCP gateway" },
    { type = "in", action = "ACCEPT", proto = "tcp", dport = tostring(local.infer01_port), source = module.coder.ip, comment = "llama-server from the Coder server (Coder Agents)" },
    { type = "in", action = "ACCEPT", proto = "tcp", dport = tostring(local.infer01_port), source = module.proxy["proxy01"].ip, comment = "llama-server's web UI from the reverse proxy (ai.<zone>)" },
    # llama-server serves /metrics on its API port; obs01 gets the whole unauthenticated API too
    # (the same trust level as mcpgw and Coder).
    { type = "in", action = "ACCEPT", proto = "tcp", dport = tostring(local.infer01_port), source = module.obs01.ip, comment = "llama-server's /metrics from Prometheus" },
  ]

  depends_on = [terraform_data.infer01_push]
}
