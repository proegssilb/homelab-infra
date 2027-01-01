# pg01: the shared PostgreSQL for mealie, freshrss, anamnesis and homeassistant (immich,
# nextcloud, authentik and coderdb run their own). Migrated in place from the old platform state in
# Phase 4 (step 10): same VM and data disk, data moved by dump/restore into a fresh cluster in
# the official image. Clients reach it as pg01.<lab zone> (dns01), from the lab subnet only.
#   scsi2, 40G SSD  /var/lib/postgresql  PGDATA (data/) and the self-signed TLS pair (tls/).
# Roles and databases come from Bitwarden on every push (files/pg01/pg-setup.py), so a fresh
# bootstrap gets empty databases. Nightly pg_dumps go to the backup NAS over NFS.

locals {
  pg01_data_dir = "/var/lib/postgresql"
  pg01_dump_dir = "/var/lib/pg_backups"
  pg01_files    = "${path.module}/files/pg01"
  # Container, config, pg_hba, setup script and greenboot check shared with coderdb.
  pg_files   = "${path.module}/files/postgres"
  pg01_image = "docker.io/library/postgres:17.12"
  # App => setup (pg-setup.py); each app's DB password is Bitwarden all/<app>_db_pass.
  pg01_apps = {
    mealie        = { extensions = ["pg_trgm"] }
    freshrss      = {}
    anamnesis     = {}
    homeassistant = {}
  }
}

module "pg01" {
  source = "./modules/bootc_vm"

  name      = "pg01"
  vmid      = 221
  cores     = 4
  memory    = 8192
  disk_size = 20
  channel   = "stable"
  tags      = ["postgres"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id

  data_disks = [
    { size = 40, datastore = "ceph-ssd-pool", mount = local.pg01_data_dir },
  ]

  pg_dumps = [{ container = "postgres", dest = local.pg01_dump_dir, user = "postgres" }]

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
    { path = "/etc/containers/systemd/postgres.container", content = templatefile("${local.pg_files}/postgres.container.tftpl", { image = local.pg01_image, data_dir = local.pg01_data_dir, conf_dir = "/etc/pg01", description = "the shared PostgreSQL for mealie, freshrss, anamnesis and homeassistant" }) },
    { path = "/etc/pg01/postgresql.conf", content = templatefile("${local.pg_files}/postgresql.conf.tftpl", { max_connections = 200, shared_buffers = "2GB", effective_cache_size = "6GB", maintenance_work_mem = "512MB" }) },
    { path = "/etc/pg01/pg_hba.conf", content = templatefile("${local.pg_files}/pg_hba.conf.tftpl", { clients = [{ database = "all", user = "all", address = var.network.subnet }] }) },
    { path = "/etc/pg01/pg_ident.conf", content = "# No ident maps (tofu/pg01.tf).\n" },
    { path = "/etc/pg01/setup.json", content = jsonencode({ apps = local.pg01_apps, secrets_dir = "/run/homelab-pg01" }) },
    { path = "/etc/pg01/pg-setup.py", content = file("${local.pg_files}/pg-setup.py"), mode = "0755" },
    { path = "/etc/systemd/system/var-lib-pg_backups.mount", content = templatefile("${local.pg01_files}/var-lib-pg_backups.mount.tftpl", var.pg01_backup_nfs) },
    # Without the share, a dump must fail (PostgresBackupStale), never land on the OS disk.
    { path = "/etc/systemd/system/homelab-pg-dump@postgres.service.d/mount.conf", content = "[Unit]\nRequiresMountsFor=${local.pg01_dump_dir}\n" },
    { path = "/etc/greenboot/check/required.d/50-postgres.sh", content = file("${local.pg_files}/50-postgres.sh"), mode = "0755" },
  ]

  run = [
    # PGDATA and the TLS pair belong to the image's postgres user (999). The self-signed pair is
    # made once (clients use sslmode=prefer: encrypted, not verified, as on the Debian VM).
    "install -d -m 0700 -o 999 -g 999 ${local.pg01_data_dir}/data ${local.pg01_data_dir}/tls",
    "test -s ${local.pg01_data_dir}/tls/server.key || (openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj /CN=pg01.${var.zone} -keyout ${local.pg01_data_dir}/tls/server.key -out ${local.pg01_data_dir}/tls/server.crt 2>/dev/null && chown 999:999 ${local.pg01_data_dir}/tls/server.key ${local.pg01_data_dir}/tls/server.crt && chmod 0600 ${local.pg01_data_dir}/tls/server.key)",
    # (The dump share's mount point is made by systemd; never chmod it: that would hit the share.)
    "systemctl daemon-reload",
    # A NAS outage must not fail the push; the dumps report it (PostgresBackupStale).
    "systemctl enable var-lib-pg_backups.mount && (systemctl start var-lib-pg_backups.mount || echo 'warning: dump share not mounted')",
  ]

  secrets = [for app, _ in local.pg01_apps : {
    item    = "all/${app}_db_pass"
    command = "install -d -m 0700 /run/homelab-pg01 && (umask 077 && cat > /run/homelab-pg01/${app})"
  }]

  run_after_secrets = [
    "systemctl restart postgres.service",
    "python3 /etc/pg01/pg-setup.py",
  ]
}
