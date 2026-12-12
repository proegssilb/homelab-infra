# Proxmox VM firewall on the ollama VM (VM 100 on grunt, Lab VLAN).
#
# The VM itself is hand-managed and isn't in any tofu state; only this fence
# is. ai-engine (11435) and Ollama (11434, embeddings only) listen on the VM's
# address so the MCP gateway can serve them to Coder workspaces (agentgateway's
# `llm` section, mcpgw.tf). Neither has authentication of its own, so
# both model ports admit mcpgw and nobody else; everything else on the VM
# (SSH, Open WebUI) keeps the default ACCEPT it had before this file.
#
# A firewall outside the guest on purpose: it holds even when something on the
# VM publishes a port past the guest's INPUT chain (Docker does).

locals {
  ollama_fw_vmid     = 100
  ollama_fw_node     = "grunt"
  ollama_model_ports = "11434,11435"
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
    comment = "ai-engine and Ollama from the MCP gateway"
  }
  rule {
    type    = "in"
    action  = "DROP"
    proto   = "tcp"
    dport   = local.ollama_model_ports
    comment = "ai-engine and Ollama: nobody else"
  }

  depends_on = [
    proxmox_virtual_environment_firewall_options.ollama,
  ]
}
