# anamnesis: Anamnesis task tracker (tasks.<domain> through proxy01), database on pg01, blobs
# in Garage on garage-apps (s3.<domain>), login through Authentik (OIDC, provider in
# tofu/authentik_apps.tf). Stateless here: no data disk and no backup pool. Replaced the
# Debian LXC with the same VMID in Phase 4 (step 4), which ran the release binary; this runs
# the upstream image.
#
# The image comes from ghcr (pinned by digest) for 1.8.1; later releases may only reach
# code.<domain>'s registry, so a version bump re-checks where it's published.

locals {
  anamnesis_image = "ghcr.io/proegssilb/anamnesis@sha256:e1533520a6b5ea6aa479194eed71f922c336b2b6086fc344e7154d3ff9191c16" # 1.8.1
  anamnesis_files = "${path.module}/files/anamnesis"
}

module "anamnesis" {
  source = "./modules/bootc_vm"

  name      = "anamnesis"
  vmid      = 113
  cores     = 2
  memory    = 4096
  disk_size = 20
  channel   = "stable"
  tags      = ["anamnesis"]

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
      path = "/etc/containers/systemd/anamnesis.container"
      content = templatefile("${local.anamnesis_files}/anamnesis.container.tftpl", {
        image           = local.anamnesis_image
        domain          = var.domain
        bootstrap_admin = var.anamnesis_bootstrap_admin
      })
    },
    { path = "/etc/greenboot/check/required.d/50-anamnesis.sh", content = file("${local.anamnesis_files}/50-anamnesis.sh"), mode = "0755" },
  ]

  run = ["systemctl daemon-reload"]

  secrets = [
    {
      item    = "all/anamnesis_db_pass"
      command = "read -r p; printf 'postgres://anamnesis:%s@pg01.${var.zone}/anamnesis' \"$p\" | podman secret create --replace anamnesis-db-url - >/dev/null"
    },
    { item = "all/anamnesis_s3_access_key_id", command = "tr -d '[:space:]' | podman secret create --replace anamnesis-s3-key-id - >/dev/null" },
    { item = "all/anamnesis_s3_secret_access_key", command = "tr -d '[:space:]' | podman secret create --replace anamnesis-s3-secret - >/dev/null" },
    { item = "anamnesis/anamnesis_oidc_client_secret", command = "tr -d '[:space:]' | podman secret create --replace anamnesis-oidc-secret - >/dev/null" },
    { item = "anamnesis/anamnesis_session_secret", command = "tr -d '[:space:]' | podman secret create --replace anamnesis-session-secret - >/dev/null" },
  ]

  run_after_secrets = [
    "systemctl restart anamnesis.service",
    "for i in $(seq 60); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/healthz && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/healthz",
  ]
}
