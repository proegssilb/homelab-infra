# coder: the Coder server (dev.<domain> through proxy01), which builds workspace VMs (VMID
# 1000-1999) on Proxmox as coder@pve (tofu/coder_proxmox.tf). Rebuilt fresh in Phase 5
# (step 1): its state is all in the database on coderdb (coderdb.tf); the OS disk only caches.
# The push creates the coder-admin Owner on a fresh database and pushes the workspace template
# (files/coder/proxmox-vm/main.tf) with the variables below whenever either changes
# (files/coder/coder-setup.py).
#
# Treated as exposed: it holds the coder@pve password and the SSH key into every workspace, and
# runs the Terraform that builds them. If an agent ever gets code running here (e.g. through an
# Owner session opened inside a workspace), the VM firewall below keeps that foothold from
# reaching the rest of Lab: both directions default to DROP, and only what Coder needs passes.

locals {
  # Coder migrates its schema when a new version starts, and there's no going back from that but
  # a restore: before bumping, run a dump on coderdb (systemctl start homelab-pg-dump@postgres).
  coder_image    = "ghcr.io/coder/coder:v2.40.4@sha256:bdd675af05931a02698ee47ece089b22b5d90a0d8738df2925e4d64c952be869"
  coder_files    = "${path.module}/files/coder"
  coder_template = "proxmox-vm"

  # The workspace template's variables (a file, not --variable flags: the CLI splits flag values
  # on commas). The template documents each one.
  coder_template_vars = {
    clone_template_vmid    = 903 # coder-template (tofu/coder_proxmox.tf), NIC on the agents VNet
    clone_template_node    = var.coder_workspace_nodes.template_node
    nodes                  = join(",", var.coder_workspace_nodes.nodes)
    datastore              = "ceph-ssd-pool"
    bridge                 = "agents" # SDN VNet (VLAN 30); it tags the traffic itself
    vlan_id                = 0
    pool                   = "coder"
    vmid_min               = 1000
    vmid_max               = 1239 # static IPs .10-.249 of the agents /24 (cidrhost(agents, 10 + vmid - 1000))
    cpu_type               = "x86-64-v3"
    disk_iops              = 1000
    disk_iops_burst        = 4000
    disk_read_mbps         = 200
    disk_read_mbps_burst   = 400
    disk_write_mbps        = 100
    disk_write_mbps_burst  = 200
    ssh_sources            = module.coder.ip # the agent install comes in over SSH from here
    agents_cidr            = var.agents_cidr
    forgejo_ssh_url_prefix = "ssh://git@code.${var.domain}:2222/"
    forgejo_web_url_prefix = "https://code.${var.domain}/"
    egress_proxy_url       = "http://egress01.${var.zone}:8080"
    no_proxy               = join(",", ["localhost", "127.0.0.1", "::1", var.domain, ".${var.domain}"])
    apt_proxy_url          = "http://aptcache01.${var.zone}:3142"
    ntp_server             = "egress01.${var.zone}"
    llm_base_url           = "https://mcp.${var.domain}/llm/v1"
  }

  # Coder Agents (the chat in Coder's UI; its agent loop runs here, on the Coder server, not in
  # workspaces). The push creates these when missing (files/coder/coder-setup.py); the UI can add
  # more. qwen4 comes straight from llama-server on infer01 (both GPUs, two slots),
  # not through mcpgw: mcpgw wants each user's own Authentik token and Coder Agents sends a
  # provider-wide key. Coder's own login (coder-users) is what limits who uses it.
  coder_agents = {
    providers = [{
      type         = "openai-compat"
      name         = "lab-llama"
      display_name = "Lab llama.cpp"
      base_url     = "http://infer01.${var.zone}:${local.infer01_port}/v1"
      api_key      = "unused" # llama-server ignores it; Coder's OpenAI client wants one
      models = [{
        model        = "qwen4"
        display_name = "Qwen4 35B-A3B (lab)"
        is_default   = true
        # One slot's context (local.infer01_models).
        context_limit = 262144
      }]
    }]
  }
}

module "coder" {
  source = "./modules/bootc_vm"

  name      = "coder"
  vmid      = 116
  cores     = 4
  memory    = 8192
  disk_size = 40
  channel   = "stable"
  tags      = ["coder"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id
  firewall  = true

  node_name       = local.common.node_name
  datastore       = local.common.datastore
  install_disk_id = local.common.install_disk_id
  image           = local.common.image
  network         = local.common.network
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror
  user_keys       = local.common.user_keys

  files = [
    { path = "/etc/containers/systemd/coder.container", content = templatefile("${local.coder_files}/coder.container.tftpl", { image = local.coder_image, domain = var.domain }) },
    { path = "/etc/coder/templates/${local.coder_template}/main.tf", content = file("${local.coder_files}/${local.coder_template}/main.tf") },
    # Installed into each workspace by the template (its test, llm_auth_proxy_test.py, stays here).
    { path = "/etc/coder/templates/${local.coder_template}/llm_auth_proxy.py", content = file("${local.coder_files}/${local.coder_template}/llm_auth_proxy.py") },
    # The same for issue-queue and Pi's settings merge (tests issue_queue_test.py,
    # pi_settings_test.py stay here too) and Pi's lab output-cap extension.
    { path = "/etc/coder/templates/${local.coder_template}/issue_queue.py", content = file("${local.coder_files}/${local.coder_template}/issue_queue.py") },
    { path = "/etc/coder/templates/${local.coder_template}/pi_settings.py", content = file("${local.coder_files}/${local.coder_template}/pi_settings.py") },
    { path = "/etc/coder/templates/${local.coder_template}/pi_lab_output_cap.ts", content = file("${local.coder_files}/${local.coder_template}/pi_lab_output_cap.ts") },
    { path = "/etc/coder/templates/${local.coder_template}.vars.yml", content = join("", [for k, v in local.coder_template_vars : "${k}: ${jsonencode(tostring(v))}\n"]) },
    { path = "/etc/coder/setup.json", content = jsonencode({ admin_username = "coder-admin", admin_email = "coder-admin@${var.domain}", template = local.coder_template, agents = local.coder_agents }) },
    { path = "/etc/coder/coder-setup.py", content = file("${local.coder_files}/coder-setup.py"), mode = "0755" },
    # The public half of the workspace key (the private half comes from Bitwarden below).
    { path = "/var/lib/coder/workspace-ssh/id_ed25519.pub", content = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDPx9k/tH1Z/B45jbQ0fpTDtBR1DYt5i4Ct1ncBJqVec coder-workspaces\n" },
    { path = "/etc/greenboot/check/required.d/50-coder.sh", content = file("${local.coder_files}/50-coder.sh"), mode = "0755" },
  ]

  run = [
    "systemctl daemon-reload",
    # Read by the container's coder user (uid 1000) when it provisions workspace VMs.
    "install -d -m 0700 -o 1000 -g 1000 /var/lib/coder/workspace-ssh",
    "chown 1000:1000 /var/lib/coder/workspace-ssh/id_ed25519.pub",
  ]

  secrets = [
    {
      item    = "all/coder_db_password"
      command = "read -r p; printf 'postgresql://coder:%s@coderdb.${var.zone}/coder?sslmode=require' \"$p\" | podman secret create --replace coder-db-url - >/dev/null"
    },
    { item = "coder/coder_oidc_client_secret", command = "tr -d '[:space:]' | podman secret create --replace coder-oidc-secret - >/dev/null" },
    { item = "coder/coder_llm_client_secret", command = "tr -d '[:space:]' | podman secret create --replace coder-llm-client-secret - >/dev/null" },
    { item = "coder/coder_proxmox_password", command = "tr -d '[:space:]' | podman secret create --replace coder-proxmox-password - >/dev/null" },
    { item = "all/forgejo_keys_client_token", command = "tr -d '[:space:]' | podman secret create --replace coder-forgejo-keys-token - >/dev/null" },
    # Blank lines dropped, one trailing newline: what ssh wants in a key file.
    { item = "coder/coder_workspace_ssh_private_key", command = "(umask 077 && awk 'NF' > /var/lib/coder/workspace-ssh/id_ed25519) && chown 1000:1000 /var/lib/coder/workspace-ssh/id_ed25519 && chmod 0400 /var/lib/coder/workspace-ssh/id_ed25519" },
    { item = "coder/coder_admin_password", command = "install -d -m 0700 /run/homelab-coder && (umask 077 && cat > /run/homelab-coder/admin_password)" },
  ]

  run_after_secrets = [
    "systemctl restart coder.service",
    "python3 /etc/coder/coder-setup.py",
  ]
}

# In:  proxy01 -> Coder's HTTP port (dev.<domain>), the scrapes (node_exporter from the module,
#      Coder's own metrics here), admin SSH (module).
# Out: proxy01 (the Proxmox API at proxmox.<domain>, Forgejo at code.<domain>, Coder's own
#      dev.<domain>, Authentik at auth.<domain> for OIDC login, the deploy-key proxy on 9443 that
#      mints workspace keys, and the bootc image updates from code.<domain>), PostgreSQL on
#      coderdb, SSH into workspaces (agent install), the apt cache and the registry mirror
#      (aptcache01), Loki, llama-server on infer01 (Coder Agents' model), gateway DNS, and the internet (container images, Terraform providers,
#      registry.coder.com modules, NTP): everything outside the private ranges.
module "coder_firewall" {
  source = "./modules/vm_firewall"

  node_name           = local.common.node_name
  vm_id               = module.coder.vmid
  ip                  = module.coder.ip
  admin_sources       = var.admin_sources
  scrape_source       = module.obs01.ip
  output_policy       = "DROP"
  internet_ipset      = true
  tailnet_ssh_sources = local.tailnet_ssh_from

  rules = [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "7080", source = module.proxy["proxy01"].ip, comment = "Coder HTTP from the reverse proxy (dev.<domain>)" },
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "2112", source = module.obs01.ip, comment = "Prometheus scrape of Coder's own metrics" },
    { type = "out", action = "ACCEPT", proto = "tcp", dport = "443,9443", dest = module.proxy["proxy01"].ip, comment = "Reverse proxy: Proxmox API, Forgejo (and image updates), Coder, Authentik; 9443 deploy-key proxy" },
    { type = "out", action = "ACCEPT", proto = "tcp", dport = "5432", dest = module.coderdb.ip, comment = "PostgreSQL on coderdb" },
    { type = "out", action = "ACCEPT", proto = "tcp", dport = "22", dest = var.agents_cidr, comment = "SSH into workspaces (agent install)" },
    { type = "out", action = "ACCEPT", proto = "tcp", dport = "3142,5000", dest = module.aptcache01.ip, comment = "apt-cacher-ng and the registry mirror (Zot)" },
    { type = "out", action = "ACCEPT", proto = "tcp", dport = "3100", dest = module.obs02.ip, comment = "Alloy -> Loki" },
    { type = "out", action = "ACCEPT", proto = "tcp", dport = tostring(local.infer01_port), dest = local.infer01_ip, comment = "Coder Agents -> llama-server (qwen4) on infer01" },
    { type = "out", action = "ACCEPT", macro = "DNS", dest = join(",", var.network.dns_servers), comment = "DNS (gateway)" },
    { type = "out", action = "ACCEPT", dest = "+guest/internet", comment = "Internet: images, providers, modules, NTP" },
  ]

  depends_on = [module.coder]
}
