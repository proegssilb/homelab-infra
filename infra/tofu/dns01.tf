# dns01: PowerDNS Authoritative for var.zone (l.<apex>). Every record in it comes from this
# state, so it needs no backup. UniFi forwards the zone here (manual UniFi setting).
#
# One apply goes VM -> push (files, pdns started, zone created, TSIG key imported)
# -> records: the records depend on the whole module, push included.
module "dns01" {
  source = "./modules/bootc_vm"

  name      = "dns01"
  vmid      = 240
  cores     = 1
  memory    = 1024
  disk_size = 20
  channel   = "stable"
  tags      = ["dns"]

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
    { path = "/etc/containers/systemd/pdns.container", content = file("${path.module}/files/pdns/pdns.container") },
    {
      path = "/etc/powerdns/homelab.conf"
      content = templatefile("${path.module}/files/pdns/homelab.conf.tftpl", {
        listen      = local.dns01_ip
        update_from = join(", ", var.dns_update_from)
      })
    },
    {
      path    = "/etc/systemd/system/pdns-zone-init.service"
      content = templatefile("${path.module}/files/pdns/pdns-zone-init.service.tftpl", { zone = local.zone })
    },
    {
      path    = "/etc/greenboot/check/required.d/50-pdns.sh"
      content = templatefile("${path.module}/files/pdns/50-pdns.sh.tftpl", { zone = local.zone })
      mode    = "0755"
    },
  ]

  run = [
    "systemctl daemon-reload",
    "systemctl restart pdns.service",
    # restart, not enable --now: it's a RemainAfterExit oneshot that must re-run when
    # its unit (the zone) changes.
    "systemctl enable pdns-zone-init.service",
    "systemctl restart pdns-zone-init.service",
  ]

  # pdnsutil takes the key as an argument, so on dns01 it's briefly visible in the
  # process list; acceptable on a single-purpose VM. It never touches disk unencrypted
  # outside pdns's own database, nor Tofu state.
  secrets = [{
    item    = "dns/tsig-tofu"
    command = "podman exec -i pdns sh -c 'read -r k; pdnsutil tsigkey delete tofu >/dev/null 2>&1; pdnsutil tsigkey import tofu hmac-sha256 \"$k\" >/dev/null'"
  }]
}

# proxy01's vhosts named in the lab zone (files/proxy/vhosts_*.yml, server_name <name>.<zone>):
# each name points at proxy01, so a new vhost needs no hand-made UniFi alias. Also proxy (proxy01
# itself) and graphite (its Graphite stream proxy): the lab-zone twins of the UniFi records
# proxy.<domain> and graphite.<domain>, which stay as they are.
resource "dns_a_record_set" "vhost" {
  for_each = toset(concat(local.proxy_zone_vhost_names, ["proxy", "graphite"]))

  zone      = "${local.zone}."
  name      = each.key
  addresses = [module.proxy["proxy01"].ip]
  ttl       = 300

  depends_on = [module.dns01]

  lifecycle {
    precondition {
      condition     = !contains(keys(dns_a_record_set.bootc), each.key)
      error_message = "Vhost name ${each.key}.<zone> is also a VM's name in the lab zone."
    }
  }
}

# One record per lab VM (add each new VM here).
resource "dns_a_record_set" "bootc" {
  for_each = merge({
    dns01         = module.dns01.ip
    ns1           = module.dns01.ip
    canary01      = module.canary01.ip
    ittools       = module.ittools.ip
    aptcache01    = module.aptcache01.ip
    authentik     = module.authentik.ip
    tsrouter01    = module.tsrouter["tsrouter01"].ip
    tsrouter02    = module.tsrouter["tsrouter02"].ip
    garage-apps   = module.garage_apps.ip
    obs01         = module.obs01.ip
    obs02         = module.obs02.ip
    obs03         = module.obs03.ip
    proxy01       = module.proxy["proxy01"].ip
    searxng       = module.searxng.ip
    homepage      = module.homepage.ip
    actual        = module.actual.ip
    freshrss      = module.freshrss.ip
    mealie        = module.mealie.ip
    anamnesis     = module.anamnesis.ip
    homeassistant = module.homeassistant.ip
    immich        = module.immich.ip
    nextcloud     = module.nextcloud.ip
    pg01          = module.pg01.ip
    coderdb       = module.coderdb.ip
    coder         = module.coder.ip
    mcpgw         = module.mcpgw.ip
    egress01      = module.egress01.ip
    forgejo       = module.forgejo.ip
  }, { for k, m in module.runner : k => m.ip }, local.infer01_enabled ? { infer01 = local.infer01_ip } : {})

  zone      = "${local.zone}."
  name      = each.key
  addresses = [each.value]
  ttl       = 300

  depends_on = [module.dns01]
}
