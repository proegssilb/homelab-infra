# Nextcloud on bootc, with Collabora and SSO (Phase 4, replaces steps 8–9)

## Intent

Nextcloud is meant to be the lab's Google Drive / Docs replacement: files plus editing office
documents in the browser. It was never set up properly: the live VM (103, Debian, Docker Compose)
holds only Nextcloud's default skeleton files (all 52 identical to `core/skeleton`), one local
`admin` user, a 71M Postgres and no calendar/contacts apps. So it is rebuilt fresh on a bootc VM
instead of copied, and set up properly this time.

## Goals

- Files: web UI, desktop and mobile sync clients, LAN-only.
- Office documents edited in the browser (docx/xlsx/pptx) through Collabora.
- Login through Authentik (SSO), like the other migrated apps.
- Nightly database dumps and a backup pool, like immich.

## Non-goals

- Outside access of any kind: no internet exposure, no Tailscale users from outside, no federation
  (user, 2026-11-29). Federation with a friend's instance may come someday, as its own design:
  "shove it into an isolated VPS on an isolated virtual network zone, and harden the snot out of it".
- Calendar and contacts. The user doubts the DAV clients and web UI are mature enough for that
  data. Turning them on later is `occ app:enable calendar contacts` (same database, no migration),
  ideally tried first with a test calendar.
- Copying the old instance's data: there is none worth keeping.

## Approaches considered

- **OpenCloud + Collabora** (ownCloud oCIS fork, Go, no database, plain files on disk, calendar and
  contacts through Radicale but no web UI for them). Lighter, but company-driven with a small
  community and an Android app that lags iOS. User: "needs another year or 5 to mature".
- **Nextcloud + OnlyOffice.** Better .docx fidelity, but the free edition has connection limits
  and a less open licence; no reason to prefer it here.
- **Nextcloud + Collabora (chosen, user).** The biggest ecosystem, a calendar/contacts web UI for
  later, Collabora is Nextcloud's own "Nextcloud Office".

## Design

- **VM**: VMID 103 kept (MAC, `.103`), in `tofu/lab` (`nextcloud.tf`), HA, `prevent_destroy` +
  protection, backup pool. In place like immich: vzdump of the old VM as the rollback copy,
  `reinstall-os.py 103 --migrate`, import into `tofu/lab`, the old pets entry removed, the `.148`
  UniFi reservation deleted.
- **Containers** (Quadlets on a private Podman network, images pinned, through aptcache01's Zot):
  - Nextcloud, official image (`-apache` variant); background jobs by a systemd timer running
    `cron.php` in the container every 5 min.
  - Its own PostgreSQL; `pg_dumps` onto the bulk disk (a different disk than the database).
  - Valkey (file locking and cache).
  - Collabora CODE (`collabora/code`), on the same VM (8G RAM is enough).
- **Disks**: `scsi2` 20G on `ceph-ssd-pool` (Nextcloud's `/var/www/html` with config and apps,
  Postgres); `scsi3` 200G on `ceph-hdd-pool`, thin, growable (user files as `datadirectory`,
  outside `html`, plus the dumps).
- **Names**: `nc.<domain>` (Nextcloud; the existing vhost name, kept) and `office.<domain>` (Collabora, which the browser loads
  directly) as proxy01 vhosts, default-deny to workspaces as usual. Collabora's WOPI allowlist =
  this Nextcloud only; the two reach each other by lab-zone names.
- **Login**: an Authentik provider + app in `tofu/pets/authentik_apps.tf`; Nextcloud's `user_oidc`
  app, client secret from Bitwarden; accounts created on first login. A local admin stays as the
  break-glass login (direct-login URL, password from Bitwarden). Sync clients use app passwords.
- **Config** rendered by Tofu, applied by the push with `occ` (idempotent): trusted domains,
  `trusted_proxies` = proxy01, `overwriteprotocol https`, Redis, `richdocuments` pointed at
  `office.<domain>`, `user_oidc` provider.
- **My calls** (user can override): apps that only talk to the outside world are disabled to match
  LAN-only: federation (`federation` disabled; `federatedfilesharing` and
  `lookup_server_connector` are always on in Nextcloud 35, so their server-to-server sharing and
  lookup-server settings are switched off instead) and
  phone-home ones (`survey_client`, `nextcloud_announcements`, `firstrunwizard`); `recognize`
  and `app_api` not installed (photos are immich's job). New installs on the
  `datadirectory` disk start empty of skeleton files (`skeletondirectory` = '').

## Left to the builder

Exact image versions/digests, Quadlet details, the greenboot check (Nextcloud `status.php`
reporting installed and not in maintenance, Collabora's `/hosting/discovery`), probe entries, and
the cutover order (vhosts and DNS before the swap, as with immich).
