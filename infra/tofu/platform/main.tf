# platform — cluster-wide Proxmox settings
#
# Every platform VM moved to tofu/lab as a bootc VM (pg01 last, Phase 4). What's left:
# the UPS USB mapping (ups_usb.tf), the cluster firewall (proxmox_firewall.tf) and
# the metrics server (proxmox_metrics.tf).

# The backup pools live in tofu/lab (applied first by `just bootstrap`); this
# state only forgets them.
removed {
  from = proxmox_virtual_environment_pool.ha_prod
  lifecycle {
    destroy = false
  }
}

removed {
  from = proxmox_virtual_environment_pool.la_prod
  lifecycle {
    destroy = false
  }
}
