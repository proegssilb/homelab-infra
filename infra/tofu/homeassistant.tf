# homeassistant: Home Assistant Container (ha.<domain> through proxy01) with Zigbee2MQTT, a
# loopback Mosquitto broker and a local unbound cache, all as Quadlets on the host network.
# Recorder on pg01, login through Authentik (hass-oidc-auth, provider in
# tofu/authentik_apps.tf; HA's own login stays as break-glass). The Zigbee radio is a
# LAN-attached coordinator (TCP), so the VM can HA-migrate freely; UniFi "Lab: Home Assistant ->
# Zigbee" allows this VM's address to it. Migrated in place from the old pets state in Phase 4 (step 5):
# the Ansible-era ext4 data disk came over untouched.
#
# The push stops HA and Zigbee2MQTT, runs ha-setup (files/homeassistant/ha-setup.py: config
# files, secrets.yaml and Z2M's config from Bitwarden, pinned hass-oidc-auth, the .storage
# proxy trust and first-run MQTT entry), then starts everything. Other custom components (e.g.
# smart_irrigation) are HA's marketplace's, never touched here. No HACS: HA's marketplace
# replaced it.

locals {
  ha_data_dir = "/var/lib/homeassistant"
  ha_files    = "${path.module}/files/homeassistant"
  ha_images = {
    homeassistant = "ghcr.io/home-assistant/home-assistant:2026.11.0"
    zigbee2mqtt   = "ghcr.io/koenkk/zigbee2mqtt:2.15.0"
    mosquitto     = "docker.io/library/eclipse-mosquitto:2.1.4-alpine"
    # Built by .forgejo/workflows/app-images.yml from images/apps/unbound (Debian's unbound).
    unbound = "${local.registry}/minifig/unbound:c9cdb32b0516@sha256:ff7bf1e0e6a56ffc027ce77c1ce9e2fae995aab540894a9795ecfa72791a225b"
  }
  ha_setup = {
    data_dir = local.ha_data_dir
    db_host  = "pg01.${var.zone}"
    db_name  = "homeassistant"
    db_user  = "homeassistant"
    # Only proxy01 may set X-Forwarded-For (HA answers 400 to anyone else who does).
    trusted_proxies = ["${module.proxy["proxy01"].ip}/32"]
    # Bump version and sha256 together: sha256 of the release's hass-oidc-auth.zip asset.
    oidc_auth = { version = "1.2.1", sha256 = "e5badaaacaa63cfd6fe733924a05e76d75058836190398598fb24de57cd47ccd" }
    # The adapter must match the coordinator's firmware. Changing the channel after devices are
    # paired forces every device to re-pair.
    z2m = { adapter = "zstack", port = 6638, channel = 15, frontend_port = 8080 }
  }
  # Each Bitwarden item lands in /run/homelab-ha/<name> (tmpfs) for ha-setup, which removes them.
  ha_secrets = {
    db_pass                 = "all/homeassistant_db_pass"
    oidc_client_secret      = "homeassistant/homeassistant_oidc_client_secret"
    z2m_coordinator_host    = "homeassistant/homeassistant_zigbee_coordinator_host"
    z2m_network_key         = "homeassistant/homeassistant_z2m_network_key"
    z2m_pan_id              = "homeassistant/homeassistant_z2m_pan_id"
    z2m_ext_pan_id          = "homeassistant/homeassistant_z2m_ext_pan_id"
    z2m_frontend_auth_token = "homeassistant/homeassistant_z2m_frontend_auth_token"
  }
}

module "homeassistant" {
  source = "./modules/bootc_vm"

  name      = "homeassistant"
  vmid      = 114
  cores     = 2
  memory    = 4096
  disk_size = 20
  channel   = "stable"
  tags      = ["homeassistant"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id

  data_disks = [
    { size = 10, datastore = "ceph-ssd-pool", mount = local.ha_data_dir },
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
    [for name in ["homeassistant", "zigbee2mqtt", "mosquitto", "unbound"] : {
      path = "/etc/containers/systemd/${name}.container"
      content = templatefile("${local.ha_files}/${name}.container.tftpl", {
        image    = local.ha_images[name]
        data_dir = local.ha_data_dir
      })
    }],
    [
      { path = "/etc/homeassistant/unbound.conf", content = templatefile("${local.ha_files}/unbound.conf.tftpl", { upstream = var.network.gateway }) },
      { path = "/etc/homeassistant/configuration.yaml", content = templatefile("${local.ha_files}/configuration.yaml.tftpl", { domain = var.domain }) },
      { path = "/etc/homeassistant/mosquitto.conf", content = file("${local.ha_files}/mosquitto.conf") },
      { path = "/etc/homeassistant/resolv.conf", content = "# Written by Tofu: the HA container resolves through the local unbound cache.\nnameserver 127.0.0.1\n" },
      { path = "/etc/homeassistant/setup.json", content = jsonencode(local.ha_setup) },
      { path = "/etc/homeassistant/ha-setup.py", content = file("${local.ha_files}/ha-setup.py"), mode = "0755" },
      { path = "/etc/greenboot/check/required.d/50-homeassistant.sh", content = file("${local.ha_files}/50-homeassistant.sh"), mode = "0755" },
    ],
  )

  run = ["systemctl daemon-reload"]

  secrets = [for name, item in local.ha_secrets : {
    item    = item
    command = "install -d -m 0700 /run/homelab-ha && (umask 077 && cat > /run/homelab-ha/${name})"
  }]

  run_after_secrets = [
    "systemctl stop homeassistant.service zigbee2mqtt.service || true",
    "python3 /etc/homeassistant/ha-setup.py",
    "systemctl restart unbound.service mosquitto.service zigbee2mqtt.service homeassistant.service",
    "for i in $(seq 300); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8123/manifest.json && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8123/manifest.json",
  ]
}
