# searxng: SearXNG metasearch (search.<domain> through proxy01), with a Redis sidecar for its
# rate limiter. Stateless: settings are pushed, the secret key comes from Bitwarden, and
# Redis keeps nothing (no snapshots, no AOF), so there's no data disk and no backup.
# Migrated from the old pets state in Phase 4 (step 1); its old data disk held only the rendered
# settings.

locals {
  searxng_images = {
    searxng = "docker.io/searxng/searxng:2026.12.18-d370bd309"
    redis   = "docker.io/library/redis:8.12.2-alpine"
  }
  searxng_files = "${path.module}/files/searxng"
}

module "searxng" {
  source = "./modules/bootc_vm"

  name      = "searxng"
  vmid      = 111
  cores     = 2
  memory    = 2048
  disk_size = 20
  channel   = "stable"
  tags      = ["searxng"]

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
    { path = "/etc/containers/systemd/searxng.network", content = file("${local.searxng_files}/searxng.network") },
    {
      path    = "/etc/containers/systemd/searxng-redis.container"
      content = templatefile("${local.searxng_files}/searxng-redis.container.tftpl", { image = local.searxng_images.redis })
    },
    {
      path    = "/etc/containers/systemd/searxng.container"
      content = templatefile("${local.searxng_files}/searxng.container.tftpl", { image = local.searxng_images.searxng })
    },
    {
      path    = "/etc/searxng/settings.yml"
      content = templatefile("${local.searxng_files}/settings.yml.tftpl", { base_url = "https://search.${var.domain}" })
    },
    { path = "/etc/greenboot/check/required.d/50-searxng.sh", content = file("${local.searxng_files}/50-searxng.sh"), mode = "0755" },
  ]

  run = ["systemctl daemon-reload"]

  # SearXNG reads SEARXNG_SECRET in place of server.secret_key, so settings.yml holds no secret.
  secrets = [
    { item = "searxng/searxng_secret_key", command = "tr -d '[:space:]' | podman secret create --replace searxng-secret - >/dev/null" },
  ]

  run_after_secrets = [
    "systemctl restart searxng-redis.service searxng.service",
    "for i in $(seq 60); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/healthz && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/healthz",
  ]
}
