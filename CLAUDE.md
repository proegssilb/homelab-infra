# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

All `just` commands run from `infra/`. Environment variables must be loaded first (see below).

```bash
# Plan / apply infra/tofu (one state: every VM, cluster settings, Coder's Proxmox objects,
# the Authentik apps)
just plan
just cluster-up

# Full day-1 bootstrap (Garage on blade02 → one tofu apply)
just bootstrap

# Garage on blade02 (Ansible, bootstrap group); run before tofu init
just garage

# Ansible: blade02 (site.yml; same as `just garage`) and the hypervisors' observability
just tune blade02
just tune-hypervisors [limit]

# Validate (tofu validate, ansible syntax-check) + advisory linters
just lint

# Tear down everything Tofu manages
just destroy

# A bootc VM's fresh OS, keeping its data disks (docs/bootc-vm-operations.md)
scripts/reinstall-os.py <vmid>
```

### Environment setup

Before running any command, source the env file:

```bash
source .env                                         # from repo root
```

The `.env` file (gitignored) holds URLs and other non-secret settings (endpoints, `GARAGE_ENDPOINT`).
Credentials (Proxmox/Authentik tokens, Garage keys, sensitive `TF_VAR_*`) come from Bitwarden:
every Tofu and Ansible recipe in the justfile runs through `scripts/bw-run --env-map
secrets.env.map`, which shows a GUI unlock dialog naming the calling process chain (terminal
prompt when there's no display) and keeps the vault unlocked for 15 minutes after the last use
(kernel keyring, `BW_RUN_TIMEOUT`). `just bw-lock` locks it at once. `secrets.env.map` lists
env var → item name only (folder `homelab`).

**Agents must never read secret values**: don't `cat`/`grep`/`head` `.env` or
`bw get` output. `*.tfvars` may be read (allowed by the user, 2026-11-28): they hold no secrets, since
every sensitive Tofu variable comes only from Bitwarden (`secrets.env.map`, `TF_VAR_*`). Never put a
secret in a tfvars file. `secrets-to-bitwarden.py` (moves secrets into Bitwarden) prints item names only; use its
`--dry-run` / `--check` modes.

### Adding a new secret

A random one goes straight into Bitwarden without being shown:
`scripts/bw-run -- scripts/bw-generate.py <scope>/<name>` (`--hex`, `--bytes N`). A given one (an API
key, a client secret) is added in Bitwarden by hand. Then name it where it's used: a bootc VM's push
(`secrets` in its `tofu/<vm>.tf`), or an env var in `infra/secrets.env.map` for Tofu
(`TF_VAR_*`) and blade02's Ansible (read with `lookup('ansible.builtin.env', ...)`).

### Git remotes

Forgejo (`minifig/homelab-infra` on `code.<domain>`) is the primary remote and the only place to
push. GitHub is a publish-only push mirror (Forgejo pushes to it over SSH with a deploy key, every
8 hours: GitHub lags Forgejo by up to that). Never push to GitHub directly and never pull the repo from GitHub as a workaround: a Forgejo
outage is an incident to fix, not to route around. CI runs on Forgejo Actions (runner01, podman's Docker API) from
`.forgejo/workflows/`. There are no GitHub workflows (Forgejo would run `.github/workflows/` when
`.forgejo/workflows/` is missing).

## Architecture

### Ergonomics affordances
- `just bootstrap` must always succeed in creating the entire lab from nothing an empty Proxmox cluser. Ordering issues that are hidden behind "existing state means you can shortcut" are a bomb that will explode in DR scenarios, the one time when you don't want issues.

### Responsibility split

**OpenTofu** creates every VM and configures it. VMs boot the shared bootc image
(`images/bootc-base`: the OS and the agents every VM runs); Tofu pushes each VM's config, Quadlets
and Bitwarden secrets over SSH (`modules/bootc_vm`, `scripts/push-vm.py`). Apps run as containers
from public images or `images/apps/` (all but ai-engine have a `test.sh`,
which CI runs before it pushes the image).
**Ansible** is left with what Tofu can't create: blade02 (the bootstrap node, needed before any
state exists) and the hypervisors' observability. The user is leaning away from Ansible: don't add
roles; new work goes in Tofu and the images.

### Tofu state

`infra/tofu/` is one state (Garage S3 backend, key `lab/terraform.tfstate`: the key predates the
merge of the lab, platform and pets states on 2026-11-30). `just bootstrap` applies it once, after
Garage; ordering inside it is by references and `depends_on`, never by "it already exists".
Authentik apps (`authentik_apps.tf`) are created in the same apply as the authentik VM: the provider
doesn't need the server when it's configured, the token is Bitwarden `env/AUTHENTIK_TOKEN` (which
authentik's push installs), and the lookups `depends_on` the authentik and proxy01 VMs, so on an empty
cluster they're read after both are up. Side effect: an apply that re-runs either VM's push shows
the apps' flow references as "known after apply" (they resolve to the same values).

| What | VMIDs | Where |
|------|-------|-------|
| VMs  | `.<VMID>` = last octet, outside the DHCP pool (`.20–.99`) | Every VM, as a bootc VM (`modules/bootc_vm`): actual (107), mealie (108), freshrss (109), searxng (111), ittools (112), immich (110), anamnesis (113), homeassistant (114), homepage (115), nextcloud (103), pg01 (221, the shared PostgreSQL), coder (116), coderdb (120, Coder's PostgreSQL), mcpgw (119, the MCP gateway), egress01 (117, on the agentsvc VNet), runner01 (118, CI), infer01 (121, the GPU VM: off until its cutover, tfvar `infer01`), forgejo (106, git + registry + packages), proxy01 (200, the reverse proxy), tsrouter01/02 (201/202, Tailscale subnet routers), obs01 (210, Prometheus + Alertmanager), obs02 (211, Loki + syslog intake), obs03 (212, Grafana), authentik (220), garage-apps (222), aptcache01 (230), dns01 (240), canary01 (241). Also the backup pools (`main.tf`), the `coder` SDN zone and its VNets (`sdn.tf`). Tagged `bootc`. |
| Not VMs | none | Cluster settings: the cluster firewall (`proxmox_firewall.tf`), the metrics server (`proxmox_metrics.tf`). Authentik apps (`authentik_apps.tf`). The hand-made ollama VM's firewall (`ollama_firewall.tf`) |
| Coder | 903 | Coder's Proxmox objects (`coder_proxmox.tf`: coder@pve, roles, the `coder` pool, workspace template VM 903) |
| (not in Tofu) | 1000–1999 | Coder workspace VMs, created by Coder (template in `tofu/files/coder/proxmox-vm/`), fenced to the `coder` Proxmox pool, tagged `coder_workspace`. Never allocate these IDs to lab VMs. |
| (not in Tofu) | 2000–2999 | Reserved, unused. Briefly held "holder" VMs for bootc data disks (retired 2026-11-28: data disks are now the VMs' own). Don't allocate. |

Modules: `tofu/modules/bootc_vm` (every lab VM) and `tofu/modules/vm_firewall` (a VM's Proxmox
firewall: inbound DROP plus admin SSH, the node_exporter scrape and the caller's rules).

Not in any state, by exception: blade02, the hand-made ollama VM (100, on grunt; GPU-specific) and the
syncer LXC (101; its migration is pending). ollama and the Coder workspaces made before Phase 6 still
name the hand-made cephfs vendor snippet `snippets/userconfig.yaml`: keep it until they're gone
(Proxmox won't start a VM whose snippet is missing).

### VM networking (critical)

A lab VM's address is static: `cidrhost(subnet, vmid)`, so the VMID is the last octet, outside the
DHCP pool `.20–.99` (the module refuses one inside it). Its name is `<vm>.<lab zone>` on dns01
(`dns_a_record_set.bootc` in `dns01.tf`). MACs are deterministic from the VMID:
`02:00:00:00:<vmid/256 hex>:<vmid%256 hex>`. **Do not change a VM's VMID**: its address, MAC, DNS
record and every firewall rule naming it change with it. Coder workspaces use the same MAC scheme
with static addresses in the agents subnet (offset 10 from the VMID range).

### Ansible inventory

One static file, `inventory/hosts.yml`: blade02 (group `bootstrap`) and the Proxmox nodes (group
`hypervisors`). blade02 is a permanent management node that is NOT in any Tofu state.
`tofu/obs01.tf` reads this file too (scrape targets). There's no dynamic Proxmox inventory: no
VM is configured by Ansible, and the hand-made guests (ollama, syncer) are managed by hand.

### `site.yml` and `hypervisors.yml`

site.yml has one play, on blade02 (`bootstrap`). No OS baseline role: blade02 is a hand-built
pet. No vault: blade02's one secret (`garage_rpc_secret`) comes from
Bitwarden through the env map, so run Ansible through `just`.

- `hypervisors` (pxmx01–05, grunt; static in `inventory/hosts.yml`) → `hypervisors.yml` via `just tune-hypervisors [limit]`, observability only (Debian `prometheus-node-exporter`, `rsyslog` forwarding the journal + `/var/log/pve-firewall.log` to Alloy's syslog listener on obs02, Ceph mgr Prometheus module). Debian packages only, no PVE config touched. Kept out of `just bootstrap` because each node's `ansible` user (key login, passwordless sudo; `sudo` isn't installed on PVE by default) is created by hand.
- `bootstrap` (blade02 only) → node_exporter, alloy, garage, tofu_state_backup (off until `tofu_state_backup_enabled`; needs the backup NAS export), bootc_disk_mirror, iac_tools (just, OpenTofu, Ansible, the Bitwarden CLI on Node, keyutils: the `.tool-versions` pins, arm64 downloads checked against upstream checksums, under `/opt/iac-tools`), so blade02 can run every `just` recipe in DR. Its address is in lab `admin_sources`. Not provisioned: the checkout, `.env` and the SSH key for pushes (forward the workstation's agent)

### Lab VMs

Per-VM notes (each VM is `tofu/<vm>.tf`; config and helper scripts in `tofu/files/<vm>/`):

- proxy01 (VM 200, `tofu/proxy.tf`): nginx and certbot from public images (never one from `code.<domain>`, which it serves), the wildcard certificate by Cloudflare DNS-01 (issued on the push, renewed by a timer; a fresh OS issues a new one). Vhosts: `tofu/files/proxy/vhosts_*.yml` (placeholders `{{ homelab_domain }}`/`{{ lab_dns_zone }}`), rendered by Tofu, probed by obs01 and listed by homepage. Clients find it as `proxy.<domain>` (UniFi A record to `.200`; the older vhost names are UniFi CNAMEs to it). New vhost names go in the lab zone (`<name>.{{ lab_dns_zone }}`): dns01 gets their A record to proxy01 from the vhost list (`dns_a_record_set.vhost`), so no UniFi alias is made by hand; the one certificate covers `*.<domain>` and `*.<zone>`. Every older vhost also answers at the same label in the lab zone (listed second in `server_name`), except where the app pins its links or login callback to one host (code, nc, office, budget, tasks, dev, mcp, mcp-admin; the vhost file says why). The `<domain>` names are user-owned UniFi records: never change or remove them, and leave what points at them (base URLs, redirect URIs, launch URLs, homepage links, probes) on them. dns01 also has `proxy` and `graphite` in the lab zone. Five UniFi policies pin `.200`. A vhost with `authentik_forward_auth: true` gets Authentik's forward auth (nginx `auth_request` to the embedded outpost on authentik:9000, under the vhost's own `/outpost.goauthentik.io`) for apps with no login of their own; it needs an `authentik_provider_proxy` (forward_single, external_host = the vhost) attached to the embedded outpost in `authentik_apps.tf` (ai-engine's is the example). Single instance with HA restart, by decision (2026-11-29): a standby pair isn't worth keepalived's split-brain/flapping risk for ~46 s per update reboot; `for_each` keeps the door open (findings in `docs/bootc-lab-design.md`)
- obs01 (VM 210, `tofu/obs01.tf`): Prometheus, Alertmanager, blackbox, snmp, graphite and unpoller as Quadlets. Scrape inputs Tofu reads: `inventory/hosts.yml` (hypervisors, bootstrap) and proxy01's vhost lists (blackbox probes). snmp_exporter polls the UPS network cards (one per UPS) on the Management VLAN over SNMPv3, job `ups`; their addresses, per-card MIB module and the credentials are Bitwarden items (`obs_prometheus/...`), the SNMPv3 user is set by hand on each card, and UniFi "Lab: obs01 -> UPS cards SNMP" allows only obs01 -> the card addresses on UDP 161. Alert rules: `tofu/files/prometheus/rules/`; the push checks them and the configs with promtool/amtool before restarting anything. `fire.yml` = severity=critical, "needs a human, won't fix itself"; keep that bar. Alertmanager routes critical to the `fire` receiver, which posts to Discord (webhook: Bitwarden `obs_prometheus/alertmanager_discord_webhook_url`), and everything else to `null`
- obs02 (VM 211, `tofu/obs02.tf`): Loki, and Alloy's syslog listener that the hypervisors' rsyslog forwards to. obs03 (VM 212, `tofu/obs03.tf`): Grafana
- authentik (VM 220, `tofu/authentik.tf`): Authentik server + worker and its Postgres as Quadlets on a private Podman network, no container socket (embedded outpost only). The push recreates Tofu's `tofu-bootstrap` API token (Bitwarden `env/AUTHENTIK_TOKEN`) on a fresh database. Apps and providers stay in `tofu/authentik_apps.tf`, reached through `auth.<domain>`
- searxng (VM 111) and homepage (VM 115, `tofu/searxng.tf`, `homepage.tf`): searxng + Redis as Quadlets, settings rendered by Tofu, secret key from Bitwarden; homepage's rows come from proxy01's vhost lists (`local.proxy_vhosts_by_file`), so a new vhost shows up there on the next apply
- actual (VM 107, `tofu/actual.tf`): Actual Budget as a Quadlet, budget files on its data disk (`/var/lib/actual/data`), Authentik OIDC enforced (client secret from Bitwarden `actual/actual_budget_oidc_client_secret`)
- freshrss (VM 109) and mealie (VM 108, `tofu/freshrss.tf`, `mealie.tf`): databases on pg01 through `pg01.<lab zone>`, DB passwords (`all/<app>_db_pass`) and OIDC secrets from Bitwarden as Podman secrets. FreshRSS's DB settings live in `data/config.php`; the push re-points the host with `reconfigure.php`, so changing it here is enough. FreshRSS login is SSO only (`auth_type` `http_auth`, set by the same reconfigure): Apache's OIDC module hands FreshRSS the Authentik `preferred_username`, and a new user gets an account on first login
- anamnesis (VM 113, `tofu/anamnesis.tf`), replacing the LXC of the same VMID: the upstream image (ghcr, pinned by digest; later releases may only be on `code.<domain>`'s registry), database on pg01, blobs in Garage on garage-apps, secrets from Bitwarden as Podman secrets, the first admin from the tfvar `anamnesis_bootstrap_admin`. No data disk: nothing on it to keep
- homeassistant (VM 114, `tofu/homeassistant.tf`): HA, Zigbee2MQTT, Mosquitto and unbound (`images/apps/unbound`) as host-network Quadlets; the push runs `files/homeassistant/ha-setup.py` with HA stopped (configs onto the data disk, secrets from Bitwarden via `/run`, pinned hass-oidc-auth, `.storage/http` proxy trust = proxy01 only). Other custom components belong to HA's marketplace (no HACS). UniFi "Lab: Home Assistant -> Zigbee" pins `.114`. Bootc VMs have no `/etc/localtime`: use `TZ=` in Quadlets, never bind-mount it
- immich (VM 110, `tofu/immich.tf`): server, ML, valkey and its own PostgreSQL (Immich's image, pgvector; moved off pg01) as Quadlets on a private network. Photos on the 700G HDD data disk (`/var/lib/immich`), the database on a 20G SSD one (`/var/lib/immich_db`), nightly `pg_dumps` onto the HDD disk. `DB_VECTOR_EXTENSION=pgvector`: switching to VectorChord is a deliberate step, not something Immich should do on its own
- nextcloud (VM 103, `tofu/nextcloud.tf`): Nextcloud (`nc.<domain>`), its own Postgres, valkey and Collabora Online (`office.<domain>`, Nextcloud Office) as Quadlets on a private network; LAN-only, federation and phone-home apps disabled. Code/config and Postgres on a 20G SSD data disk (`/var/lib/nextcloud`), user files and nightly `pg_dumps` on a 200G HDD one (`/var/lib/nextcloud_files`). The push runs `files/nextcloud/nc-setup.py` (occ settings, apps, Collabora, the Authentik `user_oidc` provider); the local `admin` logs in at `/login?direct=1` (break-glass). Calendar/contacts not installed (user: maybe later, try with a test calendar first)
- forgejo (VM 106, `tofu/forgejo.tf`), same images and data disk as before bootc (100G HDD, `/var/lib/forgejo`: `data/` = Forgejo's /data with repos, packages, SSH host keys and `app.ini`; `postgres/` = its PostgreSQL 16, superuser `forgejo`): Forgejo and its Postgres as Quadlets on a private network, the `FORGEJO__*` settings in the Quadlet and the secrets as Podman secrets (`__FILE`). Images public only (codeberg, docker.io), never its own registry. The push (`files/forgejo/forgejo-setup.py`) keeps the Authentik OAuth source and registers the Actions runner's shared secret (`all/forgejo_runner_secret`). Nightly `pg_dumps` onto the data disk. VM firewall: 3000 and 2222 from proxy01 only; everyone else comes through `code.<domain>`
- runner01 (VM 118, `tofu/runner01.tf`), rebuilt fresh: forgejo-runner as a Quadlet driving the VM's podman through its Docker-compatible API (`podman.socket`, linked at `/run/docker.sock` so the runner can hand it to jobs), SELinux separation off between its containers (dedicated build box: nested podman, `/dev/kvm`), QEMU binfmt for arm64 registered at boot. The config is assembled on the VM from the shared secret (`all/forgejo_runner_secret`; its UUID is the secret's first 16 characters, so it never goes through Tofu). Workflows build through a pinned `docker-container` BuildKit builder (buildx's default driver needs Docker's own daemon)
- pg01 (VM 221, `tofu/pg01.tf`): the shared PostgreSQL for mealie, freshrss, anamnesis and homeassistant, the official `postgres` image as a host-network Quadlet, data on its 40G SSD data disk (`/var/lib/postgresql/data`), config/pg_hba pushed by Tofu (lab subnet only, scram, the superuser refused over TCP, self-signed TLS made once on the disk). Clients use `pg01.<lab zone>`. Roles and databases are created by the push from Bitwarden (`all/<app>_db_pass`, `files/postgres/pg-setup.py`, shared with coderdb), so a fresh bootstrap gets empty databases; a new app = an entry in `local.pg01_apps`. Nightly `pg_dumps` go to the backup NAS over NFS (tfvar `pg01_backup_nfs`, a pushed `var-lib-pg_backups.mount`; the dump unit requires the mount, so a NAS outage fails the dump and `PostgresBackupStale` fires instead of filling the OS disk). The UniFi backup-NAS NFS policy pins `.221`
- coderdb (VM 120, `tofu/coderdb.tf`): Coder's own PostgreSQL, pg01's pattern with the shared `files/postgres/` (dump/restore into the official image, data on its 20G SSD data disk, pg_hba = `coder` from Coder's /32 only, scram, TLS; Coder connects with `sslmode=require`). Nightly `pg_dumps` stay on the data disk, carried off-host by vzdump
- coder (VM 116, `tofu/coder.tf`), rebuilt fresh: all its state is in coderdb. Coder as a Quadlet (no DB, no container socket); secrets as Podman secrets from Bitwarden (`coder/*`, `all/coder_db_password`, `all/forgejo_keys_client_token`). The push (`files/coder/coder-setup.py`) creates the `coder-admin` Owner on a fresh database and logs in per run to push the workspace template (`files/coder/proxmox-vm/main.tf`, variables in `local.coder_template_vars`) only when it or its variables changed, so no token is stored anywhere. Authentik login, limited to members of the hand-made Authentik group `coder-users` by a policy in `authentik_apps.tf`; metrics on :2112. Workspace placement nodes: tfvar `coder_workspace_nodes`
- egress01 (VM 117, `tofu/egress01.tf`), rebuilt fresh on the `agentsvc` VNet at the VMID in the AgentSvc subnet (tfvar `agentsvc_network`; AgentSvc's DHCP pool is `.20–.99`): mitmproxy as a Quadlet for Coder workspaces (no TLS interception; refuses non-public destinations; destination allowlist `local.egress01_allowlist`, in shadow mode: misses are logged as "egress would refuse", not blocked) and the base image's chrony serving the workspace subnet (pushed `/etc/chrony.conf`), so workspaces need no internet NTP. Workspaces find it as `egress01.<lab zone>`
- mcpgw (VM 119, `tofu/mcpgw.tf`): agentgateway as a Quadlet (MCP gateway: Authentik login for MCP clients, per-tool CEL rules in `mcp_rules`, upstream servers in `mcp_targets`, both in `local.mcpgw_config`. Hybrid storage: the templated config file is the read-only baseline, servers/policies added in its UI live in SQLite on the VM, on its 5G SSD data disk (`/var/lib/agentgateway`), hence the backup pool; VM firewall: 3000/4001 from proxy01 only, 15020 (metrics, job `mcpgw`, dashboard "LLM gateway") from obs01). Request log: full LLM prompts/completions and MCP tool arguments in a separate SQLite (`config.logging.database`) on a 20G HDD disk (`/var/lib/agentgateway_logs`, `backup = false`: never in vzdump), pruned to 30 days by `mcpgw-prune-logs.timer`, never in Loki (the journald access log omits them); read it on the VM with `sudo python3 /etc/mcpgw/llm_logs.py sessions|session <id>|request <id>`. Also serves the lab's local models to Coder workspaces at `mcp.<domain>/llm/v1` (`llm` section, models in `llm_models`; an entry's optional `defaults`/`overrides` set request-body fields, e.g. `qwen4-fast` is qwen4 with `reasoning_effort: none` for editors' utility calls; `qwen3-embedding` is a CPU-only Ollama model): callers present their *user's* Authentik token (app `coder-llm`, `jwtAuth` on `llm.policies`, group `llm_group` = `coder-users`): each user links it once in Coder (external auth `authentik`), Coder refreshes it, and each workspace's `llm-auth-proxy` (`files/coder/proxmox-vm/llm_auth_proxy.py`, 127.0.0.1:4141, test next to it in `files/coder/`) fetches it from the agent API and adds it, so Pi, Kilo Code and code-server Chat hold no token; upstreams are ai-engine (github proegssilb/ai-engine, :11435 across both GPUs, keeping `qwen4` = Qwen4-35B-A3B loaded, 256k, one request at a time, so `qwen4-fast` queues behind an agent turn; `llm_virtual_models`, failover over several entries, is empty now) and Ollama (:11434, CPU only, embeddings) on the hand-managed ollama VM (VM 100 on grunt, not in tofu except its Proxmox firewall, `tofu/ollama_firewall.tf`: model ports from mcpgw only, ai-engine's management port :11436 from proxy01 only), and OpenRouter (`upstream = "openrouter"`, key Bitwarden `agentgateway_app/openrouter_api_key`) for the cloud comparison models `glm-fat`, `kimi-k3`, `deepseek-v4.1-flash` and the `OpenRouter/*` passthrough (any OpenRouter model, for experiments). The Coder template writes Pi's config (`~/.pi/agent/models.json`, template-owned; its keys merged into Pi's own `settings.json` by `pi_settings.py`, test `files/coder/pi_settings_test.py`) and Kilo Code's (`KILO_CONFIG`) pointing at that proxy, installs pinned Pi and gh releases (`local.release_tools`, SHA-256 checked) and two Pi extensions under `/opt/pi-packages`: `pi_lab_output_cap.ts` (a fixed `max_tokens` for the lab's models: Pi, like Kilo, shrinks it as the context fills, counting reasoning Qwen drops, and near a full window turns end cut off mid-thought) and the npm package pi-continuity (pinned; another turn after a cut-off turn, empty reply or dropped stream). And `issue-queue` (`files/coder/proxmox-vm/issue_queue.py`, test `files/coder/issue_queue_test.py`): run in a repo checkout, it works the open GitHub issues one at a time with `pi --mode json` (one named Pi session per issue, `--no-approve` so a repo's `.pi` never loads), then pushes to the gh login's fork and opens the PR itself; it refuses to run with gh logged in as the repo owner
- ollama VM (VM 100 on grunt, hand-managed, not in tofu but for `tofu/ollama_firewall.tf`): ai-engine (github proegssilb/ai-engine, `ai-engine.service`, config `/var/lib/ai-engine/config.toml`, store on the data disk under `/srv/ollama/ai-engine/store`) serves inference on :11435 (mcpgw only) and its web UI and model management on :11436 (`management_listen`), reached as `https://ai.<zone>/ui/` through proxy01 behind Authentik forward auth (homelab-admins only); changes (pull, delete, placement) also need its API key (`AIE_API_KEY`, Bitwarden `ai_engine/api_key`, set on the VM by hand), which the UI asks for. Ollama (:11434, CPU only, embeddings) and Open WebUI (:8080, own login) run beside it.
- infer01 (VM 121, `tofu/infer01.tf`), the replacement for the hand-made ollama VM (off until its cutover: tfvar `infer01.enabled`; procedure and day-2 in docs/bootc-vm-operations.md "The GPU VM"): ai-engine (`images/apps/ai-engine`, its own workflow `ai-engine.yml`: a pinned ai-engine commit built with CUDA 12.4 for sm_70) on both cards through CDI, inference :11435 (mcpgw), UI/management :11436 (proxy01), and Ollama on CPU (:11434, embeddings) as Quadlets; models on the data disk `/var/lib/aie` (no vzdump). OS: `images/bootc-gpu` (bootc-base at a pinned digest + the NVIDIA 580 driver, module built against that base's kernel; workflow `bootc-gpu.yml`), tracked at `bootc-gpu:pinned`, which only the `bootc-gpu-pin` workflow moves; `update_reboot = false` stages updates and a planned reboot applies them. q35 + OVMF (Secure Boot off), the cards as cluster PCI mappings from tfvar `infer01.gpus`, pinned to grunt, no HA. A push restarts ai-engine only when its unit or config changed (`files/infer01/restart-if-changed`)

### Agent support services

VMs that Coder workspaces use (egress proxy now; package caches, credential broker later) are bootc
VMs in `tofu/` on the `agentsvc` SDN VNet (VLAN 31, UniFi "AgentSvc", inside the Agents zone),
with a static address in `agentsvc_network` (module input `network`, bridge `agentsvc`). The SDN
zone `coder` and both VNets live in `tofu/sdn.tf`; coder@pve's grants and the workspace clone
source in `tofu/coder_proxmox.tf`. Each VM gets its own Proxmox VM firewall
(`modules/vm_firewall`: service ports from the workspace subnet, admin SSH, the node_exporter
scrape). UniFi admits pushes into AgentSvc from minirig and blade02 ("Lab: blade02 -> AgentSvc
SSH"). Never grant coder@pve anything on `agentsvc` or on the `coder` SDN zone as a whole. Adding a VNet to an existing zone needs
`-replace=proxmox_sdn_applier.coder` on that apply (`replace_triggered_by` ignores creates).

proxy01 refuses the Agents and AgentSvc subnets on every vhost by default (tfvar
`proxy_default_deny`; a plan-time precondition in `proxy.tf` rejects anything but IPs/CIDRs). Only `dev`, `code` and `mcp` opt out with `access_deny: []`; a new
vhost stays closed to workspaces unless it does the same.

The MCP gateway (mcpgw, VM 119) is on the Lab network by history, not by design: a known
misplacement, and moving it to `agentsvc` is a later item (no plan yet). Workspaces reach it only
through proxy01 (`mcp.<domain>`), never directly. Its UI vhost `mcp-admin` stays default-denied to
workspaces.

MCP auth and policy: every call authenticates a *user* through Authentik; a workspace or client
token never stands in for it (it may add context). Rules key on Authentik groups, deny by default,
live in `local.mcpgw_config` (UI additions are prototypes) and only narrow what the user may do;
`homelab-admins` getting every tool is intended. MCP servers behind the gateway never get the
caller's token: a static key if they have no users of their own, a token for that user (exchange)
if they do. Every call is logged with its user, reads too. `/llm/v1` follows the same rule: the
workspace proxy adds the user's Authentik token (Coder external auth), never a workspace token.

The Coder server (VM 116) has its own VM firewall with outbound DROP (`tofu/coder.tf`, module
`modules/vm_firewall`); a new thing Coder must reach needs a rule there. Its database is on coderdb (VM 120,
`coderdb.tf`: 5432 from Coder only), not pg01, so the exposed Coder host has no path to the other apps'
databases. Firewalls on bootc VMs name peers by their static address (`module.<vm>.ip`), so nothing is
looked up at plan time; they're created after the VM's first push (`depends_on`), and allow SSH only from
tfvar `admin_sources`, so a push from anywhere else (e.g. blade02 in DR) needs its address there.

Workspaces send HTTP(S) through egress01's mitmproxy (proxy env vars in the Coder template; lab
names are NO_PROXY), apt through aptcache01, and NTP to egress01's chrony. They have no direct
internet: UniFi "Agents: workspaces -> internet only via egress proxy" blocks (and logs) VLAN 30 ->
External; AgentSvc (VLAN 31) isn't matched, so egress01 keeps its internet. Each egress01 service is
an entry in `local.egress01_services` (`tofu/egress01.tf`, VM firewall) plus a UniFi "Agents:
workspaces -> AgentSvc …" allow from VLAN 30. Workspaces get git access only through a
per-workspace Forgejo deploy key, which the Coder template creates through proxy01's deploy-key
proxy (`code.<domain>:9443`, `tofu/files/proxy/forgejo-keys.conf.tftpl`): a
method+path allowlist in front of a Forgejo bot token that never leaves proxy01 (root-only include
written from Bitwarden at push time). Its source allowlist is the Coder server's address, kept current
by `proxy-coder-allow.timer` (empty = nobody), so bootstrap needs no proxy re-run after Coder comes up.

### APT proxy

Coder workspaces fetch packages through `aptcache01` (apt-cacher-ng, port 3142,
`aptcache01.<lab zone>`, `.230`; `images/apps/apt-cacher-ng`), so they need no internet for
packages. It also runs Zot (`:5000`), the pull-through registry cache bootc VMs try first. The apt
proxy is an allowlist: plain-HTTP repos only via its Remap rules, HTTPS repos only by tunnel to the
hosts in `acng_passthrough_hosts` (`tofu/aptcache01.tf`); a new HTTPS repo for workspaces needs
its host there. Nothing Ansible manages uses it (blade02 fetches packages directly).

### Platform topology

```
LAN Clients → proxy.<domain> (proxy01, bootc VM .200, Proxmox HA)
               └─ nginx → Proxmox nodes / internal services
blade02     → Garage S3 (stores all Tofu remote state) — NOT automated, manual pet
               └─ tofu_state_backup: nightly rclone copy of the bucket → backup NAS over NFS (30 days)
```

`/etc/garage.toml` on blade02 matches the garage role's template, so `just garage` only rewrites it
when blade02's address changes (it derives `rpc_public_addr` from facts; a stale one makes the bare
`garage` CLI hang). The role leaves blade02's Garage binary alone (`garage_version` in its host_vars
is unused there). Prometheus scrapes blade02 through the static `bootstrap` job (proxmox SD only
finds guests).

Proxmox nodes: pxmx01–pxmx05. Storage pools in use: `ceph-ssd-pool` (fast), `ceph-hdd-pool` (bulk), `local-lvm` (default root).

Raspberry Pi nodes: blade01-blade04. Each is a Raspberry Pi 4 with a consumer-grade NVMe drive. Only used when the user specifically asks for it, each pi serving a very specific, special-case purpose. blade01 is currently running MaaS (unused), blade02 has already been allocated as the "bootstrap" node for DR scenarios.

### Adding a new VM

1. A new `tofu/<vm>.tf` calling `modules/bootc_vm`; copy a similar VM (ittools: stateless;
   actual or pg01: data disks and a backup pool). VMID = a free last octet outside the DHCP pool.
   What runs on it is the push: `files`, `run`, `secrets` (Bitwarden item names), Quadlets.
2. Add it to `dns_a_record_set.bootc` (`dns01.tf`), and to `local.ha_vms` plus the `depends_on`
   list in `main.tf` if it should have HA.
3. Exposed to anything beyond the lab: give it a `modules/vm_firewall` (peers by `module.<vm>.ip`).
   Behind proxy01: a vhost in `files/proxy/vhosts_*.yml`.
4. `just plan`, then `just cluster-up`.

### proxmox_haresource dependency trap

`proxmox_haresource` references a VM by its integer ID (`"vm:107"`). When that value comes from a local constant rather than a resource attribute, Tofu sees **no implicit dependency** on the VM actually existing and will create the HA resource in parallel — which fails or races.

**Always** take the ID from the module output and add an explicit `depends_on` (`tofu/main.tf`):

```hcl
locals {
  ha_vms = {
    actual = module.actual.vmid   # not a literal 107
  }
}

resource "proxmox_haresource" "vm" {
  for_each    = local.ha_vms
  resource_id = "vm:${each.value}"
  state       = "started"

  depends_on = [module.actual]
}
```

This pattern has burned the codebase twice. Do not revert to literal VMIDs.

### Disk device references

Always use `/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsiN` instead of `/dev/sdX` when referencing disks in pushed units or scripts. The `sdX` name depends on PCI probe order at boot and is not stable — this project has directly observed the same `scsi2` data disk mapping to `sda` on some VMs and `sdb` on others depending on which PCI SCSI controller the kernel enumerated first.

In `modules/bootc_vm`, the OS disk is `scsi1` and data disks start at `scsi2`, so the first (and usually only) data disk is always `/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi2`.

### bootc image pipeline

`images/bootc-base/` is the template image for bootc VMs (Fedora bootc, pinned major; see
`docs/bootc-lab-design.md`). It holds only what every VM shares and nothing
site-specific: hostname, network, keys, the domain and log endpoints come from cloud-init (Alloy reads
`/etc/alloy/endpoints.env` and doesn't start without it). Rules that `bootc container lint
--fatal-warnings` enforces at build time: service users are pinned in `usr/lib/sysusers.d/homelab.conf`
and created before the RPMs install (a random UID would orphan their `/var` files on update), and
every directory a package leaves in `/var` gets a tmpfiles.d entry.

- Local loop: `podman build -t localhost/bootc-base:dev images/bootc-base`, then
  `sudo images/bootc-base/build-disk.sh` (bootc-image-builder needs root; output in the gitignored
  `out/`), then the boot test: `podman build -t localhost/bootc-test:dev --build-context push=infra/tofu/modules/bootc_vm/files -f images/bootc-test/Containerfile
  images/bootc-base && podman run --rm --device /dev/kvm -v "$PWD/images/bootc-base/out:/work:ro,z"
  localhost/bootc-test:dev /work/qcow2/disk.qcow2`.
- CI (`.forgejo/workflows/bootc-base.yml`, any branch push touching the image): build + push,
  qcow2 via bootc-image-builder, KVM boot test, upgrade test (from `:canary`; on branches from the
  newest earlier disk), and only then publishes the qcow2 as generic package `bootc-base-disk`
  and (release branch only) tags `:canary`. Branches get `branch-<sha>` only. A build's version
  (image tag, version label, disk package) is its commit's first 12 characters, plus
  `-<YYYYMMDDHHMM>` for a rebuild of a commit already published (the weekly run, when `main` hasn't
  moved; `.forgejo/scripts/build_version.py`): published versions are never replaced. To find a
  tag's disk, read the image's `org.opencontainers.image.version` label, never the commit.
  The release branch is `RELEASE_BRANCH` in the workflows (`main`). Every release build retags
  `:canary` and restarts its 24 h soak, so frequent image changes on main hold `:stable` back. A broken disk must never be
  published: if one is, delete that `bootc-base-disk` version, or the next branch run upgrades
  from it and fails.
- CI gotchas (each cost a run): pushes use `secrets.PACKAGE_TOKEN` (owner token, package scope;
  the automatic token gets 401 on push); build and push are one `buildx --push` (a separate
  `docker push` of the big layers hits proxy01's idle keep-alive); bootc-image-builder under
  Docker needs `--cgroupns=host`; job logs aren't public, so read the run in the Forgejo UI.

### Coder workspace base image

Coder workspaces are Debian, not bootc: full clones of template VM 903 (`tofu/coder_proxmox.tf`),
whose disk is `images/workspace-base`: the pinned Debian 13 genericcloud image (`source.conf`, dated
build + SHA-512) with qemu-guest-agent, curl, sudo, systemd-timesyncd and git baked in by
virt-customize. `.forgejo/workflows/workspace-base.yml` builds it, boot-tests it (`boot-test.py`:
NoCloud seed, checks through the guest agent) and publishes generic package `workspace-base-disk`;
`tofu/coder_proxmox.tf` installs the newest release version, read on each plan (`scripts/disk-version.py`;
tfvar `workspace_disk_version` overrides). A new version replaces VM 903 on the next apply (and its coder@pve
grant, which Proxmox deletes with the VM); existing workspaces keep their disks, new ones get the new
base. Workspaces have no internet at first boot, so anything they need before Coder's first SSH
belongs in the image, not in cloud-init.

### bootc VMs (`tofu/`, `modules/bootc_vm`)

- Installed from the `bootc-base-disk` package, at the version `:stable` points at (never newer, or
  new VMs update backwards): `tofu/main.tf` reads it from the registry on each plan
  (`scripts/disk-version.py`; tfvar `install_disk_version` overrides), static address
  = VMID as last octet (the module refuses one inside the DHCP pool), names in the Tofu-managed zone
  `var.zone` on dns01 (PowerDNS; UniFi forwards that zone to it; `lab_dns_zone` for Ansible).
- Proxmox cloud-init sets only the `admin` user + key, hostname and network, with `upgrade = false`
  (Proxmox's default "upgrade packages" runs dnf and breaks cloud-init on bootc). No snippets.
- Everything else is **pushed over SSH by Tofu** (`scripts/push-vm.py`, local-exec): files, commands,
  then Bitwarden secrets on stdin. Values never in state or cloud-init. The push verifies the VM's
  SSH host key by reading it through the Proxmox API (guest agent) from `/var/log/qemu-ga/`, where the
  image republishes it (the confined agent can't read `/etc/ssh`); host keys change with every new
  cloud-init instance, so nothing is cached. A rotated secret alone doesn't trigger a push:
  `tofu apply -replace=module.<vm>.terraform_data.push`.
- Updates: each VM tracks `bootc-base:canary` or `:stable` (infer01: `bootc-gpu:pinned`, staged only) (switched on first push) and reboots into
  updates in a nightly window (canary 07:00, stable 08:00 UTC; per-VM overrides up to 09:00: never
  in 17:00-02:00 US Eastern, in either DST state). `:stable` moves only when every canary VM
  has run the canary 24 h healthy (`.forgejo/scripts/bootc_promote.py`, before each release build and
  daily once merged). greenboot rolls an update back if a required check fails (verified on canary01);
  alerts `BootcUpdateStuck` (48 h) and `BootcPromotionStalled` (4 days).
- **Data disks survive rebuilds**: `data_disks` are the VM's own disks (`scsi2`+), and the VM is never
  replaced: `prevent_destroy` on every bootc VM, plus Proxmox `protection` on VMs with data (refuses
  removing the VM or its drives). A fresh OS is `scripts/reinstall-os.py` (swaps only `scsi1` in
  place; `--migrate` adopts a non-bootc VM's disks, the way the Debian VMs moved in).
  Retiring data: lift protection first (docs/bootc-vm-operations.md). Mounts use
  `homelab-prepare-disk@` (formats only an all-zero disk; per-VM config like the mounts, so it lives in
  `modules/bootc_vm/files/` and is pushed, never baked into the image; the CI boot test pushes it the
  same way) and the container SELinux context, so Quadlets
  mount them without `:Z`. A VM with data joins a backup pool (`pool_id`; `ha-prod`/`la-prod` in
  `tofu/main.tf`): the nightly vzdump jobs target pools. Never remove
  `prevent_destroy` or lift protection casually.
- Postgres in a container gets nightly logical dumps with `pg_dumps` (module input: `pg_dump -Fc` per database
  plus the roles, onto a data disk or the NFS share; metric for `PostgresBackupStale`).
- The image waits up to 10 min for the network (`homelab-wait-network`, before
  `network-online.target`); Quadlets use `RestartSec=10s` + `StartLimitIntervalSec=0`, and pushed
  greenboot checks wait up to 10 min and stay self-contained (no helper an older deployment lacks).
  The channel switch retries in `homelab-track-channel.service`, so pushes don't need Forgejo up.
- DR: blade02 mirrors the newest release disks of `bootc-base-disk` and `workspace-base-disk`, plus
  `:stable`'s disk when it's older (`roles/bootc_disk_mirror`, read from the registry on each run),
  on Garage web :3902. In a rebuild from scratch (Forgejo missing or empty) set the tfvars
  `install_disk_version`/`install_disk_url` and `workspace_disk_version`/`workspace_disk_url` to it.
- Day-2 procedures (data disks, fresh OS, re-addressing, retiring data): `docs/bootc-vm-operations.md`.
  Why it's built this way, rejected alternatives and lessons: `docs/bootc-lab-design.md`. Lab DHCP is `.20–.99`.
- Never run `pdnsutil tsigkey list` (it prints the secret). Rotate with
  `scripts/bw-run -- scripts/bw-generate.py dns/tsig-tofu --rotate`, then targeted-apply dns01's push
  before a full apply (a full plan refreshes records with the new key first and fails NOTAUTH).

### Dependency updates (Renovate)

`.forgejo/workflows/renovate.yml` runs Renovate as the `renovate-bot` account (repo secrets
`RENOVATE_TOKEN`, `RENOVATE_GITHUB_COM_TOKEN`), configured by `renovate.json`: a few grouped PRs in the
first week of the month (lab apps, core services, CI and image builds, tofu providers, workspace tools,
Home Assistant). Majors and Authentik's year.month releases wait for a tick on the Dependency Dashboard
issue; PostgreSQL majors are off. Merging deploys nothing: the next `just cluster-up` does. Two PRs merge
themselves once their workflow passes (allowed by the user, 2026-12-26): the dated Debian container that
builds the workspace disk, and the GPU image's `BASE_DIGEST`, moved to the bootc-base build `:stable`
points at. Everything else waits for the user; the lab's own images (unbound, rsyslog, apt-cacher-ng)
have start tests in `app-images.yml`, and their pins in Tofu are bumped by hand. New versions are at
least 14 days old where the registry gives a release date (of the container registries, only Docker Hub
does). An image is picked up when it's a `"registry/name:tag"` string in `tofu/*.tf` or an `Image=` line
in a `.container` file. Not covered, bump by hand: `.tool-versions` with `iac_tools` (checksums), the
NVIDIA driver, the ai-engine build tools, hass-oidc-auth, pi-continuity and the Debian cloud image.

### Secrets

Every secret is an item in Bitwarden folder `homelab`, named `<scope>/<var>`
(`obs_prometheus/alertmanager_discord_webhook_url`, `blade02/garage_rpc_secret`, `env/<NAME>` for
Tofu's env vars, `<state>/<var>`). There's no ansible-vault since Phase 6. The repo is public: nothing
sensitive is committed, and values never reach Tofu state, cloud-init or the logs (bootc VMs get them
on stdin during the push).
