# Authentik OIDC providers and applications for the lab's apps.
#
# Same state as the authentik VM (authentik.tf), so `just bootstrap` creates Authentik and then
# its apps in one apply. The provider (AUTHENTIK_URL = https://auth.<domain>, AUTHENTIK_TOKEN from
# Bitwarden env/AUTHENTIK_TOKEN) tolerates an unreachable server when it's configured, and the
# token is the one authentik's push installs, so nothing has to be read back out of Authentik.
# What does need a running Authentik is the lookups below: they depend on the authentik VM (its
# push waits for /-/health/ready/ and installs the token) and on proxy01 (auth.<domain>), so on
# an empty cluster they're read during the apply, after both. The cost: an apply that re-runs
# either VM's push shows the apps' flow and mapping references as "known after apply" (they
# resolve to the same values).

data "authentik_flow" "default_authorization" {
  slug = "default-provider-authorization-implicit-consent"


  depends_on = [module.authentik, module.proxy]
}

data "authentik_flow" "default_invalidation" {
  slug = "default-provider-invalidation-flow"


  depends_on = [module.authentik, module.proxy]
}

data "authentik_property_mapping_provider_scope" "openid" {
  scope_name = "openid"


  depends_on = [module.authentik, module.proxy]
}

data "authentik_property_mapping_provider_scope" "email" {
  scope_name = "email"


  depends_on = [module.authentik, module.proxy]
}

data "authentik_property_mapping_provider_scope" "profile" {
  scope_name = "profile"


  depends_on = [module.authentik, module.proxy]
}

# Some OIDC clients (FreshRSS, Actual Budget, Mealie) fetch Authentik's
# JWKS and require RS256-signed ID tokens, so their providers need an
# explicit signing key (Authentik's default HS256 behavior for unset
# signing_key doesn't publish to JWKS).
data "authentik_certificate_key_pair" "self_signed" {
  name = "authentik Self-signed Certificate"


  depends_on = [module.authentik, module.proxy]
}

resource "authentik_property_mapping_provider_scope" "groups" {
  name       = "authentik default OAuth Mapping: OpenID 'groups'"
  scope_name = "groups"
  expression = "return list(request.user.ak_groups.values_list(\"name\", flat=True))"
}

# ── Actual Budget ──────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "budget" {
  name               = "Actual Budget"
  client_id          = "budget"
  client_secret      = var.oidc_client_secrets["budget"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # Actual Budget's OIDC client (openid-client) rejects HS256-signed ID
  # tokens — it requires RS256, same as FreshRSS below.
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  # Terraform's authentik provider does not default this field — the API
  # leaves it as an empty list, which makes authentik reject every
  # authorization request with a generic "invalid_request" error. Must be
  # set explicitly on every OAuth2 provider in this file.
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://budget.${var.domain}/openid/callback" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
  ]
}

resource "authentik_application" "budget" {
  name              = "Actual Budget"
  slug              = "budget"
  protocol_provider = authentik_provider_oauth2.budget.id
  meta_launch_url   = "https://budget.${var.domain}"
}

# ── Mealie ─────────────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "mealie" {
  name               = "Mealie"
  client_id          = "mealie"
  client_secret      = var.oidc_client_secrets["mealie"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # Mealie (via authlib) fetches Authentik's JWKS to validate the ID token
  # signature — HS256 (the default with no signing_key) publishes nothing
  # to JWKS, so mealie's KeySet.import_key_set(jwks) dies with KeyError:
  # 'keys'. Same fix as FreshRSS/Actual Budget above.
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://meals.${var.domain}/login" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://meals.${var.zone}/login" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    authentik_property_mapping_provider_scope.groups.id,
  ]
}

resource "authentik_application" "mealie" {
  name              = "Mealie"
  slug              = "mealie"
  protocol_provider = authentik_provider_oauth2.mealie.id
  meta_launch_url   = "https://meals.${var.domain}"
}

# ── FreshRSS ───────────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "freshrss" {
  name               = "FreshRSS"
  client_id          = "freshrss"
  client_secret      = var.oidc_client_secrets["freshrss"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  signing_key        = data.authentik_certificate_key_pair.self_signed.id
  grant_types        = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://rss.${var.domain}/i/" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://rss.${var.zone}/i/" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://rss.${var.domain}:443/i/oidc/" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://rss.${var.zone}:443/i/oidc/" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://rss.${var.domain}/i/oidc/" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://rss.${var.zone}/i/oidc/" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
  ]
}

resource "authentik_application" "freshrss" {
  name              = "FreshRSS"
  slug              = "freshrss"
  protocol_provider = authentik_provider_oauth2.freshrss.id
  meta_launch_url   = "https://rss.${var.domain}"
}

# ── Forgejo ────────────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "forgejo" {
  name               = "Forgejo"
  client_id          = "forgejo"
  client_secret      = var.oidc_client_secrets["forgejo"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  grant_types        = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://code.${var.domain}/user/oauth2/Authentik/callback" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
  ]
}

resource "authentik_application" "forgejo" {
  name              = "Forgejo"
  slug              = "forgejo"
  protocol_provider = authentik_provider_oauth2.forgejo.id
  meta_launch_url   = "https://code.${var.domain}/user/oauth2/Authentik"
}

# ── Immich ─────────────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "immich" {
  name               = "Immich"
  client_id          = "immich"
  client_secret      = var.oidc_client_secrets["immich"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # Immich's OIDC client (openid-client, same as Actual Budget/Mealie) defaults
  # to requiring an RS256-signed ID token — same JWKS fix as the other apps.
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://photos.${var.domain}/auth/login" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://photos.${var.zone}/auth/login" },
    # Immich's mobile app always sends this exact custom-scheme callback.
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "app.immich:///oauth-callback" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    authentik_property_mapping_provider_scope.groups.id,
  ]
}

resource "authentik_application" "immich" {
  name              = "Immich"
  slug              = "immich"
  protocol_provider = authentik_provider_oauth2.immich.id
  meta_launch_url   = "https://photos.${var.domain}"
}

# ── Nextcloud ──────────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "nextcloud" {
  name               = "Nextcloud"
  client_id          = "nextcloud"
  client_secret      = var.oidc_client_secrets["nextcloud"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # user_oidc verifies the ID token against the provider's JWKS: sign it (RS256).
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://nc.${var.domain}/apps/user_oidc/code" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
  ]
}

resource "authentik_application" "nextcloud" {
  name              = "Nextcloud"
  slug              = "nextcloud"
  protocol_provider = authentik_provider_oauth2.nextcloud.id
  meta_launch_url   = "https://nc.${var.domain}"
}

# ── Anamnesis ──────────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "anamnesis" {
  name               = "Anamnesis"
  client_id          = "anamnesis"
  client_secret      = var.oidc_client_secrets["anamnesis"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # Anamnesis (via openidconnect) fetches Authentik's JWKS to validate the ID
  # token signature — same RS256 fix as the other apps.
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://tasks.${var.domain}/auth/callback" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
  ]
}

resource "authentik_application" "anamnesis" {
  name              = "Anamnesis"
  slug              = "anamnesis"
  protocol_provider = authentik_provider_oauth2.anamnesis.id
  meta_launch_url   = "https://tasks.${var.domain}"
}

# ── Coder ──────────────────────────────────────────────────────────────────────
# Login only: role/group sync from the IdP is a Coder Premium feature, so
# Owners are promoted by hand in Coder (the Ansible-made coder-admin is the
# first). Who may log in at all: members of the Authentik group "coder-users"
# (policy below). Coder signups are open, so this is the gate.

resource "authentik_provider_oauth2" "coder" {
  name               = "Coder"
  client_id          = "coder"
  client_secret      = var.oidc_client_secrets["coder"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # Coder (go-oidc) checks the ID token signature against Authentik's JWKS —
  # same RS256 fix as the other apps.
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://dev.${var.domain}/api/v2/users/oidc/callback" },
  ]
  # offline_access: Coder ends an OIDC session when the access token expires
  # unless it holds a refresh token, and Authentik only issues one for this
  # scope (Coder requests it, CODER_OIDC_SCOPES in roles/coder).
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    data.authentik_property_mapping_provider_scope.offline_access.id,
  ]
}

resource "authentik_application" "coder" {
  name              = "Coder"
  slug              = "coder"
  protocol_provider = authentik_provider_oauth2.coder.id
  meta_launch_url   = "https://dev.${var.domain}"
}

# Only members of "coder-users" may use the app. The group and its members are
# made by hand (the repo is public). Checked by name at login, not looked up
# by a data source, so this plans on a fresh Authentik too; until the group
# exists nobody gets in (fails closed).
resource "authentik_policy_expression" "coder_users" {
  name       = "coder-users only"
  expression = "return ak_is_group_member(request.user, name=\"coder-users\")"
}

resource "authentik_policy_binding" "coder_users" {
  target = authentik_application.coder.uuid
  policy = authentik_policy_expression.coder_users.id
  order  = 0
}

# ── Home Assistant ─────────────────────────────────────────────────────────────

resource "authentik_provider_oauth2" "homeassistant" {
  name               = "Home Assistant"
  client_id          = "homeassistant"
  client_secret      = var.oidc_client_secrets["homeassistant"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # hass-oidc-auth defaults id_token_signing_alg to RS256 and validates
  # against Authentik's JWKS — same RS256 fix as the other apps.
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://ha.${var.domain}/auth/oidc/callback" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://ha.${var.zone}/auth/oidc/callback" },
  ]
  # groups is required: hass-oidc-auth maps homeassistant-admins (created by hand in
  # Authentik, not in IaC) to the HA admin role.
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    authentik_property_mapping_provider_scope.groups.id,
  ]
}

resource "authentik_application" "homeassistant" {
  name              = "Home Assistant"
  slug              = "homeassistant"
  protocol_provider = authentik_provider_oauth2.homeassistant.id
  meta_launch_url   = "https://ha.${var.domain}"
}

# ── agentgateway (MCP gateway) ─────────────────────────────────────────────────

data "authentik_property_mapping_provider_scope" "offline_access" {
  scope_name = "offline_access"


  depends_on = [module.authentik, module.proxy]
}

# What MCP clients (Claude Code, MCP Inspector, ...) log in with. Public client
# with PKCE: Authentik has no Dynamic Client Registration, so agentgateway's
# authentik adapter answers MCP clients' registration with this client ID, and
# checks it as the token audience.
resource "authentik_provider_oauth2" "agentgateway_mcp" {
  name               = "agentgateway MCP"
  client_id          = "agentgateway"
  client_type        = "public"
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # The gateway verifies tokens against this app's JWKS (RS256).
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  # MCP clients listen on a random localhost port for the OAuth callback.
  allowed_redirect_uris = [
    { matching_mode = "regex", redirect_uri_type = "authorization", url = "^http://localhost:[0-9]+/.*$" },
    { matching_mode = "regex", redirect_uri_type = "authorization", url = "^http://127\\.0\\.0\\.1:[0-9]+/.*$" },
  ]
  # groups: the gateway's mcpAuthorization rules match on group names
  # (homelab-admins, per-app *-admins; created by hand, not in IaC).
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    authentik_property_mapping_provider_scope.groups.id,
    data.authentik_property_mapping_provider_scope.offline_access.id,
  ]
}

resource "authentik_application" "agentgateway_mcp" {
  name              = "agentgateway MCP"
  slug              = "agentgateway"
  protocol_provider = authentik_provider_oauth2.agentgateway_mcp.id
}

# Login to agentgateway's own UI; only homelab-admins get past it.
resource "authentik_provider_oauth2" "agentgateway_ui" {
  name               = "agentgateway UI"
  client_id          = "agentgateway-ui"
  client_secret      = var.agentgateway_ui_client_secret
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  signing_key        = data.authentik_certificate_key_pair.self_signed.id
  grant_types        = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://mcp-admin.${var.domain}/oauth/callback" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    authentik_property_mapping_provider_scope.groups.id,
  ]
}

resource "authentik_application" "agentgateway_ui" {
  name              = "MCP Gateway"
  slug              = "agentgateway-ui"
  protocol_provider = authentik_provider_oauth2.agentgateway_ui.id
  meta_launch_url   = "https://mcp-admin.${var.domain}/ui"
}

# What Coder workspaces call the lab models (mcp.<domain>/llm) with: each user links it once in
# Coder (external auth "authentik", coder.container.tftpl), Coder keeps and refreshes the token,
# and the workspace's llm-auth-proxy adds it to every request. mcpgw checks it against this app
# (issuer, audience coder-llm, groups). Confidential: only Coder's server holds the secret.
resource "authentik_provider_oauth2" "coder_llm" {
  name               = "Coder lab models"
  client_id          = "coder-llm"
  client_type        = "confidential"
  client_secret      = var.coder_llm_client_secret
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # mcpgw verifies the access tokens against this app's JWKS (RS256).
  signing_key = data.authentik_certificate_key_pair.self_signed.id
  grant_types = ["authorization_code", "refresh_token"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://dev.${var.domain}/external-auth/authentik/callback" },
  ]
  # groups: mcpgw's /llm rule; offline_access: the refresh token Coder renews the link with.
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    authentik_property_mapping_provider_scope.groups.id,
    data.authentik_property_mapping_provider_scope.offline_access.id,
  ]
}

resource "authentik_application" "coder_llm" {
  name              = "Coder lab models"
  slug              = "coder-llm"
  protocol_provider = authentik_provider_oauth2.coder_llm.id
  meta_hide         = true
}

# Same gate as Coder itself: only coder-users can link.
resource "authentik_policy_binding" "coder_llm_users" {
  target = authentik_application.coder_llm.uuid
  policy = authentik_policy_expression.coder_users.id
  order  = 0
}

# ── Local AI (forward auth) ────────────────────────────────────────────────────

# llama-server's web UI on infer01 (ai.<zone>) has no login of its own: proxy01 asks
# Authentik's embedded outpost about every request (`authentik_forward_auth` on the vhost,
# files/proxy/vhost.conf.tftpl). forward_single: the outpost knows the app by external_host.
resource "authentik_provider_proxy" "ai_engine" {
  name               = "local-ai"
  mode               = "forward_single"
  external_host      = "https://ai.${var.zone}"
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  # The UI is a single page polling the API: an expired session turns its fetches into login
  # redirects it can't follow, so a working day's session rather than the 10-minute default.
  access_token_validity = "hours=12"
}

resource "authentik_application" "ai_engine" {
  name              = "Local AI"
  slug              = "local-ai"
  protocol_provider = authentik_provider_proxy.ai_engine.id
  meta_launch_url   = "https://ai.${var.zone}/"
}

# Only homelab-admins: the UI loads and unloads models. Same shape as coder-users: the
# group is made by hand, checked by name at login, and nobody gets in until it exists.
resource "authentik_policy_expression" "homelab_admins" {
  name       = "homelab-admins only"
  expression = "return ak_is_group_member(request.user, name=\"homelab-admins\")"
}

resource "authentik_policy_binding" "ai_engine_admins" {
  target = authentik_application.ai_engine.uuid
  policy = authentik_policy_expression.homelab_admins.id
  order  = 0
}

# The embedded outpost (in the authentik server; no container socket, so the only outpost).
# Its provider list is shared: the attachment adds this one provider without owning the rest.
data "authentik_outpost" "embedded" {
  name = "authentik Embedded Outpost"

  depends_on = [module.authentik, module.proxy]
}

resource "authentik_outpost_provider_attachment" "ai_engine" {
  outpost           = data.authentik_outpost.embedded.id
  protocol_provider = authentik_provider_proxy.ai_engine.id
}

# ── Proxmox ────────────────────────────────────────────────────────────────────

# Read-only login to Proxmox (the realm and its rights: proxmox_viewers.tf). Proxmox sends the
# address it was opened at, without a path, as the redirect.
resource "authentik_provider_oauth2" "proxmox" {
  name               = "Proxmox"
  client_id          = "proxmox"
  client_secret      = var.proxmox_oidc_client_secret
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  signing_key        = data.authentik_certificate_key_pair.self_signed.id
  grant_types        = ["authorization_code"]
  allowed_redirect_uris = [
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://proxmox.${var.domain}" },
    { matching_mode = "strict", redirect_uri_type = "authorization", url = "https://proxmox.${var.zone}" },
  ]
  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.email.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    authentik_property_mapping_provider_scope.groups.id,
  ]
}

resource "authentik_application" "proxmox" {
  name              = "Proxmox"
  slug              = "proxmox"
  protocol_provider = authentik_provider_oauth2.proxmox.id
  meta_launch_url   = "https://proxmox.${var.domain}"
}

# ── Who may open what ──────────────────────────────────────────────────────────

# Authentik lets every account into an app with no policy, so every app needs one: here, or its
# own binding above (Coder, Coder lab models, Local AI). One opt-in group per app, plus
# homelab-admins where it's listed. Same shape as coder-users: groups are made by hand and
# checked by name at login, so a group that doesn't exist yet lets nobody in.
locals {
  app_access = {
    actual        = { app = authentik_application.budget.uuid, groups = ["actual-users", "homelab-admins"] }
    mealie        = { app = authentik_application.mealie.uuid, groups = ["mealie-users", "homelab-admins"] }
    freshrss      = { app = authentik_application.freshrss.uuid, groups = ["freshrss-users", "homelab-admins"] }
    forgejo       = { app = authentik_application.forgejo.uuid, groups = ["forgejo-users", "homelab-admins"] }
    immich        = { app = authentik_application.immich.uuid, groups = ["immich-users", "homelab-admins"] }
    nextcloud     = { app = authentik_application.nextcloud.uuid, groups = ["nextcloud-users", "homelab-admins"] }
    anamnesis     = { app = authentik_application.anamnesis.uuid, groups = ["anamnesis-users", "homelab-admins"] }
    homeassistant = { app = authentik_application.homeassistant.uuid, groups = ["homeassistant-users", "homelab-admins"] }
    mcp           = { app = authentik_application.agentgateway_mcp.uuid, groups = ["mcp-users", "homelab-admins"] }
    mcp_ui        = { app = authentik_application.agentgateway_ui.uuid, groups = ["homelab-admins"] }
    proxmox       = { app = authentik_application.proxmox.uuid, groups = ["proxmox-viewers"] }
  }
}

resource "authentik_policy_expression" "app_access" {
  for_each   = local.app_access
  name       = "app access: ${each.key}"
  expression = "return ${join(" or ", [for g in each.value.groups : "ak_is_group_member(request.user, name=\"${g}\")"])}"
}

resource "authentik_policy_binding" "app_access" {
  for_each = local.app_access
  target   = each.value.app
  policy   = authentik_policy_expression.app_access[each.key].id
  order    = 0
}
