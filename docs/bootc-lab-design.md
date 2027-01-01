# The bootc lab: design record

Why the lab is built the way it is: the decisions behind OpenTofu + Fedora bootc VMs, what was
considered and rejected, and the lessons that cost an outage or a CI run. How to operate it is in
CLAUDE.md and `docs/bootc-vm-operations.md`. The migration from Debian VMs + Ansible ran
2026-11-22 to 2026-11-30; its step-by-step log is in git history (`docs/specs/` before the
cleanup commit).

## Goal

A `just bootstrap` that rebuilds the whole lab from an empty Proxmox cluster with no hand-made
state; OS updates that are tested and roll back on their own instead of package drift; no secrets
in the repo, not even encrypted; apps packaged as containers, so they can later move to Kubernetes
on the Raspberry Pi tier where that makes sense.

## Decisions

### Images

- **One shared template image** (`images/bootc-base`, Fedora bootc) carries everything common:
  Podman, node_exporter, Alloy, greenboot, the nightly DB dump unit, the image-version metric. A
  VM-specific image is a last resort; per-VM config is pushed instead (below).
- Built by CI on runner01 (Forgejo Actions), stored in Forgejo's registry and pulled anonymously
  (nothing secret or site-specific in it). If Forgejo is down, VMs keep running and just can't
  update; blade02 mirrors the newest install disk for DR.
- New VMs are installed from a published disk image (`bootc-base-disk`), not cloned from a
  hand-made template. Coder workspaces stay Debian (mutable dev boxes) but get the same treatment:
  a CI-built, boot-tested disk (`images/workspace-base`).

### Per-VM config: pushed over SSH, not cloud-init

cloud-init only sets the admin user and key, hostname and network. Everything else (files,
Quadlets, commands, secrets) is pushed by Tofu over SSH after boot (`scripts/push-vm.py`).
Cloud-init snippets would need SSH into the hypervisors and would leave values on Proxmox storage.
The push checks the VM's SSH host key through the Proxmox API (guest agent) instead of trusting
on first use.

### Updates: fully automatic, three gates

1. **Tested before publishing.** CI boots the disk in QEMU (KVM on runner01, no Proxmox
   credentials in CI), checks boot, cloud-init, SSH, containers, node_exporter, and an upgrade from
   the current image to the candidate. Only then is the disk published and the image tagged
   `canary`. A broken disk must never be published: it would become the next upgrade base.
2. **Per-VM health checks with automatic rollback.** greenboot reboots a VM into its previous
   deployment when a required check fails after an update. Verified on canary01: a failing check
   fell back to the old image and `BootcUpdateStuck` went pending, no custom fallback needed.
3. **Canary promotion.** A few low-stakes VMs follow `canary`; the rest follow `stable`, which
   moves only when every canary VM has run the new image healthy for 24 h. Nightly windows are
   staggered (HA pairs and the observability stack never reboot together).

### Secrets

- Bitwarden Password Manager on bitwarden.com (survives a lab outage), items named `<scope>/<var>`.
  Names may be in the repo; values never.
- `scripts/bw-run` unlocks per run; the session stays inside that process (kernel keyring, 15 min).
  The unlock dialog names the calling process chain: a heads-up, not a security boundary.
- Generated secrets go from a script straight into Bitwarden, never printed.
- Delivery: pushed after boot (Podman secrets / files), never through cloud-init or Tofu state. A
  rebuilt VM needs the operator to unlock and re-push.
- The ansible-vault copy was retired in the cleanup: Ansible reads its one secret from the env map.

### Networking and DNS

- Static addresses, VMID = last octet, outside the DHCP pool (`.20–.99`); subnets in gitignored
  tfvars (public repo). Same rule on the agentsvc VNet.
- One PowerDNS authoritative VM (dns01, HA) serves the lab zone; records are written by Tofu next
  to each VM (RFC 2136 + TSIG). No backup: every record comes from Tofu. UniFi stays the resolver
  and forwards the zone to it.

### Data

- **Data disks are the VM's own disks and survive every rebuild**: the VM is never replaced
  (`prevent_destroy`, Proxmox `protection`); a fresh OS swaps only the OS disk in place
  (`scripts/reinstall-os.py`). Rejected: never-started "holder" VMs owning the disks. They worked,
  but cluttered the Proxmox VM list (the user's call).
- Backups: vzdump of the backup pools to the backup NAS, plus nightly `pg_dumps` per Postgres
  container (onto a different disk than the database, or pg01's NFS share).
- Postgres: Immich, Coder, Nextcloud, Forgejo and Authentik each have their own; mealie, freshrss,
  anamnesis and Home Assistant share pg01 (per-app Postgres costs too much storage). pg01's HA is
  Proxmox HA on Ceph; replicated Postgres (Patroni etc.) was rejected as not worth the complexity.
- **mcpgw keeps full LLM prompts and MCP tool arguments** (2026-12-04): token counts alone couldn't
  show what filled an agent's context, and the user accepted the privacy cost ("I kinda need the
  data to be there"). Tool arguments are the only record of what a client asked a tool when its
  model doesn't go through mcpgw. Bounded instead: their own SQLite on their own HDD disk with
  `backup = false` (prompts never reach the backup NAS; losing them with the VM is acceptable), 30
  days, never in Loki.

### MCP and model access

- **Every call through mcpgw authenticates a user through Authentik**, never a workspace or client
  token (the rules are in CLAUDE.md, "MCP auth and policy").
- **Coder workspaces reach the lab models as their owner** (2026-12-06): Coder holds each user's
  Authentik token for a confidential app `coder-llm` (Coder external auth `authentik`) and refreshes
  it; a localhost proxy in each workspace (`llm_auth_proxy.py`) fetches it from the agent API and
  adds it to every request. Why a proxy: the editors run in the browser (code-server) and can't do
  an OAuth login of their own, and this way no token sits in their configs. Coder checks the link
  only when a workspace is created, not when it starts, so an expired link surfaces as the proxy's
  401 naming the link URL, never as a failed start.

### What stays outside bootc

| Thing | Why |
|---|---|
| Hypervisors | Ansible `hypervisors.yml`, observability packages only |
| blade02 | The bootstrap node: Garage (Tofu state) has to exist before any Tofu runs. Ansible |
| Coder workspaces | Mutable Debian dev boxes, from `images/workspace-base` |
| ollama VM (100) | Hand-managed (GPU-specific); only its Proxmox firewall is in Tofu |
| The Pi tier | Out of scope; a future Kubernetes tier |

**Rule for hypervisors**: anything Proxmox can *create* through its API goes in Tofu (SDN,
pools, firewalls, users/tokens, HA rules, image downloads). Ansible only tunes the host OS.

### Disaster recovery

`just bootstrap` runs from the workstation or from blade02 (which has the pinned tools,
`roles/iac_tools`). blade02 holds Garage (with a nightly copy of the state bucket to the backup
NAS) and a mirror of the install and workspace disks (the newest ones plus the pinned ones), so a
rebuild doesn't need Forgejo first. No secrets at rest
there: the operator brings them through Bitwarden.

## Considered and rejected

- **A standby proxy pair** (dropped 2026-11-29). The single proxy01 costs ~46 s per update reboot,
  at most a few hours a year; the user's earlier keepalived pair had split-brain/flapping trouble.
  `proxy.tf` stays `for_each` in case it's reopened. An ARP takeover test found plain keepalived
  VRRP viable: with gratuitous ARP the new holder answered in 0.10–0.13 s (routed and same subnet),
  `use_vmac` was no better; with no announcement routed clients recovered after 11 s but a
  same-subnet Linux client never did, so keep `garp_master_refresh`. UniFi raised no conflict
  alarm. A pair would need a public keepalived image, anti-affinity, a certificate per proxy, a
  service address outside the VMID range, and the five UniFi policies re-pointed. BGP anycast to
  the gateway is on hold (UniFi doesn't document its BGP behaviour).
- **Nextcloud alternatives**: OpenCloud (no database, but a small community and a lagging Android
  app; "needs another year or 5 to mature") and OnlyOffice (connection limits and licence in the
  free edition). Nextcloud + Collabora was chosen. Nextcloud is LAN-only by decision: federation
  with a friend's instance may come someday as its own design, on an isolated, hardened VPS.
- **runner01's container engine**: podman's Docker-compatible API was chosen over a
  Docker-in-Docker container or a moby-based image.
- **LLM prompts in Loki** (via the journald access log): one request can pass Loki's 256 KB line
  limit, and Loki is the lab-wide store; the content stays on mcpgw. **Shape-only logging**
  (per-message sizes, no content) was rejected by the user: it can't show *what* the context held.
- **The workspace's Coder agent token as the models' API key** (checked by a coder-authz sidecar,
  2026-11-17 to 2026-12-06): it authenticates a workspace, not a user. **Reusing the public
  `agentgateway` MCP client for Coder** instead of `coder-llm`: a confidential client keeps its
  secret on Coder's server, and a separate audience keeps `/llm` and `/mcp` tokens apart.

## Lessons (each cost an outage or a run)

- **Create a DNS record before its clients switch to it.** A resolver that looks the name up first
  caches NXDOMAIN for the zone's negative TTL (5 min): pg01's cutover lost 5 min that way. For a
  VM others depend on, targeted-apply its record first.
- **A data path named by the image's tmpfiles gets re-owned at boot**: obs01's TSDB went down on
  its first update reboot. Test a reboot, not just a push (`docs/bootc-vm-operations.md`).
- **The install disk must not be newer than `:stable`**: a VM switches to its channel on first
  push and then "updates" backwards; obs02, installed from a newer disk, failed its health checks
  on the older `:stable` and kept rolling back (`BootcUpdateStuck`). The install disk is the
  version `:stable` points at, read from the registry on each plan (a hand-bumped pin drifted
  behind promotions). And the DR mirror must keep that version, not only the newest.
- **Frequent image commits starve promotion**: each release-branch build retags `:canary`, so it
  never soaks 24 h and `:stable` doesn't move (5 days during the migration's last week).
- **Mounts mustn't depend on the channel's image**: garage-apps booted a `:stable` older than the
  disk-prep unit and lost its data mount (greenboot rebooted as designed). The disk-prep script is
  pushed, never baked in.
- **Destroying bpg's `firewall_options` leaves a VM's firewall on** (DROP, no rules). Turn it off
  through the API first.
- **Proxmox deletes a VM's ACLs with the VM**: replacing the workspace template dropped coder@pve's
  clone grant until the next apply. The grants are now replaced together with the template.
- **HA VMs refuse stop-mode vzdump**: shut down, then back up in snapshot mode.
- **Authentik: upgrade the server before the Tofu provider**, one major at a time: the 2026.8
  provider couldn't even plan against a 2026.5 server (a field the old API lacks). Dump its
  Postgres first.
- **agentgateway 1.8 names request-log users by `jwt.email`**: `config.standardAttributes.user`
  pins `preferred_username`, matching the access log.
- **Protection doesn't cover a delete through the storage API.** Detaching `scsi1` drops it from
  the boot order (`reinstall-os.py` restores it).
- **CPU type `host` breaks live migration** between dissimilar nodes; HA falls back to stop+start.
- **`pg_restore --clean --if-exists` into an empty database fails**: use a plain restore.
  `ALTER ROLE <app> NOLOGIN` freezes clients without locking out the superuser.
- **Podman vs Docker**: no `HEALTHCHECK` (declare it in the unit), no `NET_RAW` by default (Home
  Assistant's DHCP discovery needs `AddCapability=NET_RAW`), pods share ports (authentik's server and
  worker can't be one pod), a bind mount nested in a read-only one needs its mountpoint to exist,
  and no `/etc/localtime` on bootc (use `TZ=`).
- **Registries**: Zot (since v2.1.22) refuses Docker schema-2 manifests unless `http.compat` has
  `docker2s2`; without it, every Docker-format image silently skipped the cache. podman picks a
  source by the top-level manifest only, so an image whose OCI index Zot served but whose
  Docker-format platform manifest it refused (503) failed the pull instead of falling back to the
  upstream. runner01 keeps a `CONTAINERS_REGISTRIES_CONF=/dev/null` retry for mixed-format images.
- **CI**: the automatic Actions token can't push packages (owner `PACKAGE_TOKEN`); build and push
  in one `buildx --push` (a separate push dies on proxy01's idle keep-alive); bootc-image-builder
  needs `--cgroupns=host`; buildx's default driver needs Docker's daemon (a `docker-container`
  builder works on podman); the runner hands jobs the socket by path, so `/run/docker.sock` must
  exist.
- **bootc's podman can steal the system podman's post-boot refresh**: bootc 1.17 runs podman on
  its own storage without its own `--tmpdir`, so both share `/run/libpod`, and the first podman
  after a boot refreshes only its storage. When bootc went first (`bootc-image-metric`), runner01's
  BuildKit container outlived the reboot without its `/run` directory and CI failed ("creating
  resolv.conf"). `homelab-podman-refresh.service` runs the system podman before every bootc caller;
  a `tmp_dir` in containers.conf can't fix it (podman keeps the one in bootc's storage database).
  Quadlet containers are immune (recreated at each start). Not reported upstream.
- **Proxmox tests a metric server's connection on update**, so the OTLP target can only move once
  the new Prometheus answers.
- **The install disk's kernel line has `console=ttyS0`**: the bootc VM is now given a serial device
  (`modules/bootc_vm`: `serial_device {}`), so the getty starts and serves as Proxmox's Shell console.
  The image still skips it when there's no UART behind the port (type 0) — a safety net: before the
  device existed, agetty failed and respawned every 10 s, flooding Loki.
