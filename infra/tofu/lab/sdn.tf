# The Proxmox SDN zone `coder` and its VNets: the Coder workspaces' network (agents, VLAN 30) and
# the agent support services' (agentsvc, VLAN 31). Here, not in pets, because lab is the first
# state `just bootstrap` applies and egress01 (egress01.tf) sits on agentsvc. Moved from
# tofu/pets/coder_proxmox.tf in Phase 5 (step 3); coder@pve's grants and the workspace clone
# source stay there and name these by their ids.
#
# Both VNets on every node's vmbr0, isolate_ports: guests on the same node's VNet bridge can't
# talk to each other at L2 (they only reach the uplink); guests on different nodes still meet on
# the switch, where the per-VM firewalls cover it.
#   agents:   VLAN 30, UniFi "Agents" (no DHCP; workspaces' static IPs come from their VMID).
#             coder@pve's SDN.Use is granted on this VNet alone, so Coder can't put a workspace on
#             any other VLAN, or untagged, even with its own credentials.
#   agentsvc: VLAN 31, UniFi "AgentSvc", inside the Agents zone, so a compromised support VM is no
#             better a foothold into Lab than a workspace is. Reserved for IaC: coder@pve gets NO
#             grant here (keep it that way), so a compromised Coder server can't plant a VM next
#             to the support services.
#
# Applying SDN regenerates the SDN part of each node's network config and runs ifreload there.
# Adding a VNet to the zone needs -replace=proxmox_sdn_applier.coder on that apply
# (replace_triggered_by ignores creates).

resource "proxmox_sdn_zone_vlan" "coder" {
  id     = "coder"
  bridge = "vmbr0"
}

resource "proxmox_sdn_vnet" "agents" {
  id            = "agents"
  zone          = proxmox_sdn_zone_vlan.coder.id
  alias         = "Coder workspaces (UniFi Agents VLAN)"
  tag           = 30
  isolate_ports = true
}

resource "proxmox_sdn_vnet" "agentsvc" {
  id            = "agentsvc"
  zone          = proxmox_sdn_zone_vlan.coder.id
  alias         = "Agent support services (UniFi AgentSvc VLAN)"
  tag           = 31
  isolate_ports = true
}

resource "proxmox_sdn_applier" "coder" {
  depends_on = [proxmox_sdn_zone_vlan.coder, proxmox_sdn_vnet.agents, proxmox_sdn_vnet.agentsvc]

  lifecycle {
    replace_triggered_by = [proxmox_sdn_zone_vlan.coder, proxmox_sdn_vnet.agents, proxmox_sdn_vnet.agentsvc]
  }
}
