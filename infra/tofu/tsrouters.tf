# tsrouter01/02: the pair of Tailscale subnet routers (advertise var.tsrouter_routes into the
# tailnet; both advertise the same routes, Tailscale fails over between them). Rebuilt as bootc
# VMs in Phase 3 from LXCs (same VMIDs, so the VM replaces the container one at a time). A router
# has no data disk: its node identity is in /var, and a rebuild logs in again with the key in
# Bitwarden (tailscale_router/tailscale_authkey; console auth keys last 90 days at most, so check
# it's still valid before rebuilding one).

locals {
  tailscale_image = "docker.io/tailscale/tailscale:v1.106.6" # same version as the LXCs ran
  tsrouters = {
    tsrouter01 = { vmid = 201, update_window = "*-*-* 08:20" }
    tsrouter02 = { vmid = 202, update_window = "*-*-* 08:00" }
  }
}

module "tsrouter" {
  source   = "./modules/bootc_vm"
  for_each = local.tsrouters

  name          = each.key
  vmid          = each.value.vmid
  cores         = 1
  memory        = 1024
  disk_size     = 20
  channel       = "stable"
  update_window = each.value.update_window # never both at once
  tags          = ["tailscale_router"]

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
    {
      path = "/etc/containers/systemd/tailscale.container"
      content = templatefile("${path.module}/files/tsrouter/tailscale.container.tftpl", {
        image    = local.tailscale_image
        hostname = each.key
        routes   = join(",", var.tsrouter_routes)
        tags     = "tag:homelab,tag:homelab-router"
      })
    },
    { path = "/etc/greenboot/check/required.d/50-tailscale.sh", source = "${path.module}/files/tsrouter/50-tailscale.sh", mode = "0755" },
  ]

  run = ["install -d -m 0700 /var/lib/tailscale"]

  secrets = [{
    item    = "tailscale_router/tailscale_authkey"
    command = "python3 -c 'import sys; sys.stdout.write(sys.stdin.read().strip())' | podman secret create --replace tailscale-authkey - >/dev/null"
  }]

  # Starts it on the first push; on later pushes a restart picks up config changes (the node
  # stays logged in: TS_AUTH_ONCE).
  run_after_secrets = [
    "systemctl restart tailscale.service",
    "for i in $(seq 60); do podman exec tailscale tailscale status --json 2>/dev/null | grep -q '\"BackendState\": *\"Running\"' && break; sleep 5; done; podman exec tailscale tailscale status --json | grep -q '\"BackendState\": *\"Running\"'",
  ]
}

# The two routers never share a node (one node down leaves one router up). Through the HA
# resources, which depend on the VMs (CLAUDE.md: proxmox_haresource dependency trap).
resource "proxmox_harule" "tsrouter_anti_affinity" {
  rule     = "tsrouter-separate"
  type     = "resource-affinity"
  affinity = "negative"
  resources = toset([
    proxmox_haresource.vm["tsrouter01"].resource_id,
    proxmox_haresource.vm["tsrouter02"].resource_id,
  ])
}
