# actual: Actual Budget (budget.<domain> through proxy01), login through Authentik (OIDC,
# provider in tofu/authentik_apps.tf). Its budget files live on the data disk, which
# moved over unchanged when the VM migrated in place from the old pets state in Phase 4 (step 2):
# the Ansible role kept them in data/ on a whole-disk ext4, so the container still mounts
# that subdirectory. The image runs as root; the files are root's.

locals {
  actual_image    = "docker.io/actualbudget/actual-server:26.12.0"
  actual_data_dir = "/var/lib/actual"
  actual_files    = "${path.module}/files/actual"
}

module "actual" {
  source = "./modules/bootc_vm"

  name      = "actual"
  vmid      = 107
  cores     = 1
  memory    = 1024
  disk_size = 20
  channel   = "stable"
  tags      = ["actual"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id

  data_disks = [
    { size = 10, datastore = "ceph-ssd-pool", mount = local.actual_data_dir },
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
      path = "/etc/containers/systemd/actual.container"
      content = templatefile("${local.actual_files}/actual.container.tftpl", {
        image    = local.actual_image
        data_dir = local.actual_data_dir
        domain   = var.domain
      })
    },
    { path = "/etc/greenboot/check/required.d/50-actual.sh", content = file("${local.actual_files}/50-actual.sh"), mode = "0755" },
  ]

  run = [
    "systemctl daemon-reload",
    "install -d -m 0750 ${local.actual_data_dir}/data",
  ]

  secrets = [
    { item = "actual/actual_budget_oidc_client_secret", command = "tr -d '[:space:]' | podman secret create --replace actual-oidc-secret - >/dev/null" },
  ]

  run_after_secrets = [
    "systemctl restart actual.service",
    "for i in $(seq 60); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:5006/health && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:5006/health",
  ]
}
