# Proxmox VM firewall for a bootc VM with a static address (modules/bootc_vm, `firewall = true`).
#
# Inbound DROP by default. Every VM gets admin SSH (the Tofu push), the node_exporter scrape and
# its caller's `rules`; outbound follows `output_policy` (DROP only on VMs treated as exposed,
# e.g. coder). macfilter pins the NIC to its VMID-derived MAC, ipfilter-net0 to its static
# address, so it can't pose as another host; it may never answer DHCP or send router ads.
#
# Rules live in the cluster-wide /etc/pve/firewall/<vmid>.fw, so they follow the VM through HA
# migrations; the API answers for a VM through any node (checked 2026-11-29), so `node_name`
# needn't be where the VM runs. PVE rules are positional: append new rules at the end of a
# caller's list, or every rule below an insert is rewritten.

resource "proxmox_virtual_environment_firewall_options" "vm" {
  node_name = var.node_name
  vm_id     = var.vm_id

  enabled       = true
  input_policy  = "DROP"
  output_policy = var.output_policy
  dhcp          = false
  macfilter     = true
  ipfilter      = true
  ndp           = false
  radv          = false
}

resource "proxmox_virtual_environment_firewall_ipset" "ipfilter" {
  node_name = var.node_name
  vm_id     = var.vm_id
  name      = "ipfilter-net0"
  comment   = "Only source address net0 may use"

  cidr {
    name = var.ip
  }
}

# Everything that isn't a private (RFC 1918) address, for callers with outbound DROP.
resource "proxmox_virtual_environment_firewall_ipset" "internet" {
  count     = var.internet_ipset ? 1 : 0
  node_name = var.node_name
  vm_id     = var.vm_id
  name      = "internet"
  comment   = "Public IPv4: everything but the private ranges"

  # PVE refuses a zero prefix in an ipset, so 0.0.0.0/0 is two halves.
  cidr {
    name = "0.0.0.0/1"
  }
  cidr {
    name = "128.0.0.0/1"
  }
  cidr {
    name    = "10.0.0.0/8"
    nomatch = true
  }
  cidr {
    name    = "172.16.0.0/12"
    nomatch = true
  }
  cidr {
    name    = "192.168.0.0/16"
    nomatch = true
  }
}

locals {
  base_rules = [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "22", source = join(",", var.admin_sources), comment = "Admin SSH (the Tofu push)" },
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "9100", source = var.scrape_source, comment = "Prometheus node_exporter scrape" },
    { type = "out", action = "DROP", proto = "udp", sport = "67", comment = "No rogue DHCP server" },
  ]

  # Tailnet SSH (docs/tailscale-ssh.md): the subnet routers source-NAT tailnet traffic to their
  # own address, so it arrives from them; the tailnet ACLs decide who actually gets through. Kept
  # apart from admin_sources' rule so that one keeps its exact meaning. Appended after the
  # caller's rules: PVE rules are positional (see above).
  tailnet_ssh_rules = length(var.tailnet_ssh_sources) == 0 ? [] : [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "22", source = join(",", var.tailnet_ssh_sources), comment = "Tailnet SSH via the subnet routers (gated by the tailnet ACLs)" },
  ]

  rules = concat(local.base_rules, var.rules, local.tailnet_ssh_rules)
}

resource "proxmox_virtual_environment_firewall_rules" "vm" {
  node_name = var.node_name
  vm_id     = var.vm_id

  dynamic "rule" {
    for_each = local.rules
    content {
      type    = rule.value.type
      action  = rule.value.action
      proto   = try(rule.value.proto, null)
      dport   = try(rule.value.dport, null)
      sport   = try(rule.value.sport, null)
      macro   = try(rule.value.macro, null)
      source  = try(rule.value.source, null)
      dest    = try(rule.value.dest, null)
      comment = rule.value.comment
    }
  }

  lifecycle {
    # An empty source or dest means "any" to PVE: an ACCEPT that names a peer must name it.
    precondition {
      condition = alltrue([for r in local.rules : (
        r.action != "ACCEPT" || try(r.macro, null) != null ||
        (r.type == "in" ? try(r.source, "") != "" : try(r.dest, "") != "")
      )])
      error_message = "Every ACCEPT rule needs a source (in) or dest (out); an empty one would mean any."
    }
  }

  depends_on = [
    proxmox_virtual_environment_firewall_options.vm,
    proxmox_virtual_environment_firewall_ipset.ipfilter,
    proxmox_virtual_environment_firewall_ipset.internet,
  ]
}
