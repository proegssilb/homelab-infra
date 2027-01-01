# forgejo: the lab's git forge (code.<domain> through proxy01): the repos and their only push
# target, the container registry and generic packages (bootc-base, its install disks, the app
# images), and Forgejo Actions (runner01.tf). Migrated in place from the old pets state in Phase 5 (step 5):
# same VM, same data disk, same images, so nothing was converted:
#   scsi2, 100G HDD  /var/lib/forgejo  data/ (Forgejo's /data: repos, LFS, packages, SSH host
#                                      keys, app.ini; uid 1000) and postgres/ (PGDATA, uid 70).
# Its images are public (codeberg.org, docker.io), never this registry's own: a fresh Forgejo
# must start before code.<domain> serves anything. While it's down, VMs keep running their
# current image and just can't update; blade02 keeps the newest install disks for DR.

locals {
  forgejo_data_dir = "/var/lib/forgejo"
  forgejo_files    = "${path.module}/files/forgejo"
  # Bump deliberately: Forgejo migrates its schema on start (dump first:
  # systemctl start homelab-pg-dump@forgejo-db). Postgres stays on 16 until a planned
  # dump/restore upgrade.
  forgejo_image    = "codeberg.org/forgejo/forgejo:17.0.5@sha256:cc87192575a363d76959d00d45a59d6412e965b48f06d43dca326fbbfaa0a8c5"
  forgejo_db_image = "docker.io/library/postgres:16.16-alpine@sha256:f377d590e5474681d4d7838635031a2b50647923b7abfa803ce9b5ff35d5c663"
}

module "forgejo" {
  source = "./modules/bootc_vm"

  name      = "forgejo"
  vmid      = 106
  cores     = 4
  memory    = 8192
  disk_size = 50 # the Debian VM's; Proxmox never shrinks
  channel   = "stable"
  tags      = ["forgejo"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id
  firewall  = true

  data_disks = [
    { size = 100, datastore = "ceph-hdd-pool", mount = local.forgejo_data_dir },
  ]

  # Nightly logical dumps onto the data disk (carried off-host by vzdump with it).
  pg_dumps = [{ container = "forgejo-db", dest = "${local.forgejo_data_dir}/pg_dumps", user = "forgejo" }]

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
    { path = "/etc/containers/systemd/forgejo.network", content = file("${local.forgejo_files}/forgejo.network") },
    { path = "/etc/containers/systemd/forgejo-db.container", content = templatefile("${local.forgejo_files}/forgejo-db.container.tftpl", { image = local.forgejo_db_image, data_dir = local.forgejo_data_dir }) },
    { path = "/etc/containers/systemd/forgejo-app.container", content = templatefile("${local.forgejo_files}/forgejo-app.container.tftpl", { image = local.forgejo_image, data_dir = local.forgejo_data_dir, domain = "code.${var.domain}" }) },
    {
      path = "/etc/forgejo/setup.json"
      content = jsonencode({
        oidc_client_id     = "forgejo" # Authentik provider (tofu/authentik_apps.tf)
        oidc_discovery_url = "https://auth.${var.domain}/application/o/forgejo/.well-known/openid-configuration"
        scopes             = "profile email"
        runner_name        = "runner01"
        # Whose repos the runner takes jobs from. A job is root on runner01, and anyone who can
        # log in can put a workflow in a repo of their own, where no approval is needed.
        runner_owner = "minifig"
      })
    },
    { path = "/etc/forgejo/forgejo-setup.py", content = file("${local.forgejo_files}/forgejo-setup.py"), mode = "0755" },
    # Without the data disk, a dump must fail (PostgresBackupStale), never land on the OS disk.
    { path = "/etc/systemd/system/homelab-pg-dump@forgejo-db.service.d/mount.conf", content = "[Unit]\nRequiresMountsFor=${local.forgejo_data_dir}\n" },
    { path = "/etc/greenboot/check/required.d/50-forgejo.sh", content = file("${local.forgejo_files}/50-forgejo.sh"), mode = "0755" },
  ]

  run = [
    "systemctl daemon-reload",
  ]

  secrets = [
    { item = "forgejo/forgejo_db_pass", command = "tr -d '[:space:]' | podman secret create --replace forgejo-db-pass - >/dev/null" },
    { item = "forgejo/forgejo_secret_key", command = "tr -d '[:space:]' | podman secret create --replace forgejo-secret-key - >/dev/null" },
    { item = "forgejo/forgejo_internal_token", command = "tr -d '[:space:]' | podman secret create --replace forgejo-internal-token - >/dev/null" },
    { item = "forgejo/forgejo_lfs_jwt_secret", command = "tr -d '[:space:]' | podman secret create --replace forgejo-lfs-jwt-secret - >/dev/null" },
    { item = "forgejo/forgejo_oidc_client_secret", command = "install -d -m 0700 /run/homelab-forgejo && (umask 077 && tr -d '[:space:]' > /run/homelab-forgejo/oidc_client_secret)" },
    { item = "all/forgejo_runner_secret", command = "install -d -m 0700 /run/homelab-forgejo && (umask 077 && tr -d '[:space:]' > /run/homelab-forgejo/runner_secret)" },
  ]

  run_after_secrets = [
    "systemctl restart forgejo-db.service forgejo-app.service",
    "python3 /etc/forgejo/forgejo-setup.py",
  ]
}

# In: web and git-over-SSH from proxy01 only (plus admin SSH and the scrape, from the module):
# everyone, runner01 and Coder included, comes through code.<domain>.
# Out: open (push mirrors, webhooks, Authentik through proxy01).
module "forgejo_firewall" {
  source = "./modules/vm_firewall"

  node_name           = local.common.node_name
  vm_id               = module.forgejo.vmid
  ip                  = module.forgejo.ip
  admin_sources       = var.admin_sources
  scrape_source       = module.obs01.ip
  tailnet_ssh_sources = local.tailnet_ssh_from

  rules = [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "3000,2222", source = module.proxy["proxy01"].ip, comment = "Forgejo web and git over SSH from the reverse proxy (code.<domain>)" },
  ]

  # After the first push: the push comes in on SSH before any rule exists.
  depends_on = [module.forgejo]
}
