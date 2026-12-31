# Read-only Proxmox for people who aren't admins, by Authentik group: a member of the hand-made
# Authentik group "proxmox-viewers" logs in to proxmox.<domain> with the realm "authentik" and can
# look at everything but change nothing. Admins keep their existing Proxmox logins.
#
# Two gates: Authentik lets only proxmox-viewers into the app (authentik_apps.tf), and Proxmox
# gives the role to the matching group, whose members it takes from the login's groups claim
# (Proxmox appends "-<realm>" to the name; groups_overwrite: a group lost in Authentik is lost
# here at the next login).
#
# PVEAuditor on / includes VM configs, so a node must run libpve-access-control >= 9.2.2 and
# qemu-server >= 9.2.19: older ones show auditors this realm's client key and a VM's cloud-init
# password hash.

resource "proxmox_realm_openid" "authentik" {
  realm      = "authentik"
  comment    = "Authentik: read-only access for proxmox-viewers. Managed by Tofu (proxmox_viewers.tf)."
  issuer_url = "https://auth.${var.domain}/application/o/${authentik_application.proxmox.slug}/"
  client_id  = authentik_provider_oauth2.proxmox.client_id
  client_key = var.proxmox_oidc_client_secret

  scopes            = "openid email profile groups"
  username_claim    = "username"
  autocreate        = true
  groups_claim      = "groups"
  groups_autocreate = false
  groups_overwrite  = true

  # The issuer is served by the authentik VM through proxy01.
  depends_on = [module.authentik, module.proxy]
}

resource "proxmox_virtual_environment_group" "viewers" {
  group_id = "proxmox-viewers-${proxmox_realm_openid.authentik.realm}"
  comment  = "Authentik group proxmox-viewers: read-only. Managed by Tofu (proxmox_viewers.tf)."
}

resource "proxmox_acl" "viewers" {
  group_id  = proxmox_virtual_environment_group.viewers.group_id
  path      = "/"
  role_id   = "PVEAuditor"
  propagate = true
}
