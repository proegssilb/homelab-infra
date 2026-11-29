# obs01: Prometheus (scrapes everything, receives Proxmox's OTLP push), Alertmanager (fires to
# Discord), and the exporters only it uses: blackbox (proxy01's vhosts), snmp (the UPS network
# cards), graphite (TrueNAS) and unpoller (the UniFi controller). Grafana on obs03 reads it.
# Migrated in place from tofu/platform in Phase 3: same VM, same data disk (the TSDB), fresh
# bootc OS disk (scripts/reinstall-os.py --migrate), then imported.

locals {
  prom_files    = "${path.module}/files/prometheus"
  prom_data_dir = "/var/lib/prometheus"
  # Same versions as the binaries the Ansible roles installed.
  prom_images = {
    prometheus   = "quay.io/prometheus/prometheus:v3.16.0"
    alertmanager = "quay.io/prometheus/alertmanager:v0.34.2"
    blackbox     = "quay.io/prometheus/blackbox-exporter:v0.29.1"
    snmp         = "quay.io/prometheus/snmp-exporter:v0.31.0"
    graphite     = "quay.io/prometheus/graphite-exporter:v0.17.0"
    unpoller     = "ghcr.io/unpoller/unpoller:v2.39.0"
  }

  # Scrape inputs the Ansible role took from the inventory: hosts.yml is plain YAML; the
  # vhosts are proxy.tf's (local.proxy_vhosts, placeholders filled in).
  ansible_inventory = "${path.module}/../../ansible/inventory"
  static_inventory  = yamldecode(file("${local.ansible_inventory}/hosts.yml")).all.children
  prometheus_config = templatefile("${local.prom_files}/prometheus.yml.tftpl", {
    domain         = var.domain
    hypervisors    = sort(keys(local.static_inventory.hypervisors.hosts))
    bootstrap      = sort(keys(local.static_inventory.bootstrap.hosts))
    ceph_mgr_hosts = ["pxmx01", "pxmx03"] # nodes running a Ceph mgr (Prometheus module on 9283)
    coder_target   = "coder.${var.domain}:2112"
    nut_targets    = [{ name = "ups-pxmx01", address = "upsmon01.${local.zone}:9199", ups = "ups" }]
    vhosts = [for v in local.proxy_vhosts : {
      name        = v.name
      server_name = v.server_name
      module      = try(v.probe_module, "http_2xx")
    }]
  })
  # UPS cards (job ups): names are public, in the order of the Bitwarden list
  # obs_prometheus/prometheus_ups_targets/<index>/{address,module}.
  ups_names = ["ups240", "ups-a5313e"]

  # Value on stdin without its trailing newline.
  strip = "python3 -c 'import sys; sys.stdout.write(sys.stdin.read().rstrip(\"\\n\"))'"

  # The configs are checked with the images' own tools before anything restarts: a config they
  # reject fails the push (and the apply) while the running services keep the old one.
  check = "podman run --rm --network none --security-opt label=disable"
}

module "obs01" {
  source = "../modules/bootc_vm"

  name          = "obs01"
  vmid          = 210
  cores         = 4
  memory        = 4096
  disk_size     = 20
  channel       = "stable"
  update_window = "*-*-* 04:15" # the obs stack never reboots together (obs02 04:30, obs03 04:45)
  tags          = ["obs_prometheus"]
  pool_id       = proxmox_virtual_environment_pool.ha_prod.pool_id

  # The TSDB. The old binary ran as UID 103; the image runs as nobody.
  data_disks = [
    { size = 60, datastore = "ceph-ssd-pool", mount = local.prom_data_dir, chown = "65534:65534" },
  ]

  node_name       = local.common.node_name
  datastore       = local.common.datastore
  install_disk_id = local.common.install_disk_id
  image           = local.common.image
  network         = local.common.network
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror

  files = concat(
    [
      # Prometheus
      {
        path = "/etc/containers/systemd/prometheus.container"
        content = templatefile("${local.prom_files}/prometheus.container.tftpl", {
          image = local.prom_images.prometheus, data_dir = local.prom_data_dir, retention = "30d"
        })
      },
      { path = "/etc/prometheus/prometheus.yml", content = local.prometheus_config },
      # Proxmox service discovery (host timer) and the UPS targets builder.
      {
        path = "/etc/homelab/prometheus/proxmox-sd.py"
        content = templatefile("${local.prom_files}/proxmox-sd.py.tftpl", {
          proxmox_url = "https://pxmx01.${var.domain}:8006"
          token_id    = "prometheus@pve!prom-token"
          domain      = var.domain
          zone        = local.zone
        })
      },
      { path = "/etc/systemd/system/prometheus-proxmox-sd.service", source = "${local.prom_files}/prometheus-proxmox-sd.service" },
      { path = "/etc/systemd/system/prometheus-proxmox-sd.timer", source = "${local.prom_files}/prometheus-proxmox-sd.timer" },
      { path = "/etc/homelab/prometheus/ups-targets.py", source = "${local.prom_files}/ups-targets.py" },
      { path = "/etc/homelab/prometheus/ups-names.json", content = jsonencode(local.ups_names) },
      # Alertmanager
      {
        path = "/etc/containers/systemd/alertmanager.container"
        content = templatefile("${local.prom_files}/exporter.container.tftpl", {
          name    = "alertmanager", description = "Alertmanager", image = local.prom_images.alertmanager
          exec    = "--config.file=/etc/alertmanager/alertmanager.yml --storage.path=/alertmanager --web.listen-address=0.0.0.0:9093"
          volumes = ["/var/lib/alertmanager:/alertmanager:Z", "/etc/alertmanager:/etc/alertmanager:ro,Z"]
          secrets = []
        })
      },
      { path = "/etc/alertmanager/alertmanager.yml", source = "${local.prom_files}/alertmanager.yml" },
      # Blackbox (probes proxy01's vhosts; only Prometheus here talks to it)
      {
        path = "/etc/containers/systemd/blackbox-exporter.container"
        content = templatefile("${local.prom_files}/exporter.container.tftpl", {
          name    = "blackbox-exporter", description = "Blackbox exporter", image = local.prom_images.blackbox
          exec    = "--config.file=/etc/blackbox_exporter/blackbox.yml --web.listen-address=127.0.0.1:9115"
          volumes = ["/etc/blackbox_exporter/blackbox.yml:/etc/blackbox_exporter/blackbox.yml:ro,Z"]
          secrets = []
        })
      },
      { path = "/etc/blackbox_exporter/blackbox.yml", source = "${local.prom_files}/blackbox.yml" },
      # SNMP (the UPS cards; the image's stock snmp.yml has the modules)
      {
        path = "/etc/containers/systemd/snmp-exporter.container"
        content = templatefile("${local.prom_files}/exporter.container.tftpl", {
          name    = "snmp-exporter", description = "SNMP exporter", image = local.prom_images.snmp
          exec    = "--config.file=/etc/snmp_exporter/snmp.yml --config.file=/etc/snmp_exporter/ups_auth.yml --config.expand-environment-variables --web.listen-address=127.0.0.1:9116"
          volumes = ["/etc/snmp_exporter/ups_auth.yml:/etc/snmp_exporter/ups_auth.yml:ro,Z"]
          secrets = [
            "snmp-ups-auth-password,type=env,target=SNMP_UPS_AUTH_PASSWORD",
            "snmp-ups-priv-password,type=env,target=SNMP_UPS_PRIV_PASSWORD",
          ]
        })
      },
      { path = "/etc/snmp_exporter/ups_auth.yml", source = "${local.prom_files}/ups_auth.yml" },
      # Graphite (TrueNAS, via graphite.<domain> on proxy01)
      {
        path = "/etc/containers/systemd/graphite-exporter.container"
        content = templatefile("${local.prom_files}/exporter.container.tftpl", {
          name    = "graphite-exporter", description = "Graphite exporter", image = local.prom_images.graphite
          exec    = "--graphite.listen-address=0.0.0.0:2003 --web.listen-address=0.0.0.0:9108"
          volumes = []
          secrets = []
        })
      },
      # unpoller (UniFi controller stats)
      {
        path = "/etc/containers/systemd/unpoller.container"
        content = templatefile("${local.prom_files}/exporter.container.tftpl", {
          name    = "unpoller", description = "unpoller", image = local.prom_images.unpoller
          exec    = "--config=/etc/unpoller/up.conf"
          volumes = ["/etc/unpoller/up.conf:/etc/unpoller/up.conf:ro,Z"]
          secrets = [
            "unpoller-url,type=env,target=UP_UNIFI_DEFAULT_URL",
            "unpoller-user,type=env,target=UP_UNIFI_DEFAULT_USER",
            "unpoller-pass,type=env,target=UP_UNIFI_DEFAULT_PASS",
          ]
        })
      },
      { path = "/etc/unpoller/up.conf", source = "${local.prom_files}/up.conf" },
      { path = "/etc/greenboot/check/required.d/50-prometheus.sh", source = "${local.prom_files}/50-prometheus.sh", mode = "0755" },
      # The base image's tmpfiles.d had `d /var/lib/prometheus ... prometheus prometheus`,
      # which re-owned this mounted TSDB root at every boot (tmpfiles runs after the mounts):
      # Prometheus couldn't lock its DB after the 2026-11-29 update reboot. The image now sets
      # the owner only on creation; this earlier-sorting entry wins for the path either way,
      # including in older deployments greenboot could roll back to.
      { path = "/etc/tmpfiles.d/00-obs01-tsdb.conf", content = "d ${local.prom_data_dir} 0755 65534 65534 -\n" },
    ],
    # Alert rules (tests/ isn't deployed).
    [for f in fileset("${local.prom_files}/rules", "*.yml") : {
      path   = "/etc/prometheus/rules/${f}"
      source = "${local.prom_files}/rules/${f}"
    }],
  )

  run = [
    "install -d -m 0755 /var/lib/prometheus-targets",
    # Mountpoint for the targets inside the read-only /etc/prometheus bind mount (crun
    # can't create it there).
    "install -d -m 0755 /etc/prometheus/targets",
    "install -d -m 0750 -o 65534 -g 65534 /var/lib/alertmanager",
    "install -d -m 0700 /etc/prometheus-sd /etc/prometheus-sd/ups",
    "install -d -m 0750 -g 65534 /etc/alertmanager/secrets",
  ]

  secrets = concat(
    [
      { item = "obs_prometheus/prometheus_proxmox_token_secret", command = "${local.strip} | install -m 0600 /dev/stdin /etc/prometheus-sd/proxmox-token" },
      { item = "obs_prometheus/alertmanager_discord_webhook_url", command = "${local.strip} | install -m 0640 -g 65534 /dev/stdin /etc/alertmanager/secrets/discord-webhook" },
      { item = "obs_prometheus/snmp_exporter_ups_auth_password", command = "${local.strip} | podman secret create --replace snmp-ups-auth-password - >/dev/null" },
      { item = "obs_prometheus/snmp_exporter_ups_priv_password", command = "${local.strip} | podman secret create --replace snmp-ups-priv-password - >/dev/null" },
      { item = "obs_prometheus/unpoller_unifi_url", command = "${local.strip} | podman secret create --replace unpoller-url - >/dev/null" },
      { item = "obs_prometheus/unpoller_unifi_user", command = "${local.strip} | podman secret create --replace unpoller-user - >/dev/null" },
      { item = "obs_prometheus/unpoller_unifi_pass", command = "${local.strip} | podman secret create --replace unpoller-pass - >/dev/null" },
    ],
    flatten([for i, _ in local.ups_names : [
      for k in ["address", "module"] : {
        item    = "obs_prometheus/prometheus_ups_targets/${i}/${k}"
        command = "${local.strip} | install -m 0600 /dev/stdin /etc/prometheus-sd/ups/${i}-${k}"
      }
    ]]),
  )

  # Every push: rebuild the UPS targets, check the configs, then restart everything.
  run_after_secrets = [
    "python3 /etc/homelab/prometheus/ups-targets.py",
    "${local.check} -v /etc/prometheus:/etc/prometheus:ro -v /var/lib/prometheus-targets:/etc/prometheus/targets:ro --entrypoint /bin/promtool ${local.prom_images.prometheus} check config /etc/prometheus/prometheus.yml",
    "${local.check} -v /etc/alertmanager:/etc/alertmanager:ro --entrypoint /bin/amtool ${local.prom_images.alertmanager} check-config /etc/alertmanager/alertmanager.yml",
    "systemctl enable --now prometheus-proxmox-sd.timer",
    "systemctl start prometheus-proxmox-sd.service",
    "systemctl restart prometheus.service alertmanager.service blackbox-exporter.service snmp-exporter.service graphite-exporter.service unpoller.service",
  ]
}
