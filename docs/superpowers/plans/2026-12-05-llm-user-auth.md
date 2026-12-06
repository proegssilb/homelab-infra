# `/llm` user auth (and the updates it needs) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** mcpgw's `/llm/v1` routes authenticate the Coder *user* with an Authentik token instead of the workspace's Coder agent token, after bringing Authentik, agentgateway and Coder up to date.

**Architecture:** Coder holds each user's Authentik token as an external-auth link (`authentik`) and refreshes it server-side. In each workspace a small localhost proxy asks Coder's agent API for the current token and adds it to every request to `mcp.<domain>/llm`; Kilo Code and code-server point at that proxy. agentgateway checks the token with `jwtAuth` on `llm.policies`, authorizes by Authentik group, and logs the user; coder-authz is removed.

**Tech Stack:** OpenTofu (bpg/proxmox, goauthentik/authentik, coder/coder template), bootc VMs pushed by `modules/bootc_vm`, agentgateway (standalone config), Coder, Authentik, Python 3 stdlib (proxy, tests: `unittest`).

**Spec:** No separate spec. The rules are CLAUDE.md "MCP auth and policy" (branch `worktree-mcpgw-cleanup`) and the decisions below, agreed with the user on 2026-12-04/05.

Decisions (verified facts in parentheses):
- Every LLM call authenticates a user through Authentik; a workspace token never stands in for it.
- New **confidential** Authentik client `coder-llm` for Coder's external auth (not a reuse of the public `agentgateway` client).
- Coder external-auth provider id `authentik`, custom type (Coder v2.38.6 source: custom types with explicit URLs accepted; `/api/v2/workspaceagents/me/external-auth?id=…` refreshes an expired token with the stored refresh token; returns `{"url": …}` with no token when the user must link again).
- agentgateway `llm.policies.jwtAuth` works (v1.7.0, run locally 2026-12-05: no token / wrong `aud` → 401, valid → passes, `jwt.preferred_username` in the access log).
- Authentik defaults: access token 10 min, refresh token 30 days, issuer per provider `https://auth.<domain>/application/o/<slug>/`.
- Who may use the models after the change = who could before: members of Authentik group `coder-users` (made by hand). No per-model narrowing in this plan.

## Global Constraints

- Authentik upgrades go one major at a time: this plan stops at **2026.8.7**; 2026.11 is a later item.
- The authentik Tofu provider's minor stays in step with the server (`versions.tf` comment): `~> 2026.8.0` with server 2026.8.x.
- Coder: **v2.39.5** (stable channel since 2026-12-01). Not 2.40 (mainline, breaking changes).
- agentgateway: **v1.8.1**. Images pinned by digest, as now.
- Before bumping Coder or Authentik: a dump on their Postgres (`systemctl start homelab-pg-dump@postgres` on coderdb; on authentik the module's `pg_dumps` unit), per the comment in `coder.tf`.
- No secret values in the repo, state, logs or this plan; new secret = Bitwarden item `coder/coder_llm_client_secret`, created with `scripts/bw-run -- scripts/bw-generate.py coder/coder_llm_client_secret`.
- `just bootstrap` must still work from an empty cluster: ordering by references/`depends_on`, never by "it already exists".
- Commands run from the worktree: `cd <worktree>/infra && just --dotenv-path <worktree>/.env plan` (symlink `.env` and `infra/tofu/terraform.tfvars` from the main checkout first, one `ln -s` per file).
- Commit per task; push to Forgejo (`origin`) only, never GitHub; never push to `main`.

## Review Focus

- **Idle > 30 days:** the refresh token is gone, Coder answers with a link URL. Kilo must show a message naming that URL, not a bare connection error → `test_unlinked_user_gets_401_with_link_url` (Task 5).
- **Token expires between requests of one session (10 min):** the first request after expiry must succeed without user action → `test_refetches_token_after_upstream_401` (Task 5).
- **Streaming responses (SSE) through the proxy:** chunks must reach the client as they arrive, not after the stream ends → `test_streams_chunks_incrementally` (Task 5).
- **Workspace rebuild rotates the agent token:** the proxy must pick up the new token → setup commands restart the proxy after rewriting `/opt/coder-agent/env` (Task 6, Step 3).
- **Bootstrap from empty:** agentgateway refuses to start if the JWKS fetch fails, so mcpgw's push must come after the `coder-llm` Authentik app exists → `depends_on` + bootstrap-order check (Task 7, Step 4).

---

## Step 0: updates

### Task 1: Authentik 2026.5.8 → 2026.8.7

**Files:**
- Modify: `infra/tofu/authentik.tf:10` (`authentik_image`)
- Modify: `infra/tofu/versions.tf:11` (authentik provider)

- [ ] **Step 1:** Look up the `ghcr.io/goauthentik/server:2026.8.7` digest (`skopeo inspect docker://ghcr.io/goauthentik/server:2026.8.7 | jq -r .Digest`) and the newest `goauthentik/authentik` provider 2026.8.x (registry; 2026.8.2 seen on 2026-12-05).
- [ ] **Step 2:** Set `authentik_image = "ghcr.io/goauthentik/server:2026.8.7@sha256:<digest>"` and provider `version = "~> 2026.8.0"`; `tofu -chdir=tofu init -upgrade` via just's dotenv.
- [ ] **Step 3:** Dump first: on the authentik VM, `sudo systemctl start homelab-pg-dump@authentik-postgres` (unit name: check `systemctl list-units 'homelab-pg-dump@*'`); expect a fresh file in `/var/lib/authentik/pg_dumps`.
- [ ] **Step 4:** `just plan`. Expected: only the authentik VM's push (and the provider upgrade) changes; no authentik_* resource replaced.
- [ ] **Step 5:** `just cluster-up` (or a targeted apply of `module.authentik`). Verify: `curl -s https://auth.<domain>/application/o/coder/.well-known/openid-configuration | jq -r .issuer` starts with `https://` (2026.8 honours forwarded headers only from trusted proxies; the default list covers the lab's private range, which this checks); log in to Coder and one other app through Authentik.
- [ ] **Step 6:** `just plan` again. Expected: no changes (provider and server agree).
- [ ] **Step 7:** Commit `chore(authentik): 2026.8.7 and provider ~> 2026.8`.

### Task 2: agentgateway 1.7.0 → 1.8.1

**Files:**
- Modify: `infra/tofu/mcpgw.tf:20` (`mcpgw_image`)
- Modify: `infra/tofu/files/mcpgw/config.yaml.tftpl` (only if Step 3 shows it's needed)
- Modify: `infra/tofu/files/mcpgw/llm_logs.py`, `test_llm_logs.py` (only if Step 4 shows a schema change)

- [ ] **Step 1:** Digest of `cr.agentgateway.dev/agentgateway:v1.8.1`.
- [ ] **Step 2:** Render the current config locally (`tofu -chdir=tofu console` → `templatefile("files/mcpgw/config.yaml.tftpl", local.mcpgw_config)`, secrets as dummy env) and run it in v1.8.1 with podman (the 2026-12-05 test kit pattern: config + JWKS file in a dir mounted at `/config`). Expected: starts; unknown fields under `backendAuth` now fail startup, so a clean start is the check.
- [ ] **Step 3:** 1.8 makes `agentgateway.user` default to `jwt.email`. Add `config.standardAttributes.user: 'jwt.preferred_username'` so the request log and UI keep naming users the way the access log does; rerun Step 2 and confirm a request's DB-log row carries the username.
- [ ] **Step 4:** Point a 1.8.1 container with `logging.database` at a temp dir, send one LLM request (fake upstream), and compare `sqlite3 requests.db .schema` with the fixture in `test_llm_logs.py`. If columns changed, update the fixture first (failing test), then `llm_logs.py`; `python3 -m unittest test_llm_logs` from `files/mcpgw` → OK.
- [ ] **Step 5:** Set the new digest; `just plan` → only mcpgw's push changes; apply; `sudo python3 /etc/mcpgw/llm_logs.py sessions` on mcpgw lists sessions; Kilo in a workspace still answers.
- [ ] **Step 6:** Commit `chore(mcpgw): agentgateway 1.8.1`.

### Task 3: Coder v2.38.6 → v2.39.5

**Files:**
- Modify: `infra/tofu/coder.tf:16` (`coder_image`)

- [ ] **Step 1:** Digest of `ghcr.io/coder/coder:v2.39.5`; read its release notes for anything touching external auth, OIDC or templates (none seen on 2026-12-05 for 2.38.x–2.39.x).
- [ ] **Step 2:** Dump on coderdb: `sudo systemctl start homelab-pg-dump@postgres`; expect a fresh dump on its data disk.
- [ ] **Step 3:** Set the digest; `just plan` → only coder's push changes; apply.
- [ ] **Step 4:** Verify: `https://dev.<domain>` login works; the push log shows the template unchanged or pushed OK; start an existing workspace and open code-server.
- [ ] **Step 5:** Commit `chore(coder): v2.39.5`.

---

## The `/llm` change

### Task 4: Authentik client `coder-llm` and Coder's external-auth provider

**Files:**
- Modify: `infra/tofu/authentik_apps.tf` (new provider + application, after `agentgateway_ui`)
- Modify: `infra/tofu/variables.tf` (new `coder_llm_client_secret`, sensitive)
- Modify: `infra/secrets.env.map` (`TF_VAR_coder_llm_client_secret=coder/coder_llm_client_secret`)
- Modify: `infra/tofu/coder.tf` (secret push), `infra/tofu/files/coder/coder.container.tftpl` (env + Secret line)

**Interfaces:**
- Produces: Authentik app slug `coder-llm`, client id `coder-llm`, issuer `https://auth.<domain>/application/o/coder-llm/`, JWKS `…/coder-llm/jwks/`, token `aud` = `coder-llm`, `groups` claim present. Coder external-auth id `authentik`.

- [ ] **Step 1:** Create the secret: `scripts/bw-run -- scripts/bw-generate.py coder/coder_llm_client_secret` (prints the item name only).
- [ ] **Step 2:** `authentik_provider_oauth2.coder_llm`: `client_id = "coder-llm"`, `client_type = "confidential"`, `client_secret = var.coder_llm_client_secret`, `grant_types = ["authorization_code", "refresh_token"]`, `signing_key` = the self-signed pair (as the others), strict redirect `https://dev.${var.domain}/external-auth/authentik/callback`, property mappings openid, email, profile, `groups`, offline_access. `authentik_application.coder_llm` slug `coder-llm`, bound to the existing `coder_users` policy (a second `authentik_policy_binding` on this app) so only `coder-users` can link.
- [ ] **Step 3:** Coder Quadlet env: `CODER_EXTERNAL_AUTH_0_ID=authentik`, `_TYPE=authentik`, `_CLIENT_ID=coder-llm`, `_AUTH_URL=https://auth.${domain}/application/o/authorize/`, `_TOKEN_URL=…/application/o/token/`, `_VALIDATE_URL=…/application/o/userinfo/`, `_REVOKE_URL=…/application/o/revoke/`, `_SCOPES=openid profile email groups offline_access`, `_DISPLAY_NAME=Authentik (lab models)`; `Secret=coder-llm-client-secret,type=env,target=CODER_EXTERNAL_AUTH_0_CLIENT_SECRET`; secret push from item `coder/coder_llm_client_secret` in `coder.tf` (same form as `coder_oidc_client_secret`).
- [ ] **Step 4:** `just lint` → clean; `just plan` → new Authentik provider/app/binding, coder push; apply.
- [ ] **Step 5:** Verify: in Coder, *Account → External authentication* shows "Authentik (lab models)"; linking completes. From an existing workspace: `curl -s -H "Coder-Session-Token: $CODER_AGENT_TOKEN" "$CODER_URL/api/v2/workspaceagents/me/external-auth?id=authentik" | jq 'has("access_token")'` → `true`; decode the token's payload (no signature check needed): `aud == "coder-llm"`, `groups` contains `coder-users`, `preferred_username` set. Print claims, never the token.
- [ ] **Step 6:** Commit `feat(coder): Authentik external auth for the lab models`.

### Task 5: Workspace token proxy `llm_auth_proxy.py`

**Files:**
- Create: `infra/tofu/files/coder/proxmox-vm/llm_auth_proxy.py`
- Create: `infra/tofu/files/coder/llm_auth_proxy_test.py` (outside the template dir, so it isn't pushed to Coder)

**Interfaces:**
- Produces: a stdlib-only script, run as `python3 -I llm_auth_proxy.py`, env: `CODER_URL`, `CODER_AGENT_TOKEN`, `UPSTREAM` (origin, e.g. `https://mcp.<domain>`), `LISTEN_PORT` (default `4141`), `EXTERNAL_AUTH_ID` (default `authentik`), `TOKEN_TTL_SECONDS` (default `60`). Listens on `127.0.0.1` only. Forwards any method and path unchanged to `UPSTREAM`; sets `Authorization: Bearer <token>`, drops the client's `Authorization` and `x-api-key`.
- Functions: `fetch_token(coder_url: str, agent_token: str, auth_id: str, timeout: float = 10) -> str` (raises `NeedsLink(url: str)` when the response has `url` and no `access_token`; raises `CoderUnavailable` on connection errors or 5xx); `class TokenCache(fetch: Callable[[], str], ttl: float)` with `get() -> str` and `invalidate() -> None`.
- Answers: upstream status/body streamed through; `NeedsLink` → 401 JSON `{"error": {"message": "Link Authentik in Coder first: <url>"}}` (OpenAI error shape, so Kilo shows it); `CoderUnavailable` → 503 JSON same shape; upstream 401 → invalidate cache, refetch, retry the request once.

- [ ] **Step 1: Write the failing tests** (fake Coder and fake upstream as `http.server` threads on ephemeral ports):
  - `test_injects_user_token_and_strips_client_key`: client sends `Authorization: Bearer workspace-junk` and `x-api-key: k`; upstream sees exactly `Authorization: Bearer tok-1` and no `x-api-key`; fake Coder saw header `Coder-Session-Token: agent-tok` and query `id=authentik`.
  - `test_token_cached_between_requests`: two requests → fake Coder called once.
  - `test_refetches_token_after_upstream_401`: upstream answers 401 to `tok-1`, 200 to `tok-2`; client gets 200; Coder called twice.
  - `test_unlinked_user_gets_401_with_link_url`: Coder returns `{"url": "https://dev.example/external-auth/authentik"}`; client gets 401 and the body's `error.message` contains that URL.
  - `test_coder_unreachable_gives_503`: `CODER_URL` points at a closed port; client gets 503 within 15 s.
  - `test_streams_chunks_incrementally`: upstream writes `data: 1\n\n`, flushes, waits 1 s, writes `data: 2\n\n`; the client reads the first chunk in < 0.5 s.
  - `test_body_passed_through_intact`: a 3 MiB JSON body arrives upstream byte-identical.
- [ ] **Step 2:** Run `python3 -m unittest llm_auth_proxy_test` from `infra/tofu/files/coder` → FAIL (module missing).
- [ ] **Step 3:** Implement `llm_auth_proxy.py` with the interfaces above (`ThreadingHTTPServer`, `http.client` to upstream; stream with `read1`/chunked writes; the request body is read fully before forwarding, so the 401 retry can resend it).
- [ ] **Step 4:** Run the tests → OK (7 tests).
- [ ] **Step 5:** Commit `feat(coder): workspace proxy that adds the user's Authentik token to lab-model calls`.

### Task 6: Template wiring

**Files:**
- Modify: `infra/tofu/files/coder/proxmox-vm/main.tf` (external auth data source, Kilo and code-server configs, setup commands)
- Modify: `infra/tofu/coder.tf:75` (push `llm_auth_proxy.py` into `/etc/coder/templates/proxmox-vm/`)

**Interfaces:**
- Consumes: Task 4's external-auth id `authentik`; Task 5's script and env names.

- [ ] **Step 1:** `data "coder_external_auth" "authentik" { id = "authentik" }` (only when `var.llm_base_url != ""`), so the workspace page asks the user to link.
- [ ] **Step 2:** Kilo's `baseURL` and code-server's `url` become `http://127.0.0.1:4141${<path of var.llm_base_url>}` (e.g. `/llm/v1`); both `apiKey` values become the literal `"set-by-llm-auth-proxy"` (no token in either file any more; keep them 0600 anyway).
- [ ] **Step 3:** Setup commands (inside the existing `var.llm_base_url != ""` list): install the script to `/opt/llm-auth-proxy/llm_auth_proxy.py` (base64 like the other files), write `/etc/systemd/system/llm-auth-proxy.service` (`User=coder`, `EnvironmentFile=/opt/coder-agent/env`, `Environment=CODER_URL=<data.coder_workspace.me.access_url> UPSTREAM=<scheme+host of var.llm_base_url>`, `ExecStart=/usr/bin/python3 -I /opt/llm-auth-proxy/llm_auth_proxy.py`, `Restart=always`), `daemon-reload`, `enable`, and `restart` it **after** the line that rewrites `/opt/coder-agent/env`.
- [ ] **Step 4:** `coder.tf`: add `{ path = "/etc/coder/templates/${local.coder_template}/llm_auth_proxy.py", content = file(...) }`. Template reads it with `file("${path.module}/llm_auth_proxy.py")`.
- [ ] **Step 5:** `just lint` → clean. Commit `feat(coder): lab models through the workspace's token proxy`. (Applied together with Task 7.)

### Task 7: mcpgw checks the user, not the workspace

**Files:**
- Modify: `infra/tofu/files/mcpgw/config.yaml.tftpl` (`llm.policies`, access-log fields, comments)
- Modify: `infra/tofu/mcpgw.tf` (`mcpgw_config` values, coder-authz removal, `depends_on`)
- Delete: `infra/tofu/files/mcpgw/coder_authz.py`, `infra/tofu/files/mcpgw/coder-authz.container.tftpl`
- Modify: `infra/tofu/files/mcpgw/agentgateway.container.tftpl` (drop `coder-authz.service` from Wants/After)
- Modify: `CLAUDE.md` (mcpgw line, "MCP auth and policy" paragraph), memory notes `local_llm_goal_replace_claude`, `ollama_log_xff_quirk`, `mcp_auth_policy_framework` (gap closed)

**Interfaces:**
- Consumes: Task 4's issuer/JWKS/audience; Task 6's proxy.

- [ ] **Step 1:** `llm.policies`: replace `extAuthz` with `jwtAuth` (`mode: strict`, `issuer: ${authentik_url}/application/o/${llm_client_id}/`, `audiences: [${llm_client_id}]`, `jwks.url: ${authentik_url}/application/o/${llm_client_id}/jwks/`) and `authorization.rules: ['"${llm_group}" in jwt.groups']`; new `mcpgw_config` keys `llm_client_id = "coder-llm"`, `llm_group = "coder-users"`. Drop `coder_agent` from the access log; keep `user`/`groups`. Requests keep stripping the caller's `authorization` before Ollama, as now.
- [ ] **Step 2:** Test locally with the 1.8.1 image and the test-kit pattern (local JWKS file in place of the URL): no token → 401; token without `coder-users` → refused (403 expected; record the status 1.8.1 actually returns); valid → passes auth; DB log row and access log carry `preferred_username`.
- [ ] **Step 3:** Remove coder-authz from `files`, and add to `run` (idempotent, for VMs that had it): `systemctl stop coder-authz.service || true`, `rm -f /etc/containers/systemd/coder-authz.container /etc/mcpgw/coder_authz.py`, before `systemctl daemon-reload`.
- [ ] **Step 4:** `module "mcpgw"`: `depends_on = [authentik_application.coder_llm]` (agentgateway won't start without the JWKS). Check `just plan` shows no cycle; proxy01 names mcpgw by DNS only, so none is expected.
- [ ] **Step 5:** `just plan` → mcpgw push and Coder push (Tasks 6+7) change; apply both in one `just cluster-up`. Existing workspaces break until updated: update and restart each workspace from Coder's UI.
- [ ] **Step 6:** Verify end to end: in a restarted workspace, Kilo answers with `qwen3.8-flash-next`; `journalctl -u llm-auth-proxy` shows no errors; on mcpgw the access log line for that request has `user="<your username>"`; `systemctl status coder-authz` → not found; a `curl` to `https://mcp.<domain>/llm/v1/models` with the old agent token → 401.
- [ ] **Step 7:** Update CLAUDE.md (mcpgw line: callers present a user's Authentik token through the workspace proxy; remove "known gap") and the three memory notes. Commit `feat(mcpgw): /llm authenticates the Authentik user; coder-authz removed`.
