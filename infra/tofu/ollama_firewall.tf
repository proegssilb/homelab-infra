# Proxmox VM firewall on the ollama VM (VM 100 on grunt, Lab VLAN).
#
# The VM itself is hand-managed and isn't in any tofu state; only this fence
# is. It runs ai-engine (github proegssilb/ai-engine; the chat models on both
# GPUs) and Ollama (CPU only, embeddings until ai-engine has them).
#
# - 11435, ai-engine's inference port, and 11434, Ollama: the MCP gateway
#   only; it serves them to Coder workspaces (agentgateway's `llm` section,
#   mcpgw.tf). Neither has authentication for inference. Same for 8090, a
#   hand-run llama-server for eval candidates (mcpgw.tf, `llamacpp`). Ollama (11434) also
#   from the Coder server, for Coder Agents (coder.tf, local.coder_agents).
# - 11436, ai-engine's management port (web UI, pulls, placement; its
#   `management_listen`): proxy01 only, where ai.<zone> puts Authentik's
#   forward auth in front of it (files/proxy/vhosts_apps.yml). ai-engine's API
#   key guards the changes behind that.
#
# Everything else on the VM (SSH, Open WebUI on 8080, which has its own login)
# keeps the default ACCEPT it had before this file.
#
# A firewall outside the guest on purpose: it holds even when something on the
# VM publishes a port past the guest's INPUT chain (Docker does).

locals {
  ollama_fw_vmid = 100
  ollama_fw_node = "grunt"
  # Its address (from the gateway's DHCP: the VM predates the static scheme). Update it if that moves.
  ollama_fw_ip       = cidrhost(var.network.subnet, 54)
  ollama_model_ports = "8090,11434,11435"
  ai_engine_mgmt     = "11436"
}

resource "proxmox_virtual_environment_firewall_options" "ollama" {
  node_name = local.ollama_fw_node
  vm_id     = local.ollama_fw_vmid

  enabled       = true
  input_policy  = "ACCEPT"
  output_policy = "ACCEPT"
  dhcp          = true
  macfilter     = true
  ipfilter      = false
  ndp           = true
  radv          = false
}

resource "proxmox_virtual_environment_firewall_rules" "ollama" {
  node_name = local.ollama_fw_node
  vm_id     = local.ollama_fw_vmid

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = local.ollama_model_ports
    source  = module.mcpgw.ip
    comment = "ai-engine, Ollama and llama-server from the MCP gateway"
  }
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "11434"
    source  = module.coder.ip
    comment = "Ollama from the Coder server (Coder Agents)"
  }
  rule {
    type    = "in"
    action  = "DROP"
    proto   = "tcp"
    dport   = local.ollama_model_ports
    comment = "ai-engine, Ollama and llama-server: nobody else"
  }
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = local.ai_engine_mgmt
    source  = module.proxy["proxy01"].ip
    comment = "ai-engine management and web UI from the reverse proxy (ai.<zone>)"
  }
  rule {
    type    = "in"
    action  = "DROP"
    proto   = "tcp"
    dport   = local.ai_engine_mgmt
    comment = "ai-engine management: nobody else"
  }

  depends_on = [
    proxmox_virtual_environment_firewall_options.ollama,
  ]
}
