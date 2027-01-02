# authentik: Authentik (auth.<domain> through proxy01), the lab's identity provider, with its own
# Postgres. Apps, providers and policies are Tofu's (tofu/authentik_apps.tf, through
# auth.<domain>); groups and users are made by hand. Migrated in place from the old platform state in
# Phase 3: same VM, same data disk (Postgres data, media), fresh bootc OS disk
# (scripts/reinstall-os.py --migrate), then imported.

locals {
  authentik_files    = "${path.module}/files/authentik"
  authentik_data_dir = "/var/lib/authentik"
  authentik_image    = "ghcr.io/goauthentik/server:2026.8.7@sha256:1675a017c46ba7f4f15333aeafeeb64538c581673bcbcd36af872cdf7de4e7f7"
  # The minor version the Debian VM's floating 16-alpine tag had pulled.
  authentik_postgres_image = "docker.io/library/postgres:16.16-alpine"
  strip_newline            = "python3 -c 'import sys; sys.stdout.write(sys.stdin.read().rstrip(\"\\n\"))'"
}

module "authentik" {
  source = "./modules/bootc_vm"

  name          = "authentik"
  vmid          = 220
  cores         = 2
  memory        = 4096
  disk_size     = 20
  channel       = "stable"
  update_window = "*-*-* 09:00"
  tags          = ["auth_app"]
  pool_id       = proxmox_virtual_environment_pool.ha_prod.pool_id

  # Postgres data (owned by 70) and Authentik's data/templates/certs (owned by 1000), as the
  # Debian VM left them: each container runs as the owner of its directory, so no chown.
  data_disks = [
    { size = 20, datastore = "ceph-ssd-pool", mount = local.authentik_data_dir },
  ]

  # Nightly logical dumps beside the database; the VM is in a backup pool, so vzdump carries
  # them off-host (coderdb's pattern). The image's superuser is the app user.
  pg_dumps = [{ container = "authentik-postgres", dest = "${local.authentik_data_dir}/pg_dumps", user = "authentik" }]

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
    { path = "/etc/containers/systemd/authentik.network", source = "${local.authentik_files}/authentik.network" },
    {
      path = "/etc/containers/systemd/authentik-postgres.container"
      content = templatefile("${local.authentik_files}/authentik-postgres.container.tftpl", {
        image = local.authentik_postgres_image, data_dir = local.authentik_data_dir
      })
    },
    {
      path = "/etc/containers/systemd/authentik-server.container"
      content = templatefile("${local.authentik_files}/authentik.container.tftpl", {
        role    = "server", image = local.authentik_image, data_dir = local.authentik_data_dir
        publish = ["9000:9000", "9443:9443"] # proxy01's auth.<domain> upstream is :9000
        volumes = [
          "${local.authentik_data_dir}/data:/data",
          "${local.authentik_data_dir}/custom-templates:/templates",
        ]
      })
    },
    {
      path = "/etc/containers/systemd/authentik-worker.container"
      content = templatefile("${local.authentik_files}/authentik.container.tftpl", {
        role    = "worker", image = local.authentik_image, data_dir = local.authentik_data_dir
        publish = []
        volumes = [
          "${local.authentik_data_dir}/data:/data",
          "${local.authentik_data_dir}/certs:/certs",
          "${local.authentik_data_dir}/custom-templates:/templates",
        ]
      })
    },
    { path = "/etc/homelab/authentik/bootstrap-token.py", source = "${local.authentik_files}/bootstrap-token.py" },
    { path = "/etc/greenboot/check/required.d/50-authentik.sh", source = "${local.authentik_files}/50-authentik.sh", mode = "0755" },
  ]

  # A fresh disk gets the layout the containers expect (an existing one already has it).
  run = [
    "install -d -m 0700 -o 70 -g 70 ${local.authentik_data_dir}/postgres",
    "install -d -m 0750 -o 1000 -g 1000 ${local.authentik_data_dir}/data ${local.authentik_data_dir}/data/media ${local.authentik_data_dir}/custom-templates ${local.authentik_data_dir}/certs",
    "install -d -m 0700 /etc/authentik-secrets",
  ]

  secrets = [
    { item = "authentik/authentik_pg_pass", command = "${local.strip_newline} | podman secret create --replace authentik-pg-pass - >/dev/null" },
    { item = "authentik/authentik_secret_key", command = "${local.strip_newline} | podman secret create --replace authentik-secret-key - >/dev/null" },
    { item = "env/AUTHENTIK_TOKEN", command = "${local.strip_newline} | install -m 0600 /dev/stdin /etc/authentik-secrets/bootstrap-token" },
  ]

  # Every push restarts the stack (Postgres first, the units wait for health), waits for the
  # server, then makes sure Tofu's API token exists (the token only travels through the pipe).
  run_after_secrets = [
    "systemctl restart authentik-postgres.service",
    "systemctl restart authentik-server.service authentik-worker.service",
    "for i in $(seq 120); do curl -sf -o /dev/null http://127.0.0.1:9000/-/health/ready/ && break; sleep 5; done; curl -sf -o /dev/null http://127.0.0.1:9000/-/health/ready/",
    "python3 -c 'import sys; print(\"KEY = \" + repr(open(\"/etc/authentik-secrets/bootstrap-token\").read().strip())); print(open(\"/etc/homelab/authentik/bootstrap-token.py\").read())' | podman exec -i authentik-server ak shell",
  ]
}
