# immich: Immich photos (photos.<domain> through proxy01), login through Authentik (OAuth,
# provider in tofu/authentik_apps.tf). Migrated in place from the old pets state in Phase 4 (step 7),
# after its database moved off pg01 (step 6). Two data disks, both carried over untouched:
#   scsi2, 700G HDD  /var/lib/immich     Immich's /data: uploads, thumbnails, encoded video,
#                                         its own DB backups, the ML model cache, nightly pg_dumps;
#   scsi3, 20G SSD   /var/lib/immich_db  PostgreSQL (Immich's image, pgvector), kept off the HDD.
# Server, machine learning, valkey and Postgres are Quadlets on a private network; only the
# server is published. Everything runs as the images' own users (root; postgres as 999).

locals {
  immich_data_dir = "/var/lib/immich"
  immich_db_dir   = "/var/lib/immich_db"
  immich_files    = "${path.module}/files/immich"
  # Quadlet name => image.
  immich_images = {
    "immich-server"           = "ghcr.io/immich-app/immich-server:v3.4.2"
    "immich-machine-learning" = "ghcr.io/immich-app/immich-machine-learning:v3.4.2"
    "immich-redis"            = "docker.io/valkey/valkey:9.2.1"
    # pgvector 0.8.0, as pg01 had when the database moved; DB_VECTOR_EXTENSION keeps Immich on it.
    "immich-database" = "ghcr.io/immich-app/postgres:17-vectorchord0.4.3-pgvector0.8.0@sha256:51f6abbfc720dde5cad9a39133d1c5247da8f073a449004da781c07b2cd9ee9c"
  }
  # immich-config.json without the OAuth client secret, which the push adds from Bitwarden.
  immich_config_base = {
    oauth = {
      enabled      = true
      issuerUrl    = "https://auth.${var.domain}/application/o/immich/"
      clientId     = "immich"
      scope        = "openid email profile"
      buttonText   = "Sign in with Authentik"
      autoRegister = true
    }
  }
}

module "immich" {
  source = "./modules/bootc_vm"

  name      = "immich"
  vmid      = 110
  cores     = 4
  memory    = 8192
  disk_size = 40
  channel   = "stable"
  tags      = ["immich"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id

  data_disks = [
    { size = 700, datastore = "ceph-hdd-pool", mount = local.immich_data_dir },
    { size = 20, datastore = "ceph-ssd-pool", mount = local.immich_db_dir },
  ]

  # Nightly logical dumps on the photo disk, so they don't share a disk with the database.
  # The image's superuser is the app user (Immich's own compose does the same).
  pg_dumps = [{ container = "immich-database", dest = "${local.immich_data_dir}/pg-dumps", user = "immich" }]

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
    [{ path = "/etc/containers/systemd/immich.network", content = file("${local.immich_files}/immich.network") }],
    [for name, image in local.immich_images : {
      path = "/etc/containers/systemd/${name}.container"
      content = templatefile("${local.immich_files}/${name}.container.tftpl", {
        image    = image
        data_dir = local.immich_data_dir
        db_dir   = local.immich_db_dir
      })
    }],
    [
      { path = "/etc/immich/config-base.json", content = jsonencode(local.immich_config_base) },
      { path = "/etc/greenboot/check/required.d/50-immich.sh", content = file("${local.immich_files}/50-immich.sh"), mode = "0755" },
    ],
  )

  run = ["systemctl daemon-reload"]

  secrets = [
    { item = "all/immich_db_pass", command = "tr -d '[:space:]' | podman secret create --replace immich-db-pass - >/dev/null" },
    {
      item    = "immich/immich_oauth_client_secret"
      command = "umask 077; python3 -c 'import json,sys; d=json.load(open(\"/etc/immich/config-base.json\")); d[\"oauth\"][\"clientSecret\"]=sys.stdin.read().strip(); json.dump(d, open(\"/etc/immich/immich-config.json.new\", \"w\"), indent=2)' && mv /etc/immich/immich-config.json.new /etc/immich/immich-config.json"
    },
  ]

  run_after_secrets = [
    "systemctl restart immich-database.service immich-redis.service immich-machine-learning.service immich-server.service",
    "for i in $(seq 300); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:2283/api/server/ping && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:2283/api/server/ping",
  ]
}
