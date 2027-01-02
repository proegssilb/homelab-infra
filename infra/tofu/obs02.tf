# obs02: Loki (every host's Alloy pushes here), plus the syslog intake for hosts that
# can't run Alloy: the Proxmox nodes' rsyslog and the UniFi gateway (Alloy listeners on
# 1514), and UniFi netconsole (rsyslog relay on UDP 1515). Grafana on obs03 reads it.
# Migrated in place from the old platform state in Phase 3: same VM, same data disk (chunks,
# index, WAL), fresh bootc OS disk (scripts/reinstall-os.py --migrate), then imported.

locals {
  loki_image     = "docker.io/grafana/loki:3.7.11" # same version as the Debian package
  loki_data_dir  = "/var/lib/loki"
  loki_retention = "720h"
  loki_files     = "${path.module}/files/loki"
  # Built by .forgejo/workflows/app-images.yml from images/apps/rsyslog (Debian's rsyslog).
  rsyslog_relay_image = "${local.registry}/minifig/rsyslog:7ef4bfcadff5@sha256:a4851080f62fa9a412240b7334553cc3f360b759865d66530727131f5036175e"
}

module "obs02" {
  source = "./modules/bootc_vm"

  name          = "obs02"
  vmid          = 211
  cores         = 4
  memory        = 4096
  disk_size     = 20
  channel       = "stable"
  update_window = "*-*-* 08:30" # the obs stack never reboots together (obs01 08:15, obs03 08:45)
  tags          = ["obs_loki"]
  pool_id       = proxmox_virtual_environment_pool.ha_prod.pool_id

  # The Debian package ran Loki as UID 104; the image runs it as 10001.
  data_disks = [
    { size = 80, datastore = "ceph-hdd-pool", mount = local.loki_data_dir, chown = "10001:10001" },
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
      path    = "/etc/containers/systemd/loki.container"
      content = templatefile("${local.loki_files}/loki.container.tftpl", { image = local.loki_image, data_dir = local.loki_data_dir })
    },
    {
      path    = "/etc/loki/config.yml"
      content = templatefile("${local.loki_files}/config.yml.tftpl", { data_dir = local.loki_data_dir, retention = local.loki_retention })
    },
    # Alloy loads every *.alloy file in /etc/alloy. The image's /etc/sysconfig/alloy
    # says so, but only from the image that added it on; pushing the same file makes
    # the listeners independent of which image the channel has.
    { path = "/etc/sysconfig/alloy", source = "${path.module}/../../images/bootc-base/rootfs/etc/sysconfig/alloy" },
    { path = "/etc/alloy/syslog.alloy", source = "${local.loki_files}/syslog.alloy" },
    {
      path    = "/etc/containers/systemd/rsyslog-relay.container"
      content = templatefile("${local.loki_files}/rsyslog-relay.container.tftpl", { image = local.rsyslog_relay_image })
    },
    { path = "/etc/rsyslog-relay.conf", source = "${local.loki_files}/rsyslog-relay.conf" },
    { path = "/etc/greenboot/check/required.d/50-loki.sh", source = "${local.loki_files}/50-loki.sh", mode = "0755" },
  ]

  # Every push restarts all three, picking up config changes.
  run = [
    "systemctl restart loki.service alloy.service rsyslog-relay.service",
  ]
}
