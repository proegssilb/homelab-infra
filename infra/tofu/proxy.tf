# proxy01: the reverse proxy every web name goes through (nginx, the wildcard certificate
# from Let's Encrypt by Cloudflare DNS-01), plus the Forgejo SSH and Graphite stream proxies and
# the Forgejo deploy-key proxy for Coder. Rebuilt as a bootc VM in Phase 3 from an LXC (same
# VMID). Clients find it as proxy.<domain> (UniFi A record) and the vhost CNAMEs to it; vhosts
# named in the lab zone (<name>.<zone>) get their record from dns01 instead (dns01.tf).
#
# One proxy, with HA restart: a standby pair was weighed and dropped (2026-11-29, see the bootc
# migration spec). for_each keeps it one entry away if that changes.
#
# No data disk and no backup pool: the push rebuilds everything, the certificate included
# (a fresh OS issues a new one: Let's Encrypt allows 5 identical certificates a week).
#
# Images are public ones only (through aptcache01's mirror): one from code.<domain> couldn't be
# pulled while this VM, which serves code.<domain>, is the thing being rebuilt.

locals {
  proxies = {
    proxy01 = { vmid = 200, update_window = "*-*-* 08:30" }
  }

  proxy_images = {
    nginx   = "docker.io/library/nginx:1.30.8"
    certbot = "docker.io/certbot/dns-cloudflare:v5.12.1"
  }
  proxy_files = "${path.module}/files/proxy"

  # The vhost lists, with their two placeholders filled in (homepage's Ansible role reads the
  # same files). obs01 probes every vhost (obs01.tf); homepage lists them, grouped by
  # file (homepage.tf).
  proxy_vhost_files = ["platform", "apps", "observability"]
  # server_name: one name, or a list of them (all go in nginx's server_name; names in the lab
  # zone get a dns01 record). Normalised here: server_name = the first (what homepage links and
  # obs01 probes), server_names = all of them.
  proxy_vhosts_by_file = { for f in local.proxy_vhost_files : f => [
    for v in yamldecode(replace(replace(
      file("${local.proxy_files}/vhosts_${f}.yml"),
      "{{ homelab_domain }}", var.domain),
    "{{ lab_dns_zone }}", var.zone))["_nginx_vhosts_${f}"] :
    merge(v, { server_name = flatten([v.server_name])[0], server_names = flatten([v.server_name]) })
  ] }
  proxy_vhosts = flatten([for f in local.proxy_vhost_files : local.proxy_vhosts_by_file[f]])
  proxy_vhosts_base = [for v in local.proxy_vhosts : {
    name              = v.name
    server_name       = v.server_name
    server_names      = v.server_names
    ssl_cert          = v.ssl_cert
    ssl_key           = v.ssl_key
    upstream_protocol = try(v.upstream_protocol, "https")
    upstream_servers = tolist(try(v.upstream_proxmox_nodes, null) == null ? v.upstream_servers : [
      for n in var.proxmox_ui_nodes : "${n}.${var.domain}:${v.upstream_proxmox_nodes}"
    ])
    sticky_cookie         = try(v.sticky_cookie, null)
    access_allow          = tolist(try(v.access_allow, []))
    access_deny           = tolist(try(v.access_deny, var.proxy_default_deny)) # `access_deny: []` opts out
    extra_proxy_params    = try(v.extra_proxy_params, "")
    extra_location_blocks = try(v.extra_location_blocks, "")
    # Authentik login in front of an app that has none of its own: its provider and application
    # are in authentik_apps.tf (external_host = https://<server_name>), attached to the embedded
    # outpost.
    authentik_forward_auth = try(v.authentik_forward_auth, false)
    # A Bitwarden item: proxy01 sends `Authorization: Bearer <it>` upstream, replacing whatever
    # the client sent, so the browser never holds the app's key. Only with authentik_forward_auth
    # (the key is then reached by logged-in users only). The value is written at push time to a
    # root-only include (secrets below), never into the conf or state.
    upstream_bearer_secret = try(v.upstream_bearer_secret, null)
  }]
  proxy_bearer_vhosts = [for v in local.proxy_vhosts_base : v if v.upstream_bearer_secret != null]
  # sticky_var: the nginx variable the map below defines, passed pre-rendered ("$<name>_sticky_key")
  # because a template can't emit a literal $ next to an interpolation ($${...} escapes it instead).
  proxy_vhost_confs = [for v in local.proxy_vhosts_base : merge(v, {
    pool       = length(v.upstream_servers) > 1 || v.sticky_cookie != null
    sticky_var = v.sticky_cookie != null ? format("$%s_sticky_key", v.name) : ""
  })]

  # One certificate for *.<domain> and *.<zone> (the lab zone, where new vhost names go: their
  # records come from the vhost list, dns01.tf). Both names live in the same public Cloudflare
  # zone, which the DNS-01 token already writes to; dns01 only answers the lab zone inside.
  proxy_cert_dir = "/etc/letsencrypt/live/${var.domain}"

  # Vhosts named in the lab zone: dns01 gets an A record to proxy01 for each (dns01.tf), so a
  # new name needs no hand-made alias in UniFi.
  proxy_zone_vhost_names = sort(distinct([for n in flatten([for v in local.proxy_vhosts_base : v.server_names]) : trimsuffix(n, ".${var.zone}") if endswith(n, ".${var.zone}")]))
  proxy_stream_proxies = [
    { name = "forgejo_ssh", listen_port = 2222, upstream = "forgejo.${var.zone}:2222" },
    # Graphite plaintext for senders like TrueNAS (graphite.<domain> instead of obs01's address).
    { name = "graphite", listen_port = 2003, upstream = "obs01.${local.zone}:2003" },
  ]

  # certbot in its image; the certificates live in /var/lib/letsencrypt on the VM.
  proxy_certbot_run = "/usr/bin/podman run --rm --network host -v /var/lib/letsencrypt:/etc/letsencrypt:z ${local.proxy_images.certbot}"
  # nginx -t in the image against the pushed config, before nginx (re)starts.
  proxy_nginx_test = join(" ", [
    "podman run --rm --network host --security-opt label=disable",
    "-v /etc/nginx/nginx.conf:/etc/nginx/nginx.conf:ro -v /etc/nginx/conf.d:/etc/nginx/conf.d:ro",
    "-v /etc/nginx/secrets:/etc/nginx/secrets:ro -v /etc/nginx/dynamic:/etc/nginx/dynamic:ro",
    "-v /var/lib/letsencrypt:/etc/letsencrypt:ro",
    "${local.proxy_images.nginx} nginx -t -q",
  ])
  proxy_conf_names = concat([for v in local.proxy_vhost_confs : "${v.name}.conf"], ["forgejo-keys.conf"])
}

# The checks the Ansible role made, before anything renders: an empty or mistyped access entry
# would either break nginx (`deny ;`) or quietly drop a restriction.
resource "terraform_data" "proxy_vhost_check" {
  input = length(local.proxy_vhost_confs)
  lifecycle {
    precondition {
      condition = alltrue([for s in flatten(concat(
        [for v in local.proxy_vhost_confs : concat(v.access_allow, v.access_deny)], [var.proxy_default_deny]
      )) : can(regex("^[0-9a-fA-F:.]+(/[0-9]{1,3})?$", s))])
      error_message = "Not an IP/CIDR in proxy_default_deny or a vhost's access_allow/access_deny."
    }
    precondition {
      condition     = !strcontains(jsonencode(local.proxy_vhosts), "{{")
      error_message = "A vhost in files/proxy/vhosts_*.yml uses a placeholder other than {{ homelab_domain }} / {{ lab_dns_zone }}."
    }
    precondition {
      condition     = length(distinct([for v in local.proxy_vhost_confs : v.name])) == length(local.proxy_vhost_confs)
      error_message = "Two vhosts in files/proxy/vhosts_*.yml share a name (one conf file each)."
    }
    precondition {
      condition     = alltrue([for v in local.proxy_bearer_vhosts : v.authentik_forward_auth])
      error_message = "A vhost with upstream_bearer_secret needs authentik_forward_auth: true (anyone could otherwise use the key)."
    }
  }
}

module "proxy" {
  source   = "./modules/bootc_vm"
  for_each = local.proxies

  name          = each.key
  vmid          = each.value.vmid
  cores         = 1
  memory        = 1024
  disk_size     = 20
  channel       = "stable"
  update_window = each.value.update_window
  tags          = ["proxy"]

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
        path    = "/etc/containers/systemd/nginx.container"
        content = templatefile("${local.proxy_files}/nginx.container.tftpl", { image = local.proxy_images.nginx })
      },
      {
        path = "/etc/nginx/nginx.conf"
        content = templatefile("${local.proxy_files}/nginx.conf.tftpl", {
          hostname       = each.key
          resolver       = var.network.gateway
          stream_proxies = local.proxy_stream_proxies
        })
      },
      {
        path = "/etc/nginx/conf.d/forgejo-keys.conf"
        content = templatefile("${local.proxy_files}/forgejo-keys.conf.tftpl", {
          port        = 9443 # Coder's coder_forgejo_keys_url: https://code.<domain>:9443
          server_name = "code.${var.domain}"
          ssl_cert    = "${local.proxy_cert_dir}/fullchain.pem"
          ssl_key     = "${local.proxy_cert_dir}/privkey.pem"
          upstream    = "forgejo.${var.zone}:3000"
        })
      },
      { path = "/etc/homelab/proxy/token-include.py", source = "${local.proxy_files}/token-include.py", mode = "0755" },
      { path = "/etc/homelab/proxy/proxy-coder-allow.py", source = "${local.proxy_files}/proxy-coder-allow.py", mode = "0755" },
      {
        path    = "/etc/systemd/system/proxy-coder-allow.service"
        content = templatefile("${local.proxy_files}/proxy-coder-allow.service.tftpl", { coder_host = "coder.${var.zone}" })
      },
      { path = "/etc/systemd/system/proxy-coder-allow.timer", source = "${local.proxy_files}/proxy-coder-allow.timer" },
      {
        path    = "/etc/systemd/system/certbot-renew.service"
        content = templatefile("${local.proxy_files}/certbot-renew.service.tftpl", { certbot_run = local.proxy_certbot_run })
      },
      { path = "/etc/systemd/system/certbot-renew.timer", source = "${local.proxy_files}/certbot-renew.timer" },
      { path = "/etc/greenboot/check/required.d/50-nginx.sh", source = "${local.proxy_files}/50-nginx.sh", mode = "0755" },
    ],
    [for v in local.proxy_vhost_confs : {
      path = "/etc/nginx/conf.d/${v.name}.conf"
      content = templatefile("${local.proxy_files}/vhost.conf.tftpl", {
        v                 = v
        bearer_include    = "/etc/nginx/secrets/vhost-${v.name}-bearer.conf"
        authentik_outpost = "authentik.${var.zone}:9000" # the embedded outpost (forward auth)
      })
    }],
  )

  run = [
    "install -d -m 0700 /etc/nginx/secrets /var/lib/letsencrypt",
    "install -d -m 0755 /etc/nginx/dynamic",
    # A vhost removed from the lists loses its conf file.
    "cd /etc/nginx/conf.d && for f in *.conf; do case ' ${join(" ", local.proxy_conf_names)} ' in *\" $f \"*) ;; *) rm -f \"$f\"; echo \"removed stale $f\";; esac; done",
  ]

  secrets = concat([
    {
      item    = "proxy/certbot_cloudflare_api_token"
      command = "python3 -c 'import sys; sys.stdout.write(\"dns_cloudflare_api_token = \" + sys.stdin.read().strip() + \"\\n\")' | install -m 0600 /dev/stdin /var/lib/letsencrypt/cloudflare.ini"
    },
    # Shared with Coder (its client token; 32+ letters/digits).
    { item = "all/forgejo_keys_client_token", command = "python3 /etc/homelab/proxy/token-include.py forgejo_keys_client /etc/nginx/secrets/forgejo-keys-client.conf 32" },
    # The Forgejo bot's token (write:repository); never leaves the proxy.
    { item = "proxy/nginx_forgejo_keys_forgejo_token", command = "python3 /etc/homelab/proxy/token-include.py forgejo_keys_upstream /etc/nginx/secrets/forgejo-keys-upstream.conf" },
    ], [
    # upstream_bearer_secret vhosts: the app's API key, sent upstream as a Bearer token.
    for v in local.proxy_bearer_vhosts : {
      item    = v.upstream_bearer_secret
      command = "python3 /etc/homelab/proxy/token-include.py upstream_bearer /etc/nginx/secrets/vhost-${v.name}-bearer.conf 32 Bearer"
    }
  ])

  # Every push: the Coder allowlist, the certificate (issued only when missing or due), the
  # config test, then the (re)start. A config nginx rejects fails the apply while the running
  # nginx keeps the old one.
  run_after_secrets = [
    "python3 /etc/homelab/proxy/proxy-coder-allow.py coder.${var.zone} --no-reload",
    "${local.proxy_certbot_run} certonly --non-interactive --agree-tos --register-unsafely-without-email --dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cloudflare.ini --cert-name ${var.domain} --keep-until-expiring --expand -d '*.${var.domain}' -d ${var.domain} -d '*.${var.zone}'",
    local.proxy_nginx_test,
    "systemctl enable --now certbot-renew.timer proxy-coder-allow.timer",
    "systemctl restart nginx.service",
    "for i in $(seq 30); do curl -sk -o /dev/null --max-time 5 https://127.0.0.1/ && break; sleep 2; done; curl -sk -o /dev/null --max-time 5 https://127.0.0.1/",
  ]
}
