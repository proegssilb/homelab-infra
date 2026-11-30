# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

All `just` commands run from `infra/`. Environment variables must be loaded first (see below).

```bash
# Plan a tofu state directory
just plan <platform|pets>

# Apply a tofu state directory (creates/updates VMs)
just cluster-up <platform|pets>

# Rebuild a single VM (destroy + re-provision + re-configure)
just node-rebuild <vm-name> <platform|pets>

# Run Ansible on a single host
just tune <hostname>

# Run Ansible on a group
just tune-all <group-name>

# Full day-1 bootstrap (Garage → platform → pets)
just bootstrap

# Tear down a state directory
just destroy <platform|pets>

# Day-2 boot benchmark: Proxmox start -> service answering (persistent VM, N runs)
just cluster-up bench     # once; tofu/bench is NOT part of `just bootstrap`
just boot-bench [runs]    # VM start -> service answering (api / agent / service phases)
just docker-bench [runs]  # docker alone on the running VM (container start, daemon start)
just destroy bench        # when done
```

`tofu/bench/` needs its own gitignored `terraform.tfvars` (copy the template/datastore/ssh-key
values from `platform/`). The bench VM is built like any real VM on purpose, so the numbers
include whatever overhead the IaC produces.

### Environment setup

Before running any command, source the env file and set the vault password:

```bash
source .env                                         # from repo root
export ANSIBLE_VAULT_PASSWORD_FILE=infra/ansible/.vault-password
```

The `.env` file (gitignored) holds URLs and other non-secret settings (endpoints, `GARAGE_ENDPOINT`).
Credentials (Proxmox/Authentik tokens, Garage keys, sensitive `TF_VAR_*`) come from Bitwarden:
every Tofu and Ansible recipe in the justfile runs through `scripts/bw-run --env-map
secrets.env.map`, which shows a GUI unlock dialog naming the calling process chain (terminal
prompt when there's no display) and keeps the vault unlocked for 15 minutes after the last use
(kernel keyring, `BW_RUN_TIMEOUT`). `just bw-lock` locks it at once. `secrets.env.map` lists
env var → item name only (folder `homelab`).

**Agents must never read secret values**: don't `cat`/`grep`/`head` `.env`, vault plaintext or
`bw get` output. `*.tfvars` may be read (allowed by the user, 2026-11-28): they hold no secrets, since
every sensitive Tofu variable comes only from Bitwarden (`secrets.env.map`, `TF_VAR_*`). Never put a
secret in a tfvars file. The scripts that move secrets (`vault-to-bitwarden.py`,
`secrets-to-bitwarden.py`) print item names only; use their `--dry-run` / `--check` modes.

### Encrypting a new secret

```bash
ansible-vault encrypt_string '<value>' --name key_name
```

Paste the output into the relevant `host_vars/` or `group_vars/` file.

### Git remotes

Forgejo (`minifig/homelab-infra` on `code.<domain>`) is the primary remote and the only place to
push. GitHub is a publish-only push mirror (Forgejo pushes to it over SSH with a deploy key, on every
commit). Never push to GitHub directly and never pull the repo from GitHub as a workaround: a Forgejo
outage is an incident to fix, not to route around. CI runs on Forgejo Actions (runner01, podman's Docker API) from
`.forgejo/workflows/`; once that directory exists Forgejo ignores `.github/workflows/`, which keeps
running on GitHub off the mirror.

## Architecture

### Ergonomics affordances
- `just bootstrap` must always succeed in creating the entire lab from nothing an empty Proxmox cluser. Ordering issues that are hidden behind "existing state means you can shortcut" are a bomb that will explode in DR scenarios, the one time when you don't want issues.

### Responsibility split

**OpenTofu** = VM/LXC existence only. It provisions the VM in Proxmox (CPU, RAM, disks, cloud-init user+key) and stops there.  
**Ansible** = everything inside the VM. Software, config, services.

While these two tools are in use, do not mix up their purposes — Tofu does not install software; Ansible does not create VMs.

### State directories

`infra/tofu/` has three independent state directories, each with its own Garage S3 backend bucket key:

| Directory  | VMID range | Purpose |
|------------|------------|---------|
| `platform/` | 2xx | Only the UPS USB mapping (`ups_usb.tf`); every platform VM moved to `lab/` (pg01 last, Phase 4) |
| `pets/`     | 1xx | No VMs since Phase 5 (every VM is in `lab/`): Authentik apps, Coder's Proxmox objects (coder@pve, roles, template VM 903, pool), the hand-made ollama VM's firewall |
| `lab/`      | `.<VMID>`, outside the DHCP pool (`.20–.99`) | bootc VMs (`modules/bootc_vm`): actual (107), mealie (108), freshrss (109), searxng (111), ittools (112), immich (110), anamnesis (113), homeassistant (114), homepage (115), nextcloud (103), pg01 (221, the shared PostgreSQL), coder (116), coderdb (120, Coder's PostgreSQL), mcpgw (119, the MCP gateway), egress01 (117, on the agentsvc VNet), runner01 (118, CI), forgejo (106, git + registry + packages), proxy01 (200, the reverse proxy), tsrouter01/02 (201/202, Tailscale subnet routers), obs01 (210, Prometheus + Alertmanager), obs02 (211, Loki + syslog intake), obs03 (212, Grafana), upsmon01 (213), authentik (220), garage-apps (222), aptcache01 (230), dns01 (240), canary01 (241). Every VM lands here as it migrates; platform/ and pets/ empty out. Not configured by Ansible (tag `bootc`, excluded from the inventory). |
| (none)      | 1000–1999 | Coder workspace VMs, created by Coder (template in `tofu/lab/files/coder/proxmox-vm/`), fenced to the `coder` Proxmox pool, tagged `coder_workspace` and excluded from the Ansible inventory. Never allocate these IDs to lab VMs. |
| (none)      | 2000–2999 | Reserved, unused. Briefly held "holder" VMs for bootc data disks (retired 2026-11-28: data disks are now the VMs' own). Don't allocate. |

There is no `cluster-dev/` directory yet (referenced in justfile, not yet created).

The shared VM module lives at `tofu/modules/vm/`. An `lxc/` module also exists for containers.

### VM networking (critical)

VMs use DHCP. MAC addresses are **deterministic from VMID**: `02:00:00:00:<vmid/256 hex>:<vmid%256 hex>`. This means UniFi can assign stable DHCP leases and DNS entries by MAC. **Do not change VMIDs on existing VMs** — it will change the MAC and break the lease.

### Ansible inventory

Two inventory sources merge at runtime:
- **Static** (`inventory/hosts.yml`): blade02 only, in the `bootstrap` group. blade02 is a permanent management node that is NOT in any Tofu state.
- **Dynamic** (`inventory/proxmox.yml`): queries Proxmox API, creates groups from VM tags. A VM tagged `obs_prometheus` in Proxmox lands in the `obs_prometheus` Ansible group.

So Proxmox tags in `tofu/*/main.tf` directly control which Ansible roles run on a VM. When adding a VM, set tags that match the Ansible group_vars and site.yml role assignments.

### `site.yml` role mapping

Roles apply to groups, not individual hosts. Key assignments:

- `apt_cache` (aptcache01) → os_baseline, apt_cache — first play, ahead of `all`
- `all:!hypervisors` → os_baseline, node_exporter, alloy
- `hypervisors` (pxmx01–05, grunt; static in `inventory/hosts.yml`) → **not in site.yml**: `hypervisors.yml` via `just tune-hypervisors [limit]`, observability only (Debian `prometheus-node-exporter`, `rsyslog` forwarding the journal + `/var/log/pve-firewall.log` to Alloy's syslog listener on obs02, Ceph mgr Prometheus module). Debian packages only, no PVE config touched. Kept out of `just bootstrap` because each node's `ansible` user (key login, passwordless sudo; `sudo` isn't installed on PVE by default) is created by hand.
- `bootstrap` (blade02 only) → garage, tofu_state_backup (off until `tofu_state_backup_enabled`; needs the backup NAS export), bootc_disk_mirror, iac_tools (just, OpenTofu, Ansible, the Bitwarden CLI on Node, keyutils: the `.tool-versions` pins, arm64 downloads checked against upstream checksums, under `/opt/iac-tools`), so blade02 can run every `just` recipe in DR. Its address is in lab `admin_sources` (and pets' `agentsvc_admin_sources`). Not provisioned: the checkout, `.env`, `.vault-password` and the SSH key for pushes (forward the workstation's agent)
- proxy01 (VM 200) is a **bootc VM** since Phase 3 (`tofu/lab/proxy.tf`; the `proxy` play and its roles `certbot`/`nginx_reverse_proxy` are unused): nginx and certbot from public images (never one from `code.<domain>`, which it serves), the wildcard certificate by Cloudflare DNS-01 (issued on the push, renewed by a timer; a fresh OS issues a new one). Vhosts: `tofu/lab/files/proxy/vhosts_*.yml` (placeholders `{{ homelab_domain }}`/`{{ lab_dns_zone }}`), rendered by Tofu, probed by obs01 and listed by homepage (its role `include_vars` them). Clients find it as `proxy.<domain>` (UniFi A record to `.200`; the vhost names are CNAMEs to it) and five UniFi policies pin `.200`. Single instance with HA restart, by decision (2026-11-29): a standby pair isn't worth keepalived's split-brain/flapping risk for ~46 s per update reboot; `for_each` keeps the door open (findings in the spec)
- obs01 (VM 210) is a **bootc VM** since Phase 3 (`tofu/lab/obs01.tf`; `obs_prometheus` and its roles are unused): Prometheus, Alertmanager, blackbox, snmp, graphite and unpoller as Quadlets. Scrape inputs the Ansible role took from the inventory are read by Tofu: `inventory/hosts.yml` (hypervisors, bootstrap) and proxy01's vhost lists (blackbox probes, `group_vars/proxy/vhosts_*.yml`). snmp_exporter polls the two UPS network cards on the Management VLAN over SNMPv3, job `ups`; their addresses, per-card MIB module and the credentials are Bitwarden items (`obs_prometheus/...`), the SNMPv3 user is set by hand on each card, and UniFi "Lab: obs01 -> UPS cards SNMP" allows only obs01 -> the two card addresses on UDP 161. Alert rules: `tofu/lab/files/prometheus/rules/`; the push checks them and the configs with promtool/amtool before restarting anything. `fire.yml` = severity=critical, "needs a human, won't fix itself"; keep that bar. Alertmanager routes critical to the `fire` receiver, which posts to Discord (webhook: Bitwarden `obs_prometheus/alertmanager_discord_webhook_url`), and everything else to `null`
- upsmon01 (VM 213, pinned to pxmx01, no HA) is a **bootc VM** since Phase 3 (`tofu/lab/upsmon01.tf`; `roles/ups_usb` is unused): the UPS plugged into pxmx01 by USB, passed through by the cluster USB mapping in `tofu/platform/ups_usb.tf`; NUT (`images/apps/nut`, Debian's) reads it with `usbhid-ups` (Debian's NUT has no USB-capable build of this UPS's Modbus driver, and the UPS's firmware has no Modbus option anyway, so no load/voltage/temperature from it), as the unprivileged `nut` user thanks to a pushed udev rule; upsd on localhost only, no upsmon, so nothing shuts down on low battery; nut_exporter on :9199 is scraped by obs01 as job `ups_nut`, instance `ups-pxmx01`, and the UPS rules cover its `network_ups_tools_*` metrics
- `obs_loki` → loki
- `obs_grafana` → grafana
- authentik (VM 220) is a **bootc VM** since Phase 3 (`tofu/lab/authentik.tf`; `auth_app` and `roles/authentik` are unused): Authentik server + worker and its Postgres as Quadlets on a private Podman network, no container socket (embedded outpost only). The push recreates Tofu's `tofu-bootstrap` API token (Bitwarden `env/AUTHENTIK_TOKEN`) on a fresh database. Apps and providers stay in `tofu/pets/authentik_apps.tf`, reached through `auth.<domain>`
- searxng (VM 111) and homepage (VM 115) are **bootc VMs** since Phase 4 (`tofu/lab/searxng.tf`, `homepage.tf`; the `searxng_app`/`homepage_app` plays and their roles are unused): searxng + Redis as Quadlets, settings rendered by Tofu, secret key from Bitwarden; homepage's rows come from proxy01's vhost lists (`local.proxy_vhosts_by_file`), so a new vhost shows up there on the next apply
- actual (VM 107) is a **bootc VM** since Phase 4 (`tofu/lab/actual.tf`; the `budget_app` play and `roles/actual_budget` are unused): Actual Budget as a Quadlet, budget files on its data disk (`/var/lib/actual/data`), Authentik OIDC enforced (client secret from Bitwarden `actual/actual_budget_oidc_client_secret`)
- freshrss (VM 109) and mealie (VM 108) are **bootc VMs** since Phase 4 (`tofu/lab/freshrss.tf`, `mealie.tf`; the `freshrss_app`/`mealie_app` plays and their roles are unused): databases on pg01 through `pg01.<lab zone>`, DB passwords (`all/<app>_db_pass`) and OIDC secrets from Bitwarden as Podman secrets. FreshRSS's DB settings live in `data/config.php`; the push re-points the host with `reconfigure.php`, so changing it here is enough. FreshRSS login is SSO only (`auth_type` `http_auth`, set by the same reconfigure): Apache's OIDC module hands FreshRSS the Authentik `preferred_username`, and a new user gets an account on first login
- anamnesis (VM 113) is a **bootc VM** since Phase 4 (`tofu/lab/anamnesis.tf`; the `anamnesis_app` play and `roles/anamnesis` are unused), replacing the LXC of the same VMID: the upstream image (ghcr, pinned by digest; later releases may only be on `code.<domain>`'s registry), database on pg01, blobs in Garage on garage-apps, secrets from Bitwarden as Podman secrets, the first admin from the lab tfvar `anamnesis_bootstrap_admin`. No data disk: nothing on it to keep
- homeassistant (VM 114) is a **bootc VM** since Phase 4 (`tofu/lab/homeassistant.tf`; the `homeassistant_app` play and `roles/homeassistant` are unused): HA, Zigbee2MQTT, Mosquitto and unbound (`images/apps/unbound`) as host-network Quadlets; the push runs `files/homeassistant/ha-setup.py` with HA stopped (configs onto the data disk, secrets from Bitwarden via `/run`, pinned hass-oidc-auth, `.storage/http` proxy trust = proxy01 only). Other custom components belong to HA's marketplace (no HACS). UniFi "Lab: Home Assistant -> Zigbee" pins `.114`. Bootc VMs have no `/etc/localtime`: use `TZ=` in Quadlets, never bind-mount it
- immich (VM 110) is a **bootc VM** since Phase 4 (`tofu/lab/immich.tf`; the `immich_app` play and `roles/immich` are unused): server, ML, valkey and its own PostgreSQL (Immich's image, pgvector; moved off pg01) as Quadlets on a private network. Photos on the 700G HDD data disk (`/var/lib/immich`), the database on a 20G SSD one (`/var/lib/immich_db`), nightly `pg_dumps` onto the HDD disk. `DB_VECTOR_EXTENSION=pgvector`: switching to VectorChord is a deliberate step, not something Immich should do on its own
- nextcloud (VM 103) is a **bootc VM** since Phase 4 (`tofu/lab/nextcloud.tf`; the `nextcloud_app` play and `roles/nextcloud` are unused), rebuilt fresh (the old VM held only default files; design: `docs/specs/2026-11-29-nextcloud-bootc-design.md`): Nextcloud (`nc.<domain>`), its own Postgres, valkey and Collabora Online (`office.<domain>`, Nextcloud Office) as Quadlets on a private network; LAN-only, federation and phone-home apps disabled. Code/config and Postgres on a 20G SSD data disk (`/var/lib/nextcloud`), user files and nightly `pg_dumps` on a 200G HDD one (`/var/lib/nextcloud_files`). The push runs `files/nextcloud/nc-setup.py` (occ settings, apps, Collabora, the Authentik `user_oidc` provider); the local `admin` logs in at `/login?direct=1` (break-glass). Calendar/contacts not installed (user: maybe later, try with a test calendar first)
- forgejo (VM 106) is a **bootc VM** since Phase 5 (`tofu/lab/forgejo.tf`; the `forgejo_app` play and its host vars are gone, `roles/forgejo` unused), migrated in place with the same images and data disk (100G HDD, `/var/lib/forgejo`: `data/` = Forgejo's /data with repos, packages, SSH host keys and `app.ini`; `postgres/` = its PostgreSQL 16, superuser `forgejo`): Forgejo and its Postgres as Quadlets on a private network, the `FORGEJO__*` settings in the Quadlet and the secrets as Podman secrets (`__FILE`). Images public only (codeberg, docker.io), never its own registry. The push (`files/forgejo/forgejo-setup.py`) keeps the Authentik OAuth source and registers the Actions runner's shared secret (`all/forgejo_runner_secret`). Nightly `pg_dumps` onto the data disk. VM firewall: 3000 and 2222 from proxy01 only; everyone else comes through `code.<domain>`
- runner01 (VM 118) is a **bootc VM** since Phase 5 (`tofu/lab/runner01.tf`; the `forgejo_runner` play is gone, the role unused), rebuilt fresh: forgejo-runner as a Quadlet driving the VM's podman through its Docker-compatible API (`podman.socket`, linked at `/run/docker.sock` so the runner can hand it to jobs), SELinux separation off between its containers (dedicated build box: nested podman, `/dev/kvm`), QEMU binfmt for arm64 registered at boot. The config is assembled on the VM from the shared secret (`all/forgejo_runner_secret`; its UUID is the secret's first 16 characters, so it never goes through Tofu). Workflows build through a pinned `docker-container` BuildKit builder (buildx's default driver needs Docker's own daemon); the change was proven on a throwaway runner VM first
- pg01 (VM 221) is a **bootc VM** since Phase 4 (`tofu/lab/pg01.tf`; the `postgres_primary` play and its group vars are gone; `roles/postgresql` is unused): the shared PostgreSQL for mealie, freshrss, anamnesis and homeassistant, the official `postgres` image as a host-network Quadlet, data on its 40G SSD data disk (`/var/lib/postgresql/data`), config/pg_hba pushed by Tofu (lab subnet only, scram, the superuser refused over TCP, self-signed TLS made once on the disk). Clients use `pg01.<lab zone>`. Roles and databases are created by the push from Bitwarden (`all/<app>_db_pass`, `files/postgres/pg-setup.py`, shared with coderdb), so a fresh bootstrap gets empty databases; a new app = an entry in `local.pg01_apps`. Nightly `pg_dumps` go to the backup NAS over NFS (lab tfvar `pg01_backup_nfs`, a pushed `var-lib-pg_backups.mount`; the dump unit requires the mount, so a NAS outage fails the dump and `PostgresBackupStale` fires instead of filling the OS disk). the UniFi backup-NAS NFS policy pins `.221`
- coderdb (VM 120) is a **bootc VM** since Phase 5 (`tofu/lab/coderdb.tf`; the `coder_postgres` play and its group vars are gone): Coder's own PostgreSQL, pg01's pattern with the shared `files/postgres/` (dump/restore into the official image, data on its 20G SSD data disk, pg_hba = `coder` from Coder's /32 only, scram, TLS; Coder connects with `sslmode=require`). Nightly `pg_dumps` stay on the data disk, carried off-host by vzdump
- coder (VM 116) is a **bootc VM** since Phase 5 (`tofu/lab/coder.tf`; the `coder_app` play, `roles/coder` and its vars are unused/gone), rebuilt fresh: all its state is in coderdb. Coder as a Quadlet (no DB, no container socket); secrets as Podman secrets from Bitwarden (`coder/*`, `all/coder_db_password`, `all/forgejo_keys_client_token`). The push (`files/coder/coder-setup.py`) creates the `coder-admin` Owner on a fresh database and logs in per run to push the workspace template (`files/coder/proxmox-vm/main.tf`, variables in `local.coder_template_vars`) only when it or its variables changed, so no token is stored anywhere. Authentik login, limited to members of the hand-made Authentik group `coder-users` by a policy in `authentik_apps.tf`; metrics on :2112. Workspace placement nodes: lab tfvar `coder_workspace_nodes`
- egress01 (VM 117) is a **bootc VM** since Phase 5 (`tofu/lab/egress01.tf`; the `egress_proxy` and `ntp_server` plays are gone, their roles unused), rebuilt fresh on the `agentsvc` VNet at the VMID in the AgentSvc subnet (lab tfvar `agentsvc_network`; AgentSvc's DHCP pool is `.20–.99`): mitmproxy as a Quadlet for Coder workspaces (no TLS interception; refuses non-public destinations; destination allowlist `local.egress01_allowlist`, in shadow mode: misses are logged as "egress would refuse", not blocked) and the base image's chrony serving the workspace subnet (pushed `/etc/chrony.conf`), so workspaces need no internet NTP. Workspaces find it as `egress01.<lab zone>`
- mcpgw (VM 119) is a **bootc VM** since Phase 5 (`tofu/lab/mcpgw.tf`; the `agentgateway_app` play and its vars are gone, `roles/agentgateway` is unused): agentgateway + the coder-authz sidecar as Quadlets on a private network (MCP gateway: Authentik login for MCP clients, per-tool CEL rules in `mcp_rules`, upstream servers in `mcp_targets`, both in `local.mcpgw_config`. Hybrid storage: the templated config file is the read-only baseline, servers/policies added in its UI live in SQLite on the VM, on its 5G SSD data disk (`/var/lib/agentgateway`), hence the backup pool; VM firewall: 3000/4001 from proxy01 only). Also serves the lab's local models to Coder workspaces at `mcp.<domain>/llm/v1` (`llm` section, models in `llm_models`; an entry's optional `defaults`/`overrides` set request-body fields, e.g. `qwen3.8-flash-next-fast` is Flash-Next with `reasoning_effort: none` for editors' utility calls; `qwen3-embedding` is a CPU-only Ollama model): callers present their workspace's Coder agent token, which the `coder-authz` sidecar (`files/mcpgw/coder_authz.py`) checks with Coder; upstreams are Ollama and PolyStrata on the hand-managed ollama VM (VM 100 on grunt, not in tofu except its Proxmox firewall, `tofu/pets/ollama_firewall.tf`: model ports from mcpgw only). The Coder template writes a Kilo Code config (`KILO_CONFIG`) with that token

### Agent support services

VMs that Coder workspaces use (egress proxy now; package caches, credential broker later) are bootc
VMs in `tofu/lab` on the `agentsvc` SDN VNet (VLAN 31, UniFi "AgentSvc", inside the Agents zone),
with a static address in `agentsvc_network` (module input `network`, bridge `agentsvc`). The SDN
zone `coder` and both VNets live in `tofu/lab/sdn.tf` (lab is applied first); coder@pve's grants
and the workspace clone source stay in pets. Each VM gets its own Proxmox VM firewall
(`modules/vm_firewall`: service ports from the workspace subnet, admin SSH, the node_exporter
scrape). UniFi admits pushes into AgentSvc from minirig and blade02 ("Lab: blade02 -> AgentSvc
SSH"). Never grant coder@pve anything on `agentsvc` or on the `coder` SDN zone as a whole. Adding a VNet to an existing zone needs
`-replace=proxmox_sdn_applier.coder` on that apply (`replace_triggered_by` ignores creates).

proxy01 refuses the Agents and AgentSvc subnets on every vhost by default (lab tfvar
`proxy_default_deny`; a plan-time precondition in `proxy.tf` rejects anything but IPs/CIDRs). Only `dev`, `code` and `mcp` opt out with `access_deny: []`; a new
vhost stays closed to workspaces unless it does the same.

The MCP gateway (mcpgw, VM 119) is on the Lab network, not `agentsvc`: like Forgejo, workspaces
reach it only through proxy01 (`mcp.<domain>`), never directly. Its UI vhost `mcp-admin` stays
default-denied to workspaces.

The Coder server (VM 116) has its own VM firewall with outbound DROP (`tofu/lab/coder.tf`, module
`modules/vm_firewall`); a new thing Coder must reach needs a rule there. Its database is on coderdb (VM 120,
`coderdb.tf`: 5432 from Coder only), not pg01, so the exposed Coder host has no path to the other apps'
databases. Firewalls on bootc VMs name peers by their static address (`module.<vm>.ip`), so nothing is
looked up at plan time; they're created after the VM's first push (`depends_on`), and allow SSH only from
lab tfvar `admin_sources`, so a push from anywhere else (e.g. blade02 in DR) needs its address there.

Workspaces send HTTP(S) through egress01's mitmproxy (proxy env vars in the Coder template; lab
names are NO_PROXY), apt through aptcache01, and NTP to egress01's chrony. They have no direct
internet: UniFi "Agents: workspaces -> internet only via egress proxy" blocks (and logs) VLAN 30 ->
External; AgentSvc (VLAN 31) isn't matched, so egress01 keeps its internet. Each egress01 service is
an entry in `local.egress01_services` (`tofu/lab/egress01.tf`, VM firewall) plus a UniFi "Agents:
workspaces -> AgentSvc …" allow from VLAN 30. Workspaces get git access only through a
per-workspace Forgejo deploy key, which the Coder template creates through proxy01's deploy-key
proxy (`code.<domain>:9443`, `tofu/lab/files/proxy/forgejo-keys.conf.tftpl`): a
method+path allowlist in front of a Forgejo bot token that never leaves proxy01 (root-only include
written from Bitwarden at push time). Its source allowlist is the Coder server's address, kept current
by `proxy-coder-allow.timer` (empty = nobody), so bootstrap needs no proxy re-run after pets.

### APT proxy

Every Ansible-managed host (and every Coder workspace) fetches packages through `aptcache01` (apt-cacher-ng, port 3142), so a server that only needs the internet for packages can lose internet access. Since Phase 3 it's a bootc VM in `tofu/lab` (`aptcache01.<lab zone>`, `.230`; apt-cacher-ng from `images/apps/apt-cacher-ng`), and `roles/apt_cache` is unused. The proxy is an allowlist: plain-HTTP repos only via its Remap rules, HTTPS repos only by tunnel to the hosts in `acng_passthrough_hosts` (`tofu/lab/aptcache01.tf`). When a role adds a new HTTPS repo, add its host there, and give its `deb822_repository` task `environment: "{{ apt_proxy_env | default({}) }}"` so the signing-key download goes through the proxy too. The `bootstrap` group is exempt (`apt_proxy_host: ""`).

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

1. Add entry to `locals.vms` in `tofu/<state>/main.tf` with VMID, node, resources, tags.
2. Run `just plan <state>` then `just cluster-up <state>` to provision.
3. Ansible picks it up automatically via dynamic inventory on next run — no inventory file edits needed, as long as tags match existing groups.
4. If a new role is needed, add it to `site.yml` and create the role under `ansible/roles/`.

### proxmox_haresource dependency trap

`proxmox_haresource` references a VM by its integer ID (`"vm:107"`). When that value comes from a local constant rather than a resource attribute, Tofu sees **no implicit dependency** on the VM actually existing and will create the HA resource in parallel — which fails or races.

**Always** wire the resource ID through the module output and add an explicit `depends_on`:

```hcl
resource "proxmox_haresource" "vm" {
  for_each    = { for k, v in local.vms : k => v if try(v.ha, false) }
  resource_id = "vm:${module.vm[each.key].vmid}"   # not each.value.vmid
  state       = "started"

  depends_on = [module.vm]
}
```

This pattern has burned the codebase twice. Do not revert to `each.value.vmid`.

### Disk device references

Always use `/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsiN` instead of `/dev/sdX` when referencing disks in Ansible roles or scripts. The `sdX` name depends on PCI probe order at boot and is not stable — this project has directly observed the same `scsi2` data disk mapping to `sda` on some VMs and `sdb` on others depending on which PCI SCSI controller the kernel enumerated first.

In the VM module, the OS disk is `scsi1` and data disks start at `scsi2`, so the first (and usually only) data disk is always `/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi2`.

### bootc image pipeline (migration in progress)

`images/bootc-base/` is the template image for bootc VMs (Fedora bootc, pinned major; see
`docs/specs/2026-11-22-bootc-migration.md`). It holds only what every VM shares and nothing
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
  and (release branch only) tags `:canary`. Branches get `branch-<sha>` only. The release branch is
  `RELEASE_BRANCH` in the workflows: the migration branch until it merges, then `main`. A broken disk must never be
  published: if one is, delete that `bootc-base-disk` version, or the next branch run upgrades
  from it and fails.
- CI gotchas (each cost a run): pushes use `secrets.PACKAGE_TOKEN` (owner token, package scope;
  the automatic token gets 401 on push); build and push are one `buildx --push` (a separate
  `docker push` of the big layers hits proxy01's idle keep-alive); bootc-image-builder under
  Docker needs `--cgroupns=host`; job logs aren't public, so read the run in the Forgejo UI.

### bootc VMs (`tofu/lab`, `modules/bootc_vm`)

- Installed from the `bootc-base-disk` package (version pinned in `tofu/lab/main.tf`), static address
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
- Updates: each VM tracks `bootc-base:canary` or `:stable` (switched on first push) and reboots into
  updates in a nightly window (canary 03:00, stable 04:00). `:stable` moves only when every canary VM
  has run the canary 24 h healthy (`.forgejo/scripts/bootc_promote.py`, before each release build and
  daily once merged). greenboot rolls an update back if a required check fails (verified on canary01);
  alerts `BootcUpdateStuck` (48 h) and `BootcPromotionStalled` (4 days).
- **Data disks survive rebuilds**: `data_disks` are the VM's own disks (`scsi2`+), and the VM is never
  replaced: `prevent_destroy` on every bootc VM, plus Proxmox `protection` on VMs with data (refuses
  removing the VM or its drives). A fresh OS is `scripts/reinstall-os.py` (swaps only `scsi1` in
  place); migrating a VM with data is in place too (`--migrate`, then import into `tofu/lab`).
  Retiring data: lift protection first (docs/migrating-a-vm-to-bootc.md). Mounts use
  `homelab-prepare-disk@` (formats only an all-zero disk; per-VM config like the mounts, so it lives in
  `modules/bootc_vm/files/` and is pushed, never baked into the image; the CI boot test pushes it the
  same way) and the container SELinux context, so Quadlets
  mount them without `:Z`. A VM with data joins a backup pool (`pool_id`; `ha-prod`/`la-prod` live in
  `tofu/lab`, which bootstrap applies first): the nightly vzdump jobs target pools. Never remove
  `prevent_destroy` or lift protection casually.
- Postgres in a container gets nightly logical dumps with `pg_dumps` (module input: `pg_dump -Fc` per database
  plus the roles, onto a data disk or the NFS share; metric for `PostgresBackupStale`).
- The image waits up to 10 min for the network (`homelab-wait-network`, before
  `network-online.target`); Quadlets use `RestartSec=10s` + `StartLimitIntervalSec=0`, and pushed
  greenboot checks wait up to 10 min and stay self-contained (no helper an older deployment lacks).
  The channel switch retries in `homelab-track-channel.service`, so pushes don't need Forgejo up.
- DR: blade02 mirrors the newest release install disks (`roles/bootc_disk_mirror`, Garage web on
  :3902); set `install_disk_url` in `tofu/lab` to it when Forgejo isn't up yet.
- Migrating a VM: `docs/migrating-a-vm-to-bootc.md`. Lab DHCP is `.20–.99`; not-yet-migrated DHCP
  VMs above that keep temporary UniFi reservations (list in the spec), removed as each migrates.
- Never run `pdnsutil tsigkey list` (it prints the secret). Rotate with
  `scripts/bw-run -- scripts/bw-generate.py dns/tsig-tofu --rotate`, then targeted-apply dns01's push
  before a full apply (a full plan refreshes records with the new key first and fails NOTAUTH).

### Secrets

All secrets use ansible-vault AES256 encryption. Vault-encrypted values live inline in `host_vars/` and `group_vars/` files. The vault password file (`.vault-password`) is gitignored. The repo is public — nothing sensitive is committed in plaintext.

**Bitwarden copy (bootc migration, until Phase 6)**: every vaulted value is also an item in
Bitwarden folder `homelab`, named `<scope>/<var>` (`obs_prometheus/alertmanager_discord_webhook_url`,
`blade02/garage_rpc_secret`; list entries add `/<index>/<key>`). The vault stays authoritative
for Ansible; bootc VMs read Bitwarden once they migrate. After adding or rotating a vaulted
secret, run `just vault-to-bitwarden` (it reports `exists-DIFFERENT` by name; add
`--update <name>` to overwrite). Tofu's secrets live only in Bitwarden (`env/<NAME>`,
`<state>/<var>`).
