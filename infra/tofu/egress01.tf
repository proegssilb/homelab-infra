# egress01: the Coder workspaces' egress proxy (mitmproxy on 8080) and NTP server (chrony), on the
# agentsvc VNet (VLAN 31, UniFi "AgentSvc"; sdn.tf). Workspaces have no direct internet (UniFi
# "Agents: workspaces -> internet only via egress proxy"); AgentSvc isn't matched by that block,
# so egress01 keeps its internet. Sees every request workspaces make through it: treat it as
# sensitive. Rebuilt fresh in Phase 5 (step 3): nothing on it to keep (no TLS interception, so no
# CA; the allowlist is below).
#
# Each service is an entry in local.egress01_services (VM firewall) plus a UniFi "Agents:
# workspaces -> AgentSvc ..." allow from VLAN 30. Its address is the VMID in the AgentSvc subnet
# (lab tfvar agentsvc_network), outside AgentSvc's DHCP pool.

locals {
  egress01_files = "${path.module}/files/egress01"
  egress01_image = "docker.io/mitmproxy/mitmproxy:12.3.1@sha256:2711066c855659b5af8b1dbb84494ed3eff69b42ece439c60b4fe09a2db829d4"

  egress01_services = [
    { port = "8080", proto = "tcp", comment = "mitmproxy (HTTP/HTTPS proxy)" },
    { port = "123", proto = "udp", comment = "NTP (chrony)" },
  ]

  # Destination allowlist (files/egress01/allowlist.py). "shadow" passes everything and tags each
  # connection in the log: find the misses in Loki with
  #   {host=~"egress01([.].+)?", unit="egress-proxy.service"} |= "egress would refuse"
  # "enforce" refuses hosts not listed. Non-public destinations are refused in both modes.
  # Entries: "host" (exactly that host) or "*.domain" (subdomains, not the domain itself).
  egress01_allowlist_mode = "shadow"
  egress01_allowlist = [
    # Coder template bootstrap (code-server install script and release)
    "code-server.dev",
    # GitHub: source, tarballs, release binaries. No credentials in workspaces, but it's still
    # an upload channel (public gists, issues) once enforced.
    "github.com",
    "api.github.com",
    "codeload.github.com",
    "raw.githubusercontent.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    # Agent model API and tooling (Claude Code); adjust to the agents in use
    "api.anthropic.com",
    "claude.ai",
    "console.anthropic.com",
    "statsig.anthropic.com",
    # Rust
    "crates.io",
    "index.crates.io",
    "static.crates.io",
    "static.rust-lang.org",
    "sh.rustup.rs",
    # Python
    "pypi.org",
    "files.pythonhosted.org",
    # npm
    "registry.npmjs.org",
    # Container images
    "registry-1.docker.io",
    "auth.docker.io",
    "production.cloudflare.docker.com",
    "ghcr.io",
    "pkg-containers.githubusercontent.com",
    # Reference
    "wikipedia.org",
    "*.wikipedia.org",
    "upload.wikimedia.org",
    "stackoverflow.com",
    "*.stackoverflow.com",
    "cdn.sstatic.net",
  ]
}

module "egress01" {
  source = "./modules/bootc_vm"

  name      = "egress01"
  vmid      = 117
  cores     = 2
  memory    = 2048
  disk_size = 20
  channel   = "stable"
  tags      = ["agentsvc", "egress_proxy"]
  firewall  = true

  node_name       = local.common.node_name
  datastore       = local.common.datastore
  install_disk_id = local.common.install_disk_id
  image           = local.common.image
  network         = merge(var.agentsvc_network, { domain = var.domain, bridge = proxmox_sdn_vnet.agentsvc.id })
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror
  user_keys       = local.common.user_keys

  files = [
    { path = "/etc/containers/systemd/egress-proxy.container", content = templatefile("${local.egress01_files}/egress-proxy.container.tftpl", { image = local.egress01_image, mode = local.egress01_allowlist_mode }) },
    { path = "/etc/egress-proxy/allowlist.py", content = file("${local.egress01_files}/allowlist.py") },
    { path = "/etc/egress-proxy/block_private.py", content = file("${local.egress01_files}/block_private.py") },
    { path = "/etc/egress-proxy/allowlist.txt", content = "# Rendered by Tofu (tofu/egress01.tf, local.egress01_allowlist) — do not edit on the VM.\n${join("\n", local.egress01_allowlist)}\n" },
    { path = "/etc/chrony.conf", content = templatefile("${local.egress01_files}/chrony.conf.tftpl", { allow = [var.agents_cidr] }) },
    { path = "/etc/greenboot/check/required.d/50-egress01.sh", content = file("${local.egress01_files}/50-egress01.sh"), mode = "0755" },
  ]

  run = [
    "systemctl daemon-reload",
    "systemctl restart chronyd.service",
    "systemctl restart egress-proxy.service",
    "for i in $(seq 60); do timeout 5 bash -c '</dev/tcp/127.0.0.1/8080' 2>/dev/null && break; sleep 2; done; timeout 5 bash -c '</dev/tcp/127.0.0.1/8080'",
  ]

  depends_on = [proxmox_sdn_applier.coder]
}

# In: the services from the workspace subnet (plus admin SSH and the scrape, from the module).
# Out: open (the internet it proxies to, NTP pools).
module "egress01_firewall" {
  source = "./modules/vm_firewall"

  node_name           = local.common.node_name
  vm_id               = module.egress01.vmid
  ip                  = module.egress01.ip
  admin_sources       = var.admin_sources
  scrape_source       = module.obs01.ip
  tailnet_ssh_sources = local.tailnet_ssh_from

  rules = [for s in local.egress01_services : {
    type = "in", action = "ACCEPT", proto = s.proto, dport = s.port, source = var.agents_cidr, comment = "Workspaces: ${s.comment}"
  }]

  # After the first push: the push comes in on SSH before any rule exists.
  depends_on = [module.egress01]
}
