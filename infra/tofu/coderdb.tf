# coderdb: Coder's own PostgreSQL, apart from pg01 so the exposed Coder server (coder.tf) has no
# path to the other apps' databases. Migrated in place from the old pets state in Phase 5 (step 1): same VM
# and data disk, data moved by dump/restore into a fresh cluster in the official image, as pg01.
#   scsi2, 20G SSD  /var/lib/postgresql  PGDATA (data/), the TLS pair (tls/), nightly dumps (pg_dumps/).
# The dumps stay on the data disk: the VM is in a backup pool, so vzdump carries them off-host.
# Only Coder reaches 5432: pg_hba names its /32, and so does the VM firewall below.

locals {
  coderdb_data_dir = "/var/lib/postgresql"
  coderdb_image    = "docker.io/library/postgres:17.12"
  coderdb_apps     = { coder = {} } # role and database; password: Bitwarden all/coder_db_password
}

module "coderdb" {
  source = "./modules/bootc_vm"

  name      = "coderdb"
  vmid      = 120
  cores     = 2
  memory    = 4096
  disk_size = 20
  channel   = "stable"
  tags      = ["postgres"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id
  firewall  = true

  data_disks = [
    { size = 20, datastore = "ceph-ssd-pool", mount = local.coderdb_data_dir },
  ]

  pg_dumps = [{ container = "postgres", dest = "${local.coderdb_data_dir}/pg_dumps", user = "postgres" }]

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
    { path = "/etc/containers/systemd/postgres.container", content = templatefile("${local.pg_files}/postgres.container.tftpl", { image = local.coderdb_image, data_dir = local.coderdb_data_dir, conf_dir = "/etc/coderdb", description = "Coder's PostgreSQL" }) },
    # Sized for the 4 GiB VM (pg01's values assume 8 GiB), as the Ansible group vars had it.
    { path = "/etc/coderdb/postgresql.conf", content = templatefile("${local.pg_files}/postgresql.conf.tftpl", { max_connections = 100, shared_buffers = "1GB", effective_cache_size = "3GB", maintenance_work_mem = "256MB" }) },
    { path = "/etc/coderdb/pg_hba.conf", content = templatefile("${local.pg_files}/pg_hba.conf.tftpl", { clients = [{ database = "coder", user = "coder", address = "${module.coder.ip}/32" }] }) },
    { path = "/etc/coderdb/pg_ident.conf", content = "# No ident maps (tofu/coderdb.tf).\n" },
    { path = "/etc/coderdb/setup.json", content = jsonencode({ apps = local.coderdb_apps, secrets_dir = "/run/homelab-coderdb" }) },
    { path = "/etc/coderdb/pg-setup.py", content = file("${local.pg_files}/pg-setup.py"), mode = "0755" },
    { path = "/etc/greenboot/check/required.d/50-postgres.sh", content = file("${local.pg_files}/50-postgres.sh"), mode = "0755" },
    # Without the data disk, a dump must fail (PostgresBackupStale), never land on the OS disk.
    { path = "/etc/systemd/system/homelab-pg-dump@postgres.service.d/mount.conf", content = "[Unit]\nRequiresMountsFor=${local.coderdb_data_dir}\n" },
  ]

  run = [
    # PGDATA, the TLS pair and the dumps belong to the image's postgres user (999). The
    # self-signed pair is made once; Coder connects with sslmode=require (encrypted, not verified).
    "install -d -m 0700 -o 999 -g 999 ${local.coderdb_data_dir}/data ${local.coderdb_data_dir}/tls",
    "test -s ${local.coderdb_data_dir}/tls/server.key || (openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj /CN=coderdb.${var.zone} -keyout ${local.coderdb_data_dir}/tls/server.key -out ${local.coderdb_data_dir}/tls/server.crt 2>/dev/null && chown 999:999 ${local.coderdb_data_dir}/tls/server.key ${local.coderdb_data_dir}/tls/server.crt && chmod 0600 ${local.coderdb_data_dir}/tls/server.key)",
    "systemctl daemon-reload",
  ]

  secrets = [{
    item    = "all/coder_db_password"
    command = "install -d -m 0700 /run/homelab-coderdb && (umask 077 && cat > /run/homelab-coderdb/coder)"
  }]

  run_after_secrets = [
    "systemctl restart postgres.service",
    "python3 /etc/coderdb/pg-setup.py",
  ]
}

# In: PostgreSQL from the Coder server only (plus admin SSH and the scrape, from the module).
# Out: open; the point of this fence is that Coder reaches nothing here but 5432.
module "coderdb_firewall" {
  source = "./modules/vm_firewall"

  node_name           = local.common.node_name
  vm_id               = module.coderdb.vmid
  ip                  = module.coderdb.ip
  admin_sources       = var.admin_sources
  scrape_source       = module.obs01.ip
  tailnet_ssh_sources = local.tailnet_ssh_from

  rules = [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "5432", source = module.coder.ip, comment = "PostgreSQL from the Coder server" },
  ]

  # After the first push: the push comes in on SSH before any rule exists.
  depends_on = [module.coderdb]
}
