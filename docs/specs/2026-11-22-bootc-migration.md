# Migration to OpenTofu + bootc VMs

Status: draft spec, decisions agreed 2026-11-22. Nothing built yet.

## Goal

Replace "Debian VM + Ansible configures everything inside it" with **Fedora bootc VMs**:
one shared OS image, apps as Podman Quadlets, per-VM last-mile config through cloud-init,
secrets pushed from Bitwarden. Ansible shrinks to hypervisor tuning only.

Why: a `just bootstrap` that rebuilds the lab from an empty Proxmox cluster with no
hand-made state, OS updates as tested, rollback-able images instead of package drift, no
secrets in the repo (not even encrypted), and apps packaged as containers, which can later
move to Kubernetes on the Raspberry Pi tier where that makes sense. The Pis themselves don't
run bootc; the Pi tier is out of scope here.

## Decisions

### Images

- **One shared template image** (Fedora bootc) carries everything common: Podman, node_exporter,
  Alloy, the health-check framework, the nightly DB dump unit, the image-version metric.
- **cloud-init does per-VM last mile** as far as possible: hostname, static IP, SSH key, which
  Quadlets to enable, their non-secret config. A VM-specific image is a last resort, allowed
  when cloud-init genuinely can't do the job.
- **Build**: runner01 (Forgejo Actions) builds the image from a Containerfile in this repo on
  changes to `main`, plus the disk image via `bootc-image-builder`.
- **runner01 can run VMs (verified 2026-11-22)**: CPU type `host`, nested KVM enabled on its
  node, `/dev/kvm` present, and creating a VM + vCPU through it succeeded. Job containers are
  unprivileged but have the host Docker socket, so jobs start sibling containers: `--device
  /dev/kvm` for the QEMU test, `--privileged` for `bootc-image-builder`. No runner config change
  needed; the socket already gives jobs root on runner01.
- **Storage**: Forgejo's container registry. If Forgejo is down, VMs keep running their current
  image and just can't update. blade02 keeps a copy of the latest disk image for DR.
- **VM creation**: Tofu uploads the disk image to Proxmox and clones VMs from it. This replaces
  the hand-made templates 901/902 and their CephFS vendor snippets (and 901's inherited
  `cipassword`).

### Updates: fully automatic, three gates

1. **Tested before publishing.** CI pushes the image as a candidate, boots the disk image in
   QEMU with KVM on runner01 (no Proxmox credentials in CI), checks boot, cloud-init (hostname + IP),
   SSH, a container start and node_exporter, and checks an upgrade from the current `stable`
   image to the candidate. Pass → tag `canary`.
2. **Per-VM health checks with automatic rollback** (greenboot-style): after an update reboot,
   if the VM's app health checks fail, it reboots into the previous deployment on its own. Each
   app's check is part of its last-mile config.
3. **Canary promotion.** A few low-stakes canary VMs follow `canary`; everything else follows
   `stable`. A runner01 job moves `stable` only when Prometheus shows every canary booted the
   new image (a rolled-back canary blocks promotion), is up with passing health checks, and
   raised no alerts over the soak window (default 24h).
   - Other VMs update on staggered nights. **pg01 updates in the last wave.**
   - Grafana panel: image digest per VM. Alerts: a VM rolled back; promotion blocked for more
     than a few days.

### Alerts

Alertmanager delivers to **Discord** (native `discord_configs`), for the `fire` receiver and the
rollout warnings. Critical alerts already reach Discord (found during Phase 0; the webhook is
vaulted, and copied to Bitwarden). Routing the rollout warnings is Phase 1 work.

### Secrets

- Store: **Bitwarden Password Manager** on bitwarden.com (survives a lab outage).
- Scripts unlock the vault per recipe run with `bw unlock`. The session token stays inside that
  one process: never in a shell's environment, never in a file.
- **Unlock prompt**: a GUI password dialog when a display exists (so Claude can trigger it from its
  own shell), a terminal prompt otherwise (blade02 over SSH). The dialog shows the caller,
  worked out from the process tree (recipe, working directory, parent such as Claude Code).
  That is a heads-up against surprises, not a security boundary.
- Secrets are referenced by item name (e.g. `homelab/authentik/secret_key`). Names may appear
  in the repo; values never.
- Generated secrets are created by script and piped straight into `bw create item`, never printed
  to the terminal, logs, or Claude. Externally issued ones (API tokens) are pasted into Bitwarden
  by hand under the agreed name.
- `vault-to-bitwarden.py` copied all 54 ansible-vault values into Bitwarden (`<scope>/<var>`)
  without printing them. **The vault stays authoritative for Ansible until Phase 6**; each VM
  reads Bitwarden once it migrates. Rotations go into the vault first, then a re-run of the
  script (it reports drift by name).
- **Delivery: pushed after boot.** VMs boot with no secrets. A `just` step reads Bitwarden and
  copies each secret over SSH into the VM (Podman secrets / systemd credentials). Never via
  cloud-init or Tofu: both would leave values in Tofu state and on Proxmox storage. A rebuilt
  VM needs the operator to unlock and re-push.

### Networking and DNS

- **Static IPs: VMID = last octet** of the VM's subnet, computed by Tofu and set by cloud-init.
  Subnets stay in gitignored local settings (public repo). agentsvc VMs follow the same rule in
  their own subnet. VMIDs 100–254 stay reserved for lab VMs (already true).
- The Lab network's UniFi DHCP pool must stay below `.100` (codify, or document as a manual step).
- **DNS: one PowerDNS Authoritative VM with Proxmox HA**, serving `l.<domain>`. Records are
  written by Tofu's `hashicorp/dns` provider (RFC 2136 + TSIG; key in Bitwarden) next to each VM
  definition. No backup: all records come from Tofu. The DNS VM is created first in bootstrap
  and is reached by IP.
- UniFi stays the resolver and forwards `l.<domain>` to PowerDNS (UniFi supports per-domain
  forwarding). Codify the forwarding rule, or document it as a manual step, like the DHCP pool.

### Data

- App data lives on **separate data disks** that image updates never touch. A rebuild replaces
  the OS disk only and reattaches the data disk.
- Backups: keep vzdump to the backup NAS, plus a nightly DB dump onto the data disk (shared unit in the
  template image).
- **Postgres**: Immich and Coder each get their own (Immich: Postgres container on its own VM
  using Immich's published image. Coder: coderdb, VM 120, as today). Mealie, FreshRSS,
  Anamnesis and Home Assistant stay on **shared pg01**: per-app Postgres costs too much storage.
- **pg01 HA = Proxmox HA on Ceph** (already configured). Replicated Postgres (Patroni etc.) was
  considered and rejected as not worth the complexity.

### What stays outside bootc

| Thing | Plan |
|---|---|
| proxy01 (LXC 200) | Converted to a bootc VM, same VMID, Proxmox HA |
| tsrouter01/02 (LXC 201/202) | Converted to bootc VMs, same VMIDs, HA anti-affinity kept |
| Hypervisors (pxmx01–05, grunt) | Keep **Ansible**, `hypervisors.yml` only |
| Coder workspaces | Stay Debian (they are mutable dev boxes); aptcache01 stays for them, itself as a bootc VM |
| ollama VM (100) | Stays hand-managed (GPU-specific); out of scope |
| blade02 and the Pi tier | **bootc is out of scope for the Pis.** blade02 stays a pet for now |

**Rule for hypervisors**: anything Proxmox can *create* through its API goes in Tofu (SDN,
pools, firewalls, storage definitions, users/tokens, HA groups, image uploads). Ansible is
only for *tuning the host OS* (packages, log forwarding, kernel settings).

### Disaster recovery

- `just bootstrap` runs from **either the workstation or blade02**.
- blade02: Garage (Tofu state), a timer that pulls the repo and pinned tools, a copy of the latest
  disk image, and a periodic check that bootstrap *could* start. No secrets at rest; the operator
  brings them through Bitwarden.
- **Nightly backup of the Tofu state bucket to the backup NAS.** Garage runs `replication_factor = 1` and
  nothing backed the state up before.
- Bootstrap order: state backend → DNS VM → image upload → platform → pets → secret push.

## Migration

**Approach per VM: in place.** Keep the VMID (so IP, MAC and name stay the same). Take a fresh
vzdump backup, replace the OS disk with the bootc image, keep the data disk, adapt the app's data
to its container layout. Rollback = restore the vzdump. Short planned outage per app.

### Phases

Each phase leaves the lab working.

**0. Foundations** (no VM changes)
- `scripts/bw-run`: unlock helper (GUI/terminal, caller chain shown, 15-min keyring timeout)
- Vault → Bitwarden copy (54 values); Tofu's `.env` and sensitive tfvars secrets → Bitwarden,
  fed to every `just` recipe through `secrets.env.map`
- Nightly Tofu state backup to the backup NAS (`roles/tofu_state_backup` on blade02, alert
  `TofuStateBackupStale`). **Manual step**: TrueNAS dataset + NFS export restricted to blade02,
  then `tofu_state_backup_enabled: true`. The backup runs as root, which NFS squashes, so the
  user is making a **new NAS user for this and the pg01/coderdb backup shares** (Maproot/Mapall
  to it). NFS mapping needs no password, so the account can have "Disable Password" set; if it
  gets one, it goes into Bitwarden as `nas/<user>`.
- ~~Alertmanager → Discord~~: already done (critical alerts post to Discord)
- PowerDNS moved to Phase 1 (first bootc VM)

**1. Image pipeline**
- PowerDNS VM as the first bootc VM, with Tofu records for the existing VMs (proves DNS
  before Phase 2 depends on it)
- Template Containerfile; runner01 build; QEMU boot + upgrade tests
- `canary`/`stable` tags, promotion job, image-digest metric, rollback/stall alerts
- `bootc-image-builder` disk image, Tofu upload, copy to blade02
- VM module: static IP from VMID, OS disk replaceable while keeping data disks

Phase 1 progress and decisions (2026-11-24):
- **Forgejo is now the primary remote**; GitHub is a publish-only push mirror (SSH deploy key,
  no token anywhere). GitHub is never a fallback for Forgejo.
- Base image `quay.io/fedora/fedora-bootc:45`; VMs pull it **anonymously** (package public on
  Forgejo, nothing secret or site-specific in it).
- Step 1 done: `images/bootc-base/` builds clean under `bootc container lint --fatal-warnings`,
  and a local disk boots and passes all 14 checks of `images/bootc-base/test/boot-test.sh`
  (cloud-init hostname + static IP, guest agent, node_exporter + image metric, Alloy, Podman,
  sshd, no failed units, bootc status).
- Steps 2–3 done (2026-11-24, CI runs 1–8 on runner01): build + push, disk image, KVM boot
  test, upgrade test (`bootc switch` + reboot from the previous disk), then publish. Verified:
  a deliberately broken image (node_exporter off, run 7) fails the boot test; anonymous pulls
  of image and disk work. Learned on the way: the automatic Actions token can't push packages
  (owner token `PACKAGE_TOKEN`, package scope only, copy in Bitwarden); a separate `docker push`
  of bootc's big layers dies on proxy01's idle keep-alive, so build and push are one
  `buildx --push`; bootc-image-builder under Docker needs `--cgroupns=host`; the disk is
  published only after both tests, so a broken disk never becomes an upgrade base or install
  source. Branch runs (no canary) upgrade-test from the newest earlier disk.
- **For step 4**: CI's disk is built from the image *by digest*, so a VM installed from it would
  track that digest and never update. Step 4 must point VMs at the `canary`/`stable` tag (at
  install time or with a first-boot `bootc switch`).
- greenboot is installed but its bootc rollback behaviour is still unverified (empirical test in
  phases 1–2, as planned).

Phase 1 steps 4–6 (2026-11-24/25), done:
- `tofu/lab` (one state for every bootc VM; platform/pets empty out) + `modules/bootc_vm`. dns01
  (PowerDNS 5.0, zone `l.<apex>`, records written by Tofu with TSIG) and canary01 run on it.
- Per-VM config arrives by Tofu-run SSH push (cloud-init snippets would need SSH into the
  hypervisors); cloud-init only sets user, hostname and network. The push verifies host keys through
  the Proxmox API (guest agent) instead of trust-on-first-use.
- Channels and promotion work; the workflow's `RELEASE_BRANCH` is this branch until the merge.
- **greenboot rollback verified** on canary01: a failing required check after an upgrade made the
  bootloader fall back to the previous image, `bootc_update_available` stayed 1, and
  `BootcUpdateStuck` went pending. No custom fallback needed.
- Still to observe over time: canary01 taking the new canary in its window, promotion after 24 h
  (before the merge it runs at the start of a release-branch build), dns01 updating at 04:00.

**2. Pilot** — done 2026-11-25. ittools (112) runs as a bootc VM in `tofu/lab` on the canary
channel (HA, `.112`, behind proxy01 via `ittools.<lab zone>`). The recipe is
`docs/migrating-a-vm-to-bootc.md`. Lab DHCP pool is now `.20–.99`; **temporary UniFi fixed-IP
reservations** keep the not-yet-migrated DHCP VMs at their old addresses, each removed when its VM
migrates (MAC `02:00:00:00:00:xx`): nextcloud .148, forgejo .151,
runner01 .163, mcpgw .164 (coder's .162, coderdb's .165, ittools' .157, searxng's .156, homepage's .161,
actual's .158, freshrss' .154, mealie's .153, anamnesis' .159, homeassistant's .160 and immich's .155 already removed). Found on the
way: an install disk older than the host-key publisher can't be pushed to, so the install disk is
bumped deliberately and `ignore_changes` keeps that from rebuilding existing VMs.

Pilot plan (original):: ittools (112), stateless. Proves cloud-init last mile, static IP, DNS record,
secret push and automatic updates end to end.

**3. Platform**: aptcache01 (230), upsmon01 (213), garage-apps (222), obs03, obs02, obs01
(212–210), authentik (220), tsrouter02 then tsrouter01 (202/201, LXC → VM), proxy01 (200, LXC →
VM), in that order, one VM at a time with the user's go-ahead before each cutover.

Phase 3 decisions (2026-11-25/27):
- **Data disks must survive every rebuild** (several apps are single-instance). Revised 2026-11-28:
  they are the VM's own disks and the VM is never replaced (`prevent_destroy`, Proxmox `protection`);
  a fresh OS is an in-place OS-disk swap (`scripts/reinstall-os.py`), and VMs with data migrate in
  place the same way (import into `tofu/lab`). This replaced never-started "holder" VMs owning the
  disks, which worked but cluttered the Proxmox VM list. Platform VMs renumber to `.<VMID>`; UniFi policies that pin them by IP get the new address next
  to the old one before each cutover and lose the old one after; consumers move to lab-zone names.
- DR: blade02 mirrors the newest release install disks (`roles/bootc_disk_mirror`); the channel
  switch retries until Forgejo is back, so a rebuild from scratch doesn't need Forgejo first.
- Network patience: VMs wait up to 10 min for the network at boot (switch/gateway/DNS back late
  after a power cut); Quadlets retry without a start limit; app greenboot checks wait 10 min.
- Staggered nightly windows for stable platform VMs (HA pairs and the observability stack never
  reboot together).

Step 0 (foundations), done 2026-11-28: image units (network wait, channel switch retries, timid
disk prep), module (holder disks, mounts, USB, source files), DR mirror. Verified in CI (NIC link
down 3 min at boot; a blank disk gets ext4, a disk of random data is refused and unchanged: that
check caught a pipefail bug that *did* format it) and on canary01: an adopted disk keeps its data and
ownership through a rebuild, a live migration and a vzdump (which includes it); Tofu refuses to
destroy the holder; plan is a no-op afterwards. canary01 keeps a 1 GiB data disk to exercise this
on every update.

Step 1 (aptcache01), cut over 2026-11-28 02:34–02:36 UTC: bootc VM `.230` on `:stable`, apt-cacher-ng
from `images/apps/apt-cacher-ng` (built by `app-images.yml`), fresh 100 GiB cache disk on a holder.
Same allowlist (Debian 200, unmanaged URL 403, CONNECT only to the listed hosts). All 26 reachable
Debian hosts point at `aptcache01.<lab zone>` (os_baseline only); the Coder template was re-pushed;
UniFi "Agents: -> aptcache01" now names `.230` only. Left: the Coder VM's own firewall peer
(`tofu/pets`, needs `lab_zone` in its tfvars and the workstation resolving the lab zone; until then
the Coder VM itself fetches packages directly). Done 2026-11-28 once `zone` was in pets' tfvars and
the workstation's Tailscale split DNS answered for the lab zone.

Step 1b (registry cache), 2026-11-28: Zot v2.1.23 on aptcache01 (:5000, own 100 GiB data disk,
unprivileged UID 5000, no capabilities) syncs docker.io, ghcr.io and quay.io on demand under
`/<upstream>/`. Every bootc VM gets a registries.conf drop-in (module `registry_mirror`) listing it
as a mirror with the upstream as fallback: verified a pull from canary01 lands in the cache, and
(locally) that a pull still succeeds from the upstream when the cache is down. Plain HTTP inside
the lab; podman checks every blob against the manifest's digests.

Step 1c (upsmon01), cut over 2026-11-28 03:34–03:37 UTC: bootc VM `.213`, pinned, no HA, the cluster
USB mapping attached by name. NUT from `images/apps/nut` (Debian's, same `usbhid-ups`) as the nut
user (pushed udev rule gives the UPS node GID 101), nut_exporter from its upstream image as UID 9199
with no capabilities. The generic-kernel swap is gone (Fedora's kernel has USB). obs01 scrapes
`upsmon01.<lab zone>:9199`; `up{job="ups_nut"}` 1, battery metrics back. Also: bpg/proxmox 0.124
in every state (no plan changes).

Step 2 (garage-apps), cut over 2026-11-28 05:13–05:19 UTC: the first adopted data disk. Bootc VM `.222`,
HA, `:stable`, Garage from its upstream image (`dxflrs/garage:v2.5.0`, same version) as UID 3900 with
no capabilities, RPC and admin API on loopback only. The old VM's 50 GiB disk was reassigned to holder
2222 after a stop-mode vzdump; the existing node, layout, `anamnesis` bucket and key (from 2026-09-05)
came back unchanged, ownership handed to UID 3900 by an idempotent `find … -exec chown`. RPC secret
and default key are Podman secrets from Bitwarden. proxy01's `s3` vhost points at the lab-zone name.
Found on the way: lab VMs weren't in a backup pool, so the nightly pool-based vzdump would have dropped
them. `ha-prod`/`la-prod` moved from `tofu/platform` to `tofu/lab` (lab is applied first by bootstrap;
`removed` without destroy there, imported here) and `modules/bootc_vm` takes `pool_id`.

Holder VMs retired, 2026-11-28 (decision above). `modules/bootc_vm`: data disks are plain VM disks,
`protection` with data, `prevent_destroy` on every bootc VM. Verified on canary01: `scripts/dissolve-holder.py`
moved its disk off holder 2241 (rename, no copy; holder deleted), marker intact; a `-replace` fails the
plan; Proxmox refuses deleting the VM or its data drive; `reinstall-os.py` swapped the OS disk and the
marker survived; vzdump includes the data disk; adding a disk is one apply (the two-applies problem was
the holder's), and retiring one detaches it to `unusedN` instead of deleting it. Found: protection
doesn't cover a delete through the storage API (holders had the same gap); detaching `scsi1` drops it
from the boot order (the script restores it). In-place migration rehearsed on a scratch VM shaped like
obs03: `--migrate` drops the old `cicustom` snippet (bpg would keep it silently) and `cipassword`, the
import plans in place only, one apply configures, starts and pushes it. garage-apps and aptcache01
dissolved the same day (06:11 and 06:32 UTC); no holder VM is left.
Outage on the way (garage-apps, 06:11–06:26 UTC, `s3.<domain>` 502): its reboot finalized the staged
switch to `:stable`, whose image predates `homelab-prepare-disk@` (`:stable` last moved before step 0),
so the data mount never started, Garage didn't either, and greenboot rebooted it as designed. Data
untouched; `bootc rollback` restored it. Fix: `modules/bootc_vm` pushes the disk-prep script
(`/etc/homelab/prepare-disk`, run by the image's bash; `/usr` incl. `/usr/local` is read-only) and an
`/etc` override of its unit, so mounts don't depend on the channel's image; verified by booting
garage-apps and aptcache01 into `:stable` (data mounted, greenboot success). Also found: stopped-mode
vzdump is refused for HA VMs, so the scripts shut down first and back up in snapshot mode. Still true
until `:stable` is next promoted: stable VMs lack the image's network wait and the channel-switch
retry unit (the push falls back to an inline switch).

Step 3 (obs03) done 2026-11-28 (Grafana back at 14:21 UTC), `tofu/lab/obs03.tf`. Grafana 13.0.1 from the official image (same
version as the Debian package) as UID 472, no capabilities; data disk `chown = "472:472"` (the package ran
as 104); datasources and the repo dashboards (moved to `tofu/lab/files/grafana/dashboards/`, which the
Ansible role now also reads) pushed to `/etc/grafana`; node-exporter-full (rev 46, was "latest") and
blackbox (rev 6) fetched on the push; plugins via Grafana's `preinstall`; admin password a Podman secret
(only used on a fresh database); stable, window 04:45. Smoke-tested locally (healthy, both plugins, 7
dashboards, both datasources). A read-only import plan against the live VM: in place only. No UniFi policy
pins obs03 (it was `.76`, now `.212`). Cut over exactly by the in-place recipe: `reinstall-os.py --migrate
--backup`, `state rm` + an HA-only destroy in platform, import plan in place only (same diff as the
rehearsal, no disk changes), one apply; proxy01's `grafana` upstream now `obs03.{{ lab_dns_zone }}`.
Verified: the old database carried over (owned by 472 after the one-time chown; admin user, both
datasources, 9 dashboards in unified storage), health 200 through proxy01, greenboot success, scraped by
obs01, lab plan no-op. Known noise: Grafana's default preinstall list tries to update the bundled
`elasticsearch` datasource in the image's read-only `/usr/share/grafana` and logs a permission error
each start (the bundled one keeps working); `grafana-piechart-panel` is Angular, refused by Grafana 13
as it was on the Debian VM. Old copied dashboards in `/var/lib/grafana/dashboards` are unused.

Step 3 (obs02) done 2026-11-28 (Loki down 14:58–15:04 UTC), `tofu/lab/obs02.tf`. Loki 3.7.2 from the
official image (same version as the package) as UID 10001, data disk `chown = "10001:10001"` (was 104).
Alloy's syslog listeners are a pushed `/etc/alloy/syslog.alloy`, with `/etc/sysconfig/alloy` pushed too
(directory mode arrived after `:stable`'s image); the netconsole relay is a Quadlet from the new
`images/apps/rsyslog` (Debian's rsyslog, same config). Smoke-tested locally end to end (netconsole via the
relay, RFC 3164/UDP, RFC 5424/TCP). Every client moved to `obs02.<lab zone>`: bootc VMs' `loki_url`
(now derived in `tofu/lab`; the tfvars variable is gone), Grafana's datasource, Alloy on the Debian hosts
(alloy role only, all hosts), the hypervisors' rsyslog (`tune-hypervisors`), Coder's firewall peer (pets
apply). UniFi: "Internal: UniFi devices -> obs02 syslog/netconsole" and "AgentSvc: -> Loki" pinned the old
`.75`, now `.211`. Verified: logs from 20 days back still queryable, all 29 shipping hosts back, the
hypervisors' syslog arriving, greenboot success, scraped, lab plan no-op. Found: the import apply re-pushed
every lab VM (new `loki_url`) before it created obs02's lab record, so their resolvers cached NXDOMAIN for
the zone's 5 min negative TTL; harmless here (Alloy retries), but a VM that others reach by name should get
its record before clients switch. Not migrated by Ansible: ollama and syncer (hand-managed, no Ansible
login). By hand in the UniFi UI: the remote syslog server pointed at obs02's old DHCP name (stale once
the VM went static), so UniFi syslog was missing 14:55–20:55 UTC; the user set it to the static address
`.211` and all eight senders arrive again. Netconsole set to `.211:1515` too; a test line through the
relay landed in Loki as `app="netconsole"`. `group_vars/obs_loki.yml` and `roles/loki`/`netconsole_relay` are
unused now.

Step 3 (obs01) done 2026-11-28 (Prometheus/Alertmanager down 20:08–20:20 UTC), `tofu/lab/obs01.tf`: the last
of the observability stack. Prometheus 3.16.0, Alertmanager 0.34.2, blackbox, snmp, graphite and unpoller as
Quadlets (same versions as the role-installed binaries), all as nobody; the TSDB data disk `chown =
"65534:65534"` (was 103). The config is rendered by Tofu from the role's inventory inputs (`hosts.yml`,
proxy01's vhost lists, read with `yamldecode`) and matched the live one job for job (the empty `static` job
is gone). Vaulted inputs are Bitwarden items: UPS targets become a file_sd file built on the VM, snmp
(`--config.expand-environment-variables`, auth fields only) and unpoller (`UP_UNIFI_DEFAULT_*`) get env
secrets, the Discord webhook (`webhook_url_file`) and the Proxmox SD token are files. The push checks
config and rules with promtool and amtool before restarting. Rules live in `tofu/lab/files/prometheus/rules/`.
Clients: Grafana's datasource, homepage widget, proxy01's Graphite stream, Proxmox's OTLP push (platform
derives it from its new `zone` variable), and the pets VM firewalls' scrape source (DNS lookup; the
`agentsvc_scrape_sources` variable is gone). UniFi "Lab: obs01 -> UniFi controller" and "-> UPS cards SNMP"
now name `.210`. The lab record was applied first (targeted), so nothing cached NXDOMAIN. Verified against a
pre-cutover snapshot: every job's up/total the same (27 guests, 6 hypervisors, 18 probes, both UPS cards,
...), 20 days of history, Proxmox OTLP series fresh, Grafana and Graphite via proxy01, greenboot success, all
plans no-op. Found: (1) a bind mount nested in a read-only one needs its mountpoint to exist on the host
(crun can't create it); (2) Proxmox tests the connection when a metric server is updated, so the OTLP target
can only move once the new Prometheus answers; (3) the Bitwarden copy had drifted from the vault for one
item (a UPS card's module, changed after the copy): run `just vault-to-bitwarden` (it flags
`exists-DIFFERENT`) before migrating a VM whose secrets come from the vault.

Step 3 (authentik) done 2026-11-28 (logins down 22:25–22:35 UTC), `tofu/lab/authentik.tf`. Authentik
2026.5.8 server and worker plus Postgres 16.15 (the minor the floating `16-alpine` tag had pulled) as
Quadlets on a private Podman network, like the compose file: Postgres is never published, only the
server's 9000/9443. Each container runs as the owner of its directory on the data disk (Postgres 70,
Authentik 1000), so no chown; no capabilities; no container socket (the only outpost is the embedded one;
its "Local Docker connection" is now unused). Found in the local smoke test: a Podman pod doesn't work
(server and worker bind the same internal ports in a shared network namespace), and Podman drops the
image's HEALTHCHECK, so the units declare `ak healthcheck` themselves before `Notify=healthy`. The push
recreates Tofu's `tofu-bootstrap` API token on a fresh database (verified locally on an empty disk: created,
then left alone), the token only travelling through a pipe into `ak shell`. The lab record was applied
first; proxy01's `auth` upstream is the only direct client (now `authentik.<lab zone>`). Verified:
`auth.<domain>` health, login flow and an OIDC discovery document through proxy01; a pets plan reads all
37 Authentik resources through the API with no changes (database intact, token works); greenboot success,
containers healthy, lab and platform plans no-op. Leftovers on the data disk from older versions
(`redis/`, `templates/`) are unused.

Step 3 (tsrouter02, then tsrouter01) done 2026-11-28, `tofu/lab/tsrouters.tf`: LXC -> bootc VM, same VMIDs
(202, 201), a rebuild rather than an in-place swap (no data). The official Tailscale image (1.102.3, as the
LXCs) as a Quadlet, userspace networking as before (no TUN, no capabilities). Login key in Bitwarden
(`tailscale_router/tailscale_authkey`, a reusable console auth key; console keys last 90 days at most), used
only for a fresh login (`TS_AUTH_ONCE`): an HA restart came back on its saved state with `tailscale set`, no
key. Routes from the new `tsrouter_routes` (lab tfvars). Per router: its new address added to UniFi "Lab:
tsrouters -> Internal", `tailscale logout` on the LXC (the other router took the primary routes within
seconds), platform destroyed the LXC, lab created the VM. The anti-affinity rule `tsrouter-separate` moved to
`tofu/lab` (through the HA resources). The policy now names only `.201`/`.202`. Both Running and tagged, routes
approved (tsrouter02 primary), greenboot success, plans no-op. Found: (1) both VMs were created on the same
node, and when the rule arrived HA moved one; the live migration onto grunt failed to resume (CPU type `host`
on dissimilar CPUs, true of every VM here, old module included) and HA fell back to stop + start there; (2)
the new nodes are `tsrouter01-1`/`tsrouter02-1` in the tailnet until the old LXC devices (logged out) are
deleted in the admin console. The leaked old OAuth secret (in `group_vars/tailscale_router/local.yml`,
plaintext) was revoked; `roles/tailscale_router` and its group_vars are unused now.

Step 3 (proxy01) done 2026-11-29 (every web name down 06:04:16–06:07:24 UTC), `tofu/lab/proxy.tf`: LXC
-> bootc VM, same VMID (200), rebuilt (no data: the certificate is re-issued on the push). nginx 1.30.8 and
certbot 5.10.0 (dns-cloudflare) from Docker Hub, never from `code.<domain>` (the proxy serves it, so a
rebuild couldn't pull from it). The vhost lists moved to `tofu/lab/files/proxy/`; the rendered vhost confs
matched the LXC's line for line. The Forgejo deploy-key proxy's tokens are root-only includes written from
Bitwarden; its Coder allowlist is a 5-minute timer resolving `coder.<domain>`, so `just bootstrap` lost its
final `tune-all proxy`. Homepage loads the vhost files with `include_vars` (no change on its page).
Cutover: vzdump of the LXC (rollback copy), `.200` added to the five UniFi policies that pinned `.64`
(each keeps its port list: a destination update replaces the whole object), platform destroyed the LXC, lab
created the VM, `proxy.<domain>`/`proxy01.<domain>` (UniFi) to `.200`, pets re-read the Coder firewall's
peers (`proxy01` now in the lab zone), `.64` and the fixed-IP reservation removed. Verified: Let's Encrypt
wildcard + apex, all 18 blackbox probes and every job as before, Coder through `dev.`, deploy-key proxy
refusing tokenless calls, Forgejo SSH and Graphite streams, nginx logs in Loki, greenboot success, plans
no-op. The vaulted proxy tokens left with `group_vars/proxy/main.yml`; Bitwarden holds them now.

Found the same morning: **obs01 down after its first update reboot** (05:2x–05:45 UTC, Prometheus and
alerting). The image's `d /var/lib/prometheus 0755 prometheus prometheus` (tmpfiles, for node_exporter's
directory) re-owned the mounted TSDB root at boot, so Prometheus couldn't take its lock; greenboot
rebooted three times and was one failed boot from rolling back (to a deployment with the same line).
Fixed by hand, then for good: the image line sets mode/owner only on creation (`:` prefix), and obs01
pushes `/etc/tmpfiles.d/00-obs01-tsdb.conf`, which wins for the path in every deployment. Lesson in the
migration doc: data paths named by the image's tmpfiles, and test a reboot, not just a push.

Reboot test and audit, 2026-11-29: proxy01 rebooted in 46 s of web downtime, everything back (cert,
timers, allowlist, streams, greenboot). Every bootc VM checked: only obs01 has a data mount named by a
tmpfiles line; every data disk's root owner matches its marker; every VM has rebooted since its
migration push and passed greenboot; no failed units, no container restarts. Found on all of them:
`serial-getty@ttyS0` respawning every 10 s (thousands of journal errors per boot, shipped to Loki): the
install disk's kernel line has `console=ttyS0` but the VMs have no serial port. The image now skips that
getty when the port has no UART (`serial-getty@.service.d/50-homelab-uart.conf`; tested on ittools
first). Also found: dns01's PowerDNS 5.0.8 reports SA 2026-14 (DoS issues, fixed in 5.0.9).

**Standby proxy: dropped 2026-11-29.** A second proxy is not worth its complexity and failure modes (the user's earlier keepalived pair had split-brain/flapping trouble) against the single proxy's downtime: ~46 s per update reboot at 04:30, at most ~4 h 40 min a year, plus minutes on node loss. proxy.tf stays `for_each`; the findings below are kept for if it is ever reopened. BGP anycast to the
gateway is on hold (the user isn't comfortable with it yet; UniFi doesn't document its BGP behavior).

ARP takeover test, 2026-11-29 06:40–06:47 UTC: a test address (`.248`) moved between ittools and
canary01 (on different nodes), runtime-only; probes opened a new connection every 100 ms from the workstation
(Admin VLAN, routed through the gateway, hardware offload on) and from obs03 (same subnet).
- Plain gratuitous ARP (keepalived's default): the new holder answered after 0.10–0.13 s on both probes,
  every move; no flapping while held.
- keepalived `use_vmac` style (macvlan with a VRRP MAC, `arp_ignore=1` on the parent): 0.15–0.20 s routed,
  0.11–0.17 s same subnet. No better than plain, and more moving parts.
- No announcement at all (a lost gratuitous ARP): routed clients recovered after 11 s (the gateway
  re-resolved); the same-subnet Linux client never did in 155 s. The announcement matters; keepalived
  sends it (add `garp_master_refresh` as a safety net).
- UniFi raised no IP-conflict alarm. The reports of UniFi ignoring gratuitous ARP didn't reproduce here.
So plain keepalived VRRP would be viable for a pair. Not covered: established connections (they break
on a failover regardless) and crash detection time (VRRP advert interval x3). A pair would need: a keepalived image
(public, or one a rebuild can reach), the anti-affinity rule, one certificate per proxy, a service address
outside the VMID range, re-pointing `proxy.<domain>` and the five policies.

**4. Apps with data**: searxng (111), homepage (115), actual (107), freshrss (109),
mealie (108), anamnesis (113), homeassistant (114), immich (110, own Postgres),
nextcloud (103), then pg01 (221). Nextcloud migrates: bulk storage stays in the lab as a data
disk on `ceph-hdd-pool`.

Prep, 2026-11-29 (read-only survey of the running apps; nothing migrated):
- **Where state lives.** Every Docker app keeps its state in bind mounts under `/opt/<app>` on its
  `scsi2` data disk; the named volumes are only caches and logs (searxng's cache, mosquitto's log,
  immich's two, all a few KiB), so nothing hides in `/var/lib/docker`. Exceptions: homepage has no
  data disk and needs none (its config is rendered from the inventory and the vhost lists, so the
  bootc VM renders it in Tofu); nextcloud has everything on its OS disk (`/opt/nextcloud`: `html`
  2.6G, mostly Nextcloud's own code and apps; its Postgres 70M; redis; the user files are only 42M,
  in `html/data`); anamnesis keeps **nothing** locally (`/var/lib/anamnesis` is empty: data in pg01,
  blobs in garage-apps), only its settings file.
- **Images.** All from docker.io / ghcr.io, which aptcache01's Zot caches. Floating tags get pinned to
  what runs now, at each cutover: actual (`:latest`, runs 26.11.0), freshrss (`:latest`, 1.30.4),
  mealie (`:latest`, v3.30.0), immich (`:release`, v3.4.0), and the redis/valkey sidecars.
- **anamnesis image.** Upstream publishes one: its Forgejo release workflow pushes
  `code.<domain>/minifig/anamnesis`, the GitHub mirror's pushes `ghcr.io/proegssilb/anamnesis`. The
  Forgejo registry only has images from 1.8.2-rc.2 on; the LXC runs 1.8.1, which ghcr has
  (amd64 + arm64, index `sha256:e1533520a6b5ea6aa479194eed71f922c336b2b6086fc344e7154d3ff9191c16`).
  Decision (user): migrate on ghcr's 1.8.1 pinned by digest; image consumption from GitHub is fine,
  but the IaC must not assume every future release reaches GitHub promptly, so the image is one local
  in its .tf, and from the next stable release it moves to the Forgejo registry (preferred source).
  Cutting 1.8.2 or re-running 1.8.1's release isn't supervision-free, so it isn't part of Phase 4.
- **Nextcloud disks** (user): app state and bulk files on separate data disks: `scsi2` on
  `ceph-ssd-pool` (`html` minus `data`, Postgres, redis), `scsi3` on `ceph-hdd-pool` (user files; its
  `datadirectory` moves out of `html` to that mount). Added and filled while still on Debian, then
  the OS swap.
- **Database dumps.** `modules/bootc_vm` has `pg_dumps` (files `pg-dump`, `homelab-pg-dump@`): nightly
  at 02:00, per Postgres container, `pg_dump -Fc` of every database plus the roles
  (`pg_dumpall --globals-only`, needed first on a fresh server), 14 days kept, and the same
  `pg_backup_last_success_timestamp_seconds` metric `PostgresBackupStale` reads (label `container`).
  Tested locally (dump, restore into a fresh server, retention, failure leaves the metric alone).
  Consumers: immich's and nextcloud's own Postgres onto their data disks, pg01 onto its NFS share.
  authentik's Postgres has no logical dump today (vzdump only): enable it there too, as a separate push.
- **pg01's name.** Clients use `pg01.<domain>` (its UniFi DHCP name), which goes away when pg01
  moves to `.221`. dns01 now has `pg01.<lab zone>` as a CNAME to it (`dns_cname_record.pg01_legacy`,
  applied 2026-11-29): migrated apps use the lab-zone name from the start, and pg01's cutover turns the
  CNAME into an A record without re-pushing its clients. pg_hba allows the Lab subnet, so the new
  `.VMID` addresses need no change there.
- **Addresses that move** (DHCP reservation -> `.VMID`; each reservation deleted at its cutover):
  searxng .156, homepage .161, actual .158, freshrss .154, mealie .153, anamnesis .159,
  homeassistant .160, immich .155, nextcloud .148, pg01 .85. Pinned by address: UniFi
  "Lab: Home Assistant -> Zigbee" (source `.160`) and the backup-NAS NFS policy (`.85` for pg01,
  plus `.155`, immich's, left from its NFS library, which is off: drop it), and the NFS export on
  the backup NAS for pg01's backup share (set on the appliance). The proxy vhosts reach the apps by their UniFi
  names (`<app>.<domain>`); each cutover switches its upstream to `<app>.<lab zone>`.
- **Before the first cutover:** `just vault-to-bitwarden --check` (read-only, added for this): 52
  items, all `exists-same`. Anamnesis' five secrets were already Bitwarden items (checked at step 4).

Steps (each cutover: write, read-only plan, vzdump, `reinstall-os.py --migrate`, `state rm` in pets,
import in lab, re-point names/policies, verify against a before-snapshot, reboot test, docs):
1. **searxng + homepage** together: the two with nothing to keep (searxng's disk is config only;
   homepage has none, `--stateless`). Proves the pets -> lab handoff on low-stakes VMs, and homepage's
   rendered config (its role's inputs, incl. the vhost lists, read by Tofu).
   **Done 2026-11-29**, about 17:02–17:10 UTC: searxng `.111` and homepage `.115` on `:stable`, HA,
   proxy upstreams on `<app>.<lab zone>`. Both VMs updated in place on import (tags, cloud-init user
   and address, `scsi_hardware`); searxng's old 5G config disk was detached by the import and then
   deleted (its `settings.yml` is rendered by Tofu now). homepage's four config files matched the
   live ones once parsed. Checks: 18/18 probes and every scrape job as before, a search (50 results),
   homepage's groups through the proxy, greenboot, reboot test, no-op plans. searxng's limiter is
   unchanged and answers bare `curl` with 429 by design; test with browser headers or a POST.
2. **actual**: first real data (files on its disk, no database).
   **Done 2026-11-29** (about 17:30 UTC): `.107`, `:stable`, HA, `ha-prod` pool, image pinned to
   `26.11.0` (the digest `:latest` was running). The Ansible-era whole-disk ext4 came over untouched
   (prepare-disk saw a filesystem and left it), mounted at `/var/lib/actual`; the container still
   mounts its `data/` subdirectory, so no file moved. The role's leftover `docker-compose.yml` at the
   disk root was deleted after verification. Checks: health, OpenID still the only login method, the
   budget probe and scrape jobs, greenboot, reboot test, no-op plans.
3. **freshrss**, then **mealie**: the pg01-client pattern (DB password from Bitwarden,
   `pg01.<lab zone>`, Authentik login).
   **Done 2026-11-29** (freshrss about 17:48, mealie about 17:55 UTC): `.109` and `.108`, `:stable`,
   HA, `ha-prod`, images pinned to the running digests (`1.30.4`, `v3.30.0`), both data disks came
   over untouched. The DB password reaches each app inside one Podman secret holding the whole value
   the image wants (FreshRSS's `FRESHRSS_INSTALL` options, Mealie's `POSTGRES_URL_OVERRIDE`).
   FreshRSS keeps its DB settings in `data/config.php` after the first install, so the push runs
   `reconfigure.php --db-host pg01.<lab zone>` (the install options only act on an empty disk).
   mealie keeps its 40G OS disk (Proxmox never shrinks). Mealie logs its settings at startup with
   the secrets masked (checked). Checks: health, Postgres connection, existing install recognised,
   OIDC redirect/flags, probes and scrape jobs, greenboot, reboot tests, no-op plans; the old
   compose files on the disks are deleted.
4. **anamnesis**: LXC -> VM with the same VMID (like proxy01), ghcr 1.8.1 image, settings from
   Bitwarden, no data disk, no data copy.
   **Done 2026-11-29** (about 18:12–18:14 UTC): CT 113 (snapshot vzdump first) destroyed in pets,
   VM 113 created in lab (`.113`, `:stable`, HA, no pool: nothing on it to keep). The ghcr image
   is pinned by digest; it runs as 65532 and keeps nothing locally (the LXC's state dir was empty).
   Five Podman secrets (DB URL built from the password, both S3 keys, OIDC, session); the first
   admin is a lab tfvar. It found its schema on pg01 ("already exists, skipping"). The very first
   start on the new VM failed its DB connect once and came up on systemd's restart 10 s later
   (fresh VM, network just up); not seen again on the reboot test. pets has no LXC left
   (`lxcs = {}`); the `lxc` module goes in Phase 6 cleanup.
5. **homeassistant**: four containers (HA, Zigbee2MQTT, Mosquitto, unbound), recorder on pg01, the
   Zigbee policy re-pointed to `.114`.
   **Done 2026-11-29** (about 18:28–18:35 UTC): `.114`, `:stable`, HA, `ha-prod`, data disk untouched.
   Four Quadlets on the host network: HA 2026.11.0, Zigbee2MQTT 2.14.3, Mosquitto 2.1.2, and
   unbound from a new `images/apps/unbound` (Debian's, as the old host had). The push stops HA and
   Z2M and runs `ha-setup.py` (pushed): config files onto the disk, `secrets.yaml` and Z2M's config
   from seven Bitwarden items staged in `/run`, pinned hass-oidc-auth (sha256), the `.storage/http`
   proxy keys, first-run MQTT entry; tested in a container on a fresh and an existing disk first.
   No HACS: HA's built-in marketplace replaced it (it owns smart_irrigation's updates), so the
   push touches no other custom component. Proxy trust narrowed from the Lab /24 to proxy01's
   `.200/32`. UniFi "Lab: Home Assistant -> Zigbee" moved to `.114` (both addresses during the
   switch). Found on the way: bootc VMs have no `/etc/localtime` (UTC), so a Quadlet can't
   bind-mount it; `TZ=UTC` instead. And Podman's default capabilities lack Docker's NET_RAW, which
   HA's DHCP discovery needs (`AddCapability=NET_RAW`; a Docker app moving to Podman may need it). Checks: Z2M's config and `configuration.yaml` hash-identical
   to the old disk's, Z2M resumed its network (1 device) and MQTT, the recorder on pg01, both
   login providers through the proxy, probes and scrape jobs, greenboot, reboot test.

6. **immich, database**: from pg01 to its own Postgres (Immich's published image, extensions
   checked), still on Debian.
   **Done 2026-11-29** (immich down about 18:58–19:01 UTC): Immich's
   `postgres:17-vectorchord0.4.3-pgvector0.8.0` (pinned by digest; pgvector 0.8.0 exactly as on pg01,
   PG 17.6 vs pg01's 17.12, same major) in the compose stack, on a new 20G SSD data disk (scsi3,
   hot-plugged; photos stay on the 700G HDD disk). `DB_VECTOR_EXTENSION=pgvector`, so Immich doesn't
   move itself to VectorChord. Dry run first into a scratch database while Immich ran on pg01, then
   with immich-server/ML stopped (0 sessions on pg01): `pg_dump -Fc` streamed into
   `pg_restore --no-owner --no-acl` (78 s, 433 MB), the same seven extensions and versions, and
   **exact `count(*)` identical on all 85 tables** (e.g. 26768 assets, 181 albums, 602 people,
   12697 faces), re-counted unchanged after Immich's first start (its migrations had nothing to do).
   Rollback was pointing `immich_db_host` back at pg01, untouched. pg01's `immich` database stays
   until confirmed, then goes. Found on the way: the role's floating `release` tag upgraded Immich
   3.4.0 -> 3.4.2 (with migrations, on pg01) on the first run; now pinned (`v3.4.2`).
7. **immich, OS**: the swap; the 700G and 20G disks stay; `pg_dumps` on.
   **Done 2026-11-29** (immich down about 19:49–19:54 UTC): `.110`, `:stable`, HA, `ha-prod`.
   Server, ML, valkey and Postgres as Quadlets on a private network (only the server published);
   `/data` is the 700G HDD disk at `/var/lib/immich`, Postgres the 20G SSD at
   `/var/lib/immich_db` (mount paths take no dashes); images pinned (`v3.4.2`, valkey `9.2.1`, the
   DB image by digest). `immich-config.json` is rendered at push time from a non-secret base plus
   the Bitwarden OAuth secret. `pg_dumps` writes onto the HDD disk (not the DB's own disk); run
   once by hand: dump, globals and the `PostgresBackupStale` metric all there. Rollback copy: a
   snapshot-mode vzdump while Immich ran (35 min for ~154G on the HDD pool, so not during the
   outage), plus a `pg_dump`. **Exact `count(*)` identical on all 85 tables** before and after.
   The old `.env` (plaintext DB password), compose file and `immich-config.json` on the disk were
   deleted. The backup NAS's NFS rule in UniFi lost immich's `.155` (its NFS library was off).
8. ~~**nextcloud, disks**~~ and 9. ~~**nextcloud, OS**~~, replaced (2026-11-29) by one step: the
   old VM held only Nextcloud's default skeleton files (all 52 identical to `core/skeleton`, one
   local admin), so nextcloud was rebuilt fresh as a bootc VM with Collabora and Authentik login,
   both disks new and `pg_dumps` on (`docs/specs/2026-11-29-nextcloud-bootc-design.md`). Rollback
   copy: a vzdump of the old VM; the old VM destroyed from pets, the new one created by `tofu/lab`
   (no in-place swap: nothing to keep).
10. **pg01**: one outage for its four clients (immich left in step 6): dump, swap, NFS backup mount,
    the CNAME becomes an A record, the NFS policy and the NAS export re-pointed, `pg_dumps` to the share.
    Done 2026-11-29 (`tofu/lab/pg01.tf`): the data moved by dump/restore into a fresh cluster in the
    official `postgres:17.12` image (same minor as Debian's; all databases `C.UTF-8`), in place on
    VM 221 with its data disk. Clients were cut off by `ALTER ROLE <app> NOLOGIN` (not
    `ALLOW_CONNECTIONS false`, which also locks out the superuser and so the dump), final `pg_dump
    -Fc` per database, exact `count(*)` on all 118 tables identical after the restore. Database
    outage 21:37–21:51Z, plus ~5 min while the gateway's resolver held a negative answer for
    `pg01.<lab zone>`: the CNAME was destroyed before the A record existed, and the zone's SOA
    minimum is 300 s. Next time create the new record first, or lower the SOA minimum beforehand.
    The NAS export already allowed the whole lab subnet (no change there); the UniFi NFS policy now
    pins `.221`. `.85` was a plain DHCP lease (no reservation). Roles and databases come from
    Bitwarden on every push, so a fresh bootstrap gets empty databases; TLS stays on (self-signed,
    made once); the superuser is refused over TCP. Phase 4 complete.

**5. High stakes**: forgejo (106; hosts the registry, so VMs can't update while it's down),
runner01 (118), coderdb (120), coder (116), egress01 (117), mcpgw (119). Order, lowest risk
first: coderdb + coder together (their firewalls name each other), mcpgw, egress01, runner01,
forgejo last. Firewalls of bootc VMs come from `modules/vm_firewall` (peers by static address,
created after the first push).
  - Step 1 (2026-11-30), **coderdb + coder**: coderdb in place (pg01's pattern; the shared files
    are now `files/postgres/`), dump/restore of the `coder` database, exact counts identical on
    all 119 tables; coder rebuilt fresh at `.116` (its OS disk held only caches; the template
    moved to `tofu/lab/files/coder/proxmox-vm/`, pushed by `coder-setup.py`). Coder outage
    00:26–00:52Z; running workspaces' agents reconnected on their own. Found on the way:
      - destroying bpg's `firewall_options` doesn't turn a VM's firewall off: VM 120 came back
        with input DROP and no rules and the push waited on SSH until it was switched off by hand
        (`enable = 0`). Before moving a firewalled pets VM, turn its firewall off first.
      - `pg_restore --clean --if-exists` into an empty database fails (the drops name types that
        don't exist yet); a fresh database takes a plain restore.
      - proxy01's push ran `proxy-coder-allow` (which reloads nginx when the list changes) before
        restarting nginx; a reload can't read files the push just wrote (the `:Z` label comes
        with the restart), so the push failed while the old nginx kept serving. The push now
        writes the list with `--no-reload` and the restart loads it.
  - blade02 can run the IaC (2026-11-30): `roles/iac_tools` (just, OpenTofu, Ansible, the
    Bitwarden CLI on Node; arm64, checksummed) and its address in the VM firewalls' SSH
    allowlists. Its pushes into AgentSvc (egress01) still need a UniFi allow (step 3).
  - Step 2 (2026-11-30), **mcpgw**: in place. A 5G SSD data disk was added to the Debian VM
    first and agentgateway's SQLite copied onto it (WAL checkpointed, table counts and
    integrity identical, the 1 UI-added config resource kept), then the OS swap and import.
    agentgateway + coder-authz as Quadlets, config rendered by Tofu (same as the Ansible one but
    for JSON spacing); new UI cookie key (Bitwarden `agentgateway_app/oidc_cookie_secret`, UI
    sessions logged out once). MCP outage 01:56–02:01Z. The ollama VM's Proxmox firewall now
    names `.119` (`mcpgw.<lab zone>`); `.164`'s reservation is off.
  - Step 3 (2026-11-30), **egress01**: rebuilt fresh (nothing to keep: no CA, the allowlist is in
    git) on the agentsvc VNet at `.117` of AgentSvc (lab tfvar `agentsvc_network`; AgentSvc's
    DHCP pool shrunk to `.20–.99`). The SDN zone `coder` and both VNets moved from pets to
    `tofu/lab/sdn.tf` (pets `removed` without destroy, lab import; a fresh applier), so bootstrap
    builds the VNet before egress01. mitmproxy as a Quadlet, chrony from the base image with a
    pushed `/etc/chrony.conf`. Workspace egress/NTP outage 02:14–02:17Z. The Coder template now
    names `egress01.<lab zone>`; workspaces built from older versions ask for
    `egress01.<domain>`, a UniFi A record to the new address until they've all been updated
    (remove it in Phase 6). UniFi "Lab: blade02 -> AgentSvc SSH" lets the DR node push there.
    The lab zone isn't under `<domain>`, so the template's NO_PROXY doesn't cover it; nothing a
    workspace reaches over HTTP lives there today (apt uses its own proxy setting).
  - Step 4 (2026-11-30), **runner01**: rebuilt fresh on podman's Docker-compatible API (the
    user's choice over a dind container or a moby-based image). Proven first on a throwaway VM
    (150, same secret and labels, old runner01 stopped meanwhile) through a throwaway branch:
    app-images built and pushed, bootc-base built, ran bootc-image-builder, passed the KVM boot
    and upgrade tests and published its disk. What it took:
      - workflows build through a pinned `docker-container` BuildKit builder (buildx's default
        driver needs Docker's own daemon); works on both runners;
      - `/run/docker.sock` linked to podman's socket: the runner hands jobs the socket by the path
        it sees, and podman otherwise bind-mounts a fresh empty directory there (first two spike
        runs failed within seconds);
      - SELinux separation off between the box's containers (`containers.conf.d`);
      - the job image pulled straight from ghcr.io when the Zot cache fails it: Zot answered 503
        for its platform manifest, and podman doesn't fall back to the upstream registry on an
        error from a mirror (`CONTAINERS_REGISTRIES_CONF=/dev/null` for that one pull). Worth a
        look at Zot (aptcache01) separately.
    The runner config is assembled on the VM from the shared secret (the UUID is its first 16
    characters). `.163`'s reservation is off.
  - Step 5 (2026-11-30), **forgejo**: in place, same images (Forgejo 15.0.11, Postgres 16.16
    alpine, pinned by digest) and the same data disk, now at `/var/lib/forgejo`: no conversion.
    Rollback copies first (vzdump, a `pg_dump -Fc`); blade02's DR mirror had lab's install disk.
    Git/registry/CI outage 03:49–03:55Z. After: all 38 repos' refs identical (digest of every
    ref), row counts identical but for Forgejo's own startup cleanup (6 internal `_upload`
    placeholder versions of container uploads, 2 already-deleted branch records); web, Authentik
    login, git over SSH and HTTPS, the registry (`bootc-base:canary`) and the install disk
    download all answer; runner01 reconnected by itself; nightly `pg_dumps` added. `.151`'s
    reservation is off. **Phase 5 complete**: tofu/pets holds no VMs, Ansible only blade02 and
    the hypervisors.

**6. Cleanup**: delete retired Ansible roles and vault files, remove the LXC module and
templates 901/902, rewrite CLAUDE.md's architecture section.
  - Done 2026-11-30:
    - Ansible: the 32 roles no play used, their vars and `fix-db-passwords.yml` are gone;
      site.yml = baseline on `all:!hypervisors` + the bootstrap roles on blade02.
    - ansible-vault is gone: `garage_rpc_secret`, its last real user, comes from Bitwarden
      (`blade02/garage_rpc_secret`) through the env map (check mode: `garage.toml` unchanged);
      `fill-vault-stubs`/`vault-to-bitwarden` went with it.
    - `modules/lxc`, `modules/vm` and the empty `vm`/`lxc` blocks in platform and pets are gone;
      the boot bench (bench01, VM 900, `tofu/bench`) was destroyed and removed.
    - Workspace template: 903 was a clone of the hand-made 901, whose vendor snippet
      (`cephfs:snippets/userconfig.yaml`) installed the guest agent and curl at each clone's first
      boot. Now `images/workspace-base` (CI-built, boot-tested, pinned Debian cloud image) is 903's
      disk. Proxmox deletes a VM's ACLs with it, so replacing 903 dropped coder@pve's clone grant
      until the next apply (~10 min): the grants are now replaced with the template.
    - The snippet stays: ollama (100), the four workspaces made before this (1000–1003) and two
      hand-made guests, `numa-test` (102) and `tsexit` (999), still name it, and Proxmox won't
      start a VM whose snippet is missing.
    - Templates 901 (debian13-template) and 902 (docker-template, unused) are deleted, with
      `cephfs:snippets/cloudinit-docker.yaml`, which only 902 named. **Phase 6 complete.**

## Open items

- **Verify automatic rollback empirically** in phases 1–2: deliberately publish an image whose
  health check fails to the canary/pilot and confirm the VM rolls back, reports the old digest,
  alerts, and blocks promotion. Exit criterion for phase 2.
- Canary set and wave assignment per VM.
- Per-app data layout mapping (Debian paths → container volumes) for each phase 3–5 VM.
  Disk survey 2026-11-28 (read-only, API + `lsblk`/`df`):
  - Every old VM with a data disk has exactly one, on `scsi2`, whole-disk ext4 (no partitions, LVM
    or xfs), as the bootc mount units assume: forgejo `/opt/forgejo` (24G of 100G), actual, mealie,
    freshrss, searxng, homeassistant (`/opt/<app>`, all under 40M), immich `/opt/immich` (155G of
    700G), coderdb and pg01 `/var/lib/postgresql`, obs01 `/var/lib/prometheus` (3.6G), obs02
    `/var/lib/loki`, obs03 `/var/lib/grafana`, authentik `/opt/authentik`. Only aptcache01 has (and
    is configured for) two.
  - **State on the OS disk, no data disk**: nextcloud (`/opt/nextcloud` 2.7G + Docker data), coder
    (`/opt/coder` + Docker data), mcpgw (agentgateway SQLite in `/opt/agentgateway`). An in-place OS
    swap would erase it: each needs a new data disk and a copy of its state first
    (`reinstall-os.py` refuses a VM without a data disk unless `--stateless`). nextcloud's plan
    already adds a bulk-storage disk; whether its app state gets its own is open.
  - anamnesis (113) is an LXC with its state in its rootfs, like the tsrouters (Tailscale identity)
    and proxy01 (Let's Encrypt certs): LXC → VM needs its own plan per container.
  - pg01 also mounts its NFS backup share; its bootc VM needs that mount.
  - Docker volumes under `/var/lib/docker` may hold app state on any of these; check per VM.
    Done for Phase 4 (2026-11-29, see its prep notes): only caches and logs.
