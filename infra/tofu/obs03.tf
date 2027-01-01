# obs03: Grafana (grafana.<domain> through proxy01), reading Prometheus on obs01 and
# Loki on obs02. Migrated in place from the old platform state in Phase 3: same VM, same data
# disk (database, plugins), fresh bootc OS disk (scripts/reinstall-os.py --migrate),
# then imported here.

locals {
  grafana_image    = "docker.io/grafana/grafana:13.0.1" # same version as the Debian package
  grafana_data_dir = "/var/lib/grafana"
  grafana_files    = "${path.module}/files/grafana"
  # Fetched from grafana.com on the push (pinned revisions), as the Ansible role did. A
  # dashboard that needs patching lives in files/grafana/dashboards instead, e.g.
  # node-exporter-full.json (grafana.com 1860 r46; root-filesystem panels also match /sysroot,
  # where bootc VMs report their OS disk: "/" is composefs, which node_exporter skips).
  grafana_downloads = {
    "blackbox-exporter" = { id = 14928, revision = 6 }
  }
}

module "obs03" {
  source = "./modules/bootc_vm"

  name          = "obs03"
  vmid          = 212
  cores         = 2
  memory        = 2048
  disk_size     = 20
  channel       = "stable"
  update_window = "*-*-* 08:45" # the obs stack never reboots together (obs01 08:15, obs02 08:30)
  tags          = ["obs_grafana"]
  pool_id       = proxmox_virtual_environment_pool.ha_prod.pool_id

  # The Debian package ran Grafana as UID 104; the image runs it as 472.
  data_disks = [
    { size = 20, datastore = "ceph-ssd-pool", mount = local.grafana_data_dir, chown = "472:472" },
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

  files = concat(
    [
      {
        path    = "/etc/containers/systemd/grafana.container"
        content = templatefile("${local.grafana_files}/grafana.container.tftpl", { image = local.grafana_image, data_dir = local.grafana_data_dir })
      },
      {
        path = "/etc/grafana/grafana.ini"
        content = templatefile("${local.grafana_files}/grafana.ini.tftpl", {
          domain  = "grafana.${var.domain}"
          plugins = "grafana-piechart-panel,grafana-clock-panel"
        })
      },
      {
        path = "/etc/grafana/provisioning/datasources/obs.yml"
        content = templatefile("${local.grafana_files}/datasources.yml.tftpl", {
          prometheus_url = "http://obs01.${local.zone}:9090"
          loki_url       = "http://obs02.${local.zone}:3100"
        })
      },
      { path = "/etc/grafana/provisioning/dashboards/default.yml", content = file("${local.grafana_files}/dashboards.yml") },
      { path = "/etc/greenboot/check/required.d/50-grafana.sh", content = file("${local.grafana_files}/50-grafana.sh"), mode = "0755" },
    ],
    [for f in fileset("${local.grafana_files}/dashboards", "*.json") : {
      path   = "/etc/grafana/dashboards/${f}"
      source = "${local.grafana_files}/dashboards/${f}"
    }],
  )

  run = concat(
    # Grafana logs errors for provisioning folders that don't exist.
    ["install -d -m 0755 /etc/grafana/provisioning/plugins /etc/grafana/provisioning/alerting /etc/grafana/provisioning/access-control"],
    # The downloaded copy of node-exporter-full (until 2026-12-09) has the same dashboard UID
    # as the one in files/grafana/dashboards.
    ["rm -f /etc/grafana/dashboards/node-exporter-full-r*.json"],
    # Downloaded dashboards: fetched once per pinned revision. A grafana.com outage only
    # leaves that dashboard missing until the next push; it never fails the push.
    [for name, d in local.grafana_downloads : join(" ", [
      "f=/etc/grafana/dashboards/${name}-r${d.revision}.json;",
      "test -s $f || { rm -f /etc/grafana/dashboards/${name}-r*.json;",
      "curl -fsSL --retry 3 -o $f.tmp https://grafana.com/api/dashboards/${d.id}/revisions/${d.revision}/download",
      "&& sed -i 's/\\$${DS_PROMETHEUS}/Prometheus/g' $f.tmp && mv $f.tmp $f; } || echo '${name}: download failed; the next push retries'",
    ])],
    ["systemctl daemon-reload"],
  )

  secrets = [{
    item    = "obs_grafana/grafana_admin_password"
    command = "python3 -c 'import sys; sys.stdout.write(sys.stdin.read().rstrip(\"\\n\"))' | podman secret create --replace grafana-admin-password - >/dev/null"
  }]

  # Every push restarts Grafana here, after the secret exists (config changes included).
  run_after_secrets = ["systemctl restart grafana.service"]
}
