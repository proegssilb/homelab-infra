# nextcloud: Nextcloud files (nc.<domain>) with Collabora Online as its office editor
# (office.<domain>), both through proxy01, LAN-only. Login through Authentik (user_oidc,
# provider in tofu/authentik_apps.tf); the local admin is the break-glass login at
# /login?direct=1. Rebuilt fresh in Phase 4 (alternatives and non-goals: docs/bootc-lab-design.md):
# the old Debian VM held only Nextcloud's default files. Two data disks:
#   scsi2, 20G SSD   /var/lib/nextcloud        /var/www/html (code, config, apps), Postgres;
#   scsi3, 200G HDD  /var/lib/nextcloud_files  user files (datadirectory), nightly pg_dumps.
# Nextcloud, Postgres, valkey and Collabora are Quadlets on a private network; Nextcloud and
# Collabora publish ports for proxy01. Background jobs: nextcloud-cron.timer (every 5 min).

locals {
  nextcloud_state_dir = "/var/lib/nextcloud"
  nextcloud_files_dir = "/var/lib/nextcloud_files"
  nextcloud_files     = "${path.module}/files/nextcloud"
  nextcloud_host      = "nc.${var.domain}"
  nextcloud_office    = "office.${var.domain}"
  # Quadlet name => image.
  nextcloud_images = {
    "nextcloud-app"       = "docker.io/library/nextcloud:35.0.3-apache"
    "nextcloud-db"        = "docker.io/library/postgres:17.12"
    "nextcloud-redis"     = "docker.io/valkey/valkey:9.2.1"
    "nextcloud-collabora" = "docker.io/collabora/code:26.04.6.2.1"
  }
  nextcloud_template_vars = {
    state_dir   = local.nextcloud_state_dir
    files_dir   = local.nextcloud_files_dir
    public_host = local.nextcloud_host
    office_host = local.nextcloud_office
    proxy_ip    = module.proxy["proxy01"].ip
  }
  # Read by files/nextcloud/nc-setup.py on every push.
  nextcloud_setup = {
    system = {
      # New accounts start empty (no sample files or templates).
      skeletondirectory = ""
      templatedirectory = ""
      # office.<domain> and auth.<domain> resolve to proxy01's private address.
      allow_local_remote_servers = true
      # Heavy background jobs at 01:00-05:00 UTC.
      maintenance_window_start = 1
    }
    # LAN-only: nothing that talks to other servers or phones home; no AI/ML (photos are immich's).
    apps_disable = ["federation", "lookup_server_connector", "survey_client",
    "nextcloud_announcements", "firstrunwizard", "app_api", "recognize"]
    apps_enable = ["richdocuments", "user_oidc"]
    # federatedfilesharing and lookup_server_connector can't be disabled (always on); their
    # sharing and lookup-server settings are switched off instead.
    app_config = {
      files_sharing = {
        outgoing_server2server_share_enabled       = "no"
        incoming_server2server_share_enabled       = "no"
        outgoing_server2server_group_share_enabled = "no"
        incoming_server2server_group_share_enabled = "no"
        lookupServerEnabled                        = "no"
        lookupServerUploadEnabled                  = "no"
      }
    }
    richdocuments = {
      wopi_url        = "https://${local.nextcloud_office}"
      public_wopi_url = "https://${local.nextcloud_office}"
      # Collabora's WOPI calls come from this VM (through proxy01, which Nextcloud trusts).
      wopi_allowlist                   = "${cidrhost(var.network.subnet, 103)},${module.proxy["proxy01"].ip}"
      disable_certificate_verification = "no"
    }
    oidc = {
      name          = "Authentik"
      client_id     = "nextcloud"
      discovery_uri = "https://auth.${var.domain}/application/o/nextcloud/.well-known/openid-configuration"
      scope         = "openid email profile"
    }
  }
}

module "nextcloud" {
  source = "./modules/bootc_vm"

  name      = "nextcloud"
  vmid      = 103
  cores     = 4
  memory    = 8192
  disk_size = 40
  channel   = "stable"
  tags      = ["nextcloud"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id

  data_disks = [
    { size = 20, datastore = "ceph-ssd-pool", mount = local.nextcloud_state_dir },
    { size = 200, datastore = "ceph-hdd-pool", mount = local.nextcloud_files_dir },
  ]

  # Nightly logical dumps on the HDD disk, so they don't share a disk with the database.
  pg_dumps = [{ container = "nextcloud-db", dest = "${local.nextcloud_files_dir}/pg-dumps", user = "nextcloud" }]

  node_name       = local.common.node_name
  datastore       = local.common.datastore
  install_disk_id = local.common.install_disk_id
  image           = local.common.image
  network         = local.common.network
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror
  user_keys       = local.common.user_keys

  files = concat(
    [{ path = "/etc/containers/systemd/nextcloud.network", content = file("${local.nextcloud_files}/nextcloud.network") }],
    [for name, image in local.nextcloud_images : {
      path    = "/etc/containers/systemd/${name}.container"
      content = templatefile("${local.nextcloud_files}/${name}.container.tftpl", merge(local.nextcloud_template_vars, { image = image }))
    }],
    [
      { path = "/etc/systemd/system/nextcloud-cron.service", content = file("${local.nextcloud_files}/nextcloud-cron.service") },
      { path = "/etc/systemd/system/nextcloud-cron.timer", content = file("${local.nextcloud_files}/nextcloud-cron.timer") },
      { path = "/etc/nextcloud/setup.json", content = jsonencode(local.nextcloud_setup) },
      { path = "/etc/nextcloud/nc-setup.py", content = file("${local.nextcloud_files}/nc-setup.py"), mode = "0755" },
      { path = "/etc/greenboot/check/required.d/50-nextcloud.sh", content = file("${local.nextcloud_files}/50-nextcloud.sh"), mode = "0755" },
    ],
  )

  run = [
    # www-data (33) owns the code and the user files; the Postgres entrypoint sets up its own.
    "install -d -o 33 -g 33 -m 0750 ${local.nextcloud_state_dir}/html ${local.nextcloud_files_dir}/data",
    "install -d -m 0700 ${local.nextcloud_state_dir}/postgres",
    "systemctl daemon-reload",
  ]

  secrets = [
    { item = "nextcloud/nextcloud_db_pass", command = "tr -d '[:space:]' | podman secret create --replace nextcloud-db-pass - >/dev/null" },
    { item = "nextcloud/nextcloud_admin_pass", command = "tr -d '[:space:]' | podman secret create --replace nextcloud-admin-pass - >/dev/null" },
    { item = "nextcloud/nextcloud_oidc_client_secret", command = "install -d -m 0700 /run/homelab-nextcloud && (umask 077 && cat > /run/homelab-nextcloud/oidc_client_secret)" },
  ]

  run_after_secrets = [
    "systemctl restart nextcloud-db.service nextcloud-redis.service nextcloud-collabora.service nextcloud-app.service",
    "python3 /etc/nextcloud/nc-setup.py",
    "systemctl enable --now nextcloud-cron.timer",
  ]
}
