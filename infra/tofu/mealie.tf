# mealie: Mealie recipes (meals.<domain> through proxy01), database on pg01, login through
# Authentik (OIDC, provider in tofu/authentik_apps.tf). Migrated in place from the old pets state in
# Phase 4 (step 3): the Ansible-era ext4 data disk came over untouched (data/, owned 1000:1000,
# the PUID/PGID the image runs as). The OS disk stays 40G (Proxmox never shrinks).

locals {
  mealie_image    = "ghcr.io/mealie-recipes/mealie:v3.30.0"
  mealie_data_dir = "/var/lib/mealie"
  mealie_files    = "${path.module}/files/mealie"
}

module "mealie" {
  source = "./modules/bootc_vm"

  name      = "mealie"
  vmid      = 108
  cores     = 2
  memory    = 2048
  disk_size = 40
  channel   = "stable"
  tags      = ["mealie"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id

  data_disks = [
    { size = 10, datastore = "ceph-ssd-pool", mount = local.mealie_data_dir },
  ]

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
      path = "/etc/containers/systemd/mealie.container"
      content = templatefile("${local.mealie_files}/mealie.container.tftpl", {
        image    = local.mealie_image
        data_dir = local.mealie_data_dir
        domain   = var.domain
      })
    },
    { path = "/etc/greenboot/check/required.d/50-mealie.sh", content = file("${local.mealie_files}/50-mealie.sh"), mode = "0755" },
  ]

  run = [
    "systemctl daemon-reload",
    "install -d -m 0755 -o 1000 -g 1000 ${local.mealie_data_dir}/data",
  ]

  # The DB password goes into the whole connection URL (one Podman secret), as the role did.
  secrets = [
    { item = "mealie/mealie_oidc_client_secret", command = "tr -d '[:space:]' | podman secret create --replace mealie-oidc-secret - >/dev/null" },
    {
      item    = "all/mealie_db_pass"
      command = "read -r p; printf 'postgresql://mealie:%s@pg01.${var.zone}/mealie' \"$p\" | podman secret create --replace mealie-db-url - >/dev/null"
    },
  ]

  run_after_secrets = [
    "systemctl restart mealie.service",
    "for i in $(seq 90); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:9000/api/app/about && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:9000/api/app/about",
  ]
}
