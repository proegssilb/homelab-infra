# homepage: the start page (home.<domain> through proxy01). Stateless and without secrets:
# its config is rendered here, from the proxy's vhost lists (proxy.tf), so a new vhost
# shows up without touching this file. Migrated from the old pets state in Phase 4 (step 1); the
# old Ansible role (roles/homepage) rendered the same rows.
#
# Rows: every vhost unless it sets `homepage: false`, grouped "Apps" (vhosts_apps.yml) or
# "Lab" (platform + observability); a vhost's `homepage:` block can override group, name,
# description, icon, href_path, monitor_path and add a widget.

locals {
  homepage_image = "ghcr.io/gethomepage/homepage:v2.11.1"
  homepage_files = "${path.module}/files/homepage"

  homepage_groups = [
    { name = "Apps", vhosts = local.proxy_vhosts_by_file["apps"] },
    { name = "Lab", vhosts = concat(local.proxy_vhosts_by_file["platform"], local.proxy_vhosts_by_file["observability"]) },
  ]
  homepage_rows = flatten([for g in local.homepage_groups : [
    for v in g.vhosts : {
      group = try(v.homepage.group, g.name)
      name  = try(v.homepage.name, v.name)
      entry = merge(
        {
          href        = "https://${v.server_name}${try(v.homepage.href_path, "")}"
          siteMonitor = "https://${v.server_name}${try(v.homepage.monitor_path, "")}"
        },
        try(v.homepage.description, "") == "" ? {} : { description = v.homepage.description },
        try(v.homepage.icon, "") == "" ? {} : { icon = v.homepage.icon },
        try(v.homepage.widget, null) == null ? {} : { widget = v.homepage.widget },
      )
    } if try(v.homepage, null) != false
  ]])
  # Groups in order of first appearance, rows in vhost order (as the Ansible template did).
  homepage_services = [for gname in distinct([for r in local.homepage_rows : r.group]) : {
    (gname) = [for r in local.homepage_rows : { (r.name) = r.entry } if r.group == gname]
  }]

  homepage_config = {
    "settings.yaml" = file("${local.homepage_files}/settings.yaml")
    "services.yaml" = "# Written by Tofu (tofu/homepage.tf).\n${yamlencode(local.homepage_services)}"
    "widgets.yaml" = yamlencode([{ search = {
      provider = "custom", url = "https://search.${var.domain}/search?q=", target = "_self", focus = true
    } }])
    # Written empty on purpose: Homepage seeds a missing one with sample bookmarks.
    "bookmarks.yaml" = "[]\n"
  }
}

module "homepage" {
  source = "./modules/bootc_vm"

  name      = "homepage"
  vmid      = 115
  cores     = 1
  memory    = 1024
  disk_size = 20
  channel   = "stable"
  tags      = ["homepage"]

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
    [for f, content in local.homepage_config : { path = "/etc/homepage/${f}", content = content }],
    [
      {
        path = "/etc/containers/systemd/homepage.container"
        content = templatefile("${local.homepage_files}/homepage.container.tftpl", {
          image = local.homepage_image
          # Every name of the homepage vhost (files/proxy/vhosts_apps.yml).
          allowed_hosts = one([for v in local.proxy_vhosts : v.server_names if v.name == "homepage"])
          config_files  = keys(local.homepage_config)
        })
      },
      { path = "/etc/greenboot/check/required.d/50-homepage.sh", content = file("${local.homepage_files}/50-homepage.sh"), mode = "0755" },
    ],
  )

  run = [
    "systemctl daemon-reload",
    "systemctl restart homepage.service",
    "for i in $(seq 60); do curl -sf -o /dev/null --max-time 5 http://127.0.0.1:3000/api/healthcheck && break; sleep 2; done; curl -sf -o /dev/null --max-time 5 http://127.0.0.1:3000/api/healthcheck",
  ]
}
