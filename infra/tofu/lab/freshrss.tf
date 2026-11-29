# freshrss: FreshRSS (rss.<domain> through proxy01), database on pg01, login through Authentik
# (OIDC, provider in tofu/pets/authentik_apps.tf). Migrated in place from tofu/pets in Phase 4
# (step 3): the Ansible-era ext4 data disk came over untouched (data/ and extensions/, root:www-data
# as the image expects).
#
# FreshRSS keeps its database settings in data/config.php once installed, so FRESHRSS_INSTALL
# only acts on an empty disk (do-install exits 3, "already installed", otherwise). The push
# re-points the existing install at pg01's lab-zone name and SSO login (http_auth) with
# reconfigure.php, so config.php follows this file rather than the first install.

locals {
  freshrss_image    = "docker.io/freshrss/freshrss:1.30.4"
  freshrss_data_dir = "/var/lib/freshrss"
  freshrss_files    = "${path.module}/files/freshrss"
  freshrss_db_host  = "pg01.${var.zone}"
  # FreshRSS's default user (the one the install creates, and shown to anonymous visitors).
  freshrss_default_user = "admin"
}

module "freshrss" {
  source = "../modules/bootc_vm"

  name      = "freshrss"
  vmid      = 109
  cores     = 1
  memory    = 1024
  disk_size = 20
  channel   = "stable"
  tags      = ["freshrss"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id

  data_disks = [
    { size = 10, datastore = "ceph-ssd-pool", mount = local.freshrss_data_dir },
  ]

  node_name       = local.common.node_name
  datastore       = local.common.datastore
  install_disk_id = local.common.install_disk_id
  image           = local.common.image
  network         = local.common.network
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror

  files = [
    {
      path = "/etc/containers/systemd/freshrss.container"
      content = templatefile("${local.freshrss_files}/freshrss.container.tftpl", {
        image    = local.freshrss_image
        data_dir = local.freshrss_data_dir
        domain   = var.domain
      })
    },
    { path = "/etc/greenboot/check/required.d/50-freshrss.sh", content = file("${local.freshrss_files}/50-freshrss.sh"), mode = "0755" },
  ]

  run = [
    "systemctl daemon-reload",
    "install -d -m 0750 -g 33 ${local.freshrss_data_dir}/data ${local.freshrss_data_dir}/extensions",
  ]

  # The DB password goes into the whole FRESHRSS_INSTALL value (one Podman secret), since the
  # entrypoint takes the install options as a single variable.
  secrets = [
    { item = "freshrss/freshrss_oidc_client_secret", command = "tr -d '[:space:]' | podman secret create --replace freshrss-oidc-secret - >/dev/null" },
    {
      item    = "all/freshrss_db_pass"
      command = "read -r p; printf -- '--api-enabled\\n--default-user ${local.freshrss_default_user}\\n--auth-type http_auth\\n--base-url https://rss.${var.domain}\\n--db-type pgsql\\n--db-host ${local.freshrss_db_host}\\n--db-base freshrss\\n--db-user freshrss\\n--db-password %s' \"$p\" | podman secret create --replace freshrss-install - >/dev/null"
    },
  ]

  run_after_secrets = [
    "systemctl restart freshrss.service",
    "for i in $(seq 60); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/api/greader.php && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/api/greader.php",
    "podman exec freshrss php cli/reconfigure.php --db-host ${local.freshrss_db_host} --auth-type http_auth >/dev/null",
    "curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/api/greader.php",
  ]
}
