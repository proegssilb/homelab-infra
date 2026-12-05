# kb01: self-hosted knowledge bases (design)

## Ask

"Add some knowledge bases to the setup. Context7, Project Nomad, maybe some other stuff." Fully
self-hosted (user: "is there no self-hosted similar thing?"), so no Context7. Project Nomad's knowledge
part is Kiwix, so Kiwix is what we run, not Nomad.

Scope is that: MCP servers with the knowledge bases, added to the existing gateway. Nothing else
about the gateway changes.

## Approaches (picked: A)

- **A. New bootc VM `kb01`, its MCP servers added as targets on mcpgw** (picked by the user).
- B. Project Nomad on a Debian VM: off-pattern, no auth, no MCP. Rejected.
- C. Everything on mcpgw: hundreds of GB and a scraper on the gateway. Rejected.

## Design

### kb01 VM (`tofu/kb01.tf`, `modules/bootc_vm`)

- On the **AgentSvc VNet** (VLAN 31): user's rule, every MCP-server VM goes there (2026-12-05).
  Static address in `agentsvc_network`, like egress01 (`bridge = proxmox_sdn_vnet.agentsvc.id`).
  VMID 121 *(Claude's call)*; DNS `kb01.<zone>`; HA.
- 4 cores, 8 GB RAM *(Claude's call)*.
- Data disks:
  - **400 GB `ceph-hdd-pool`**, `/var/lib/kiwix`, `backup = false` (user: 400 GB, so a refresh
    downloads the new Wikipedia beside the old one).
  - 20 GB `ceph-ssd-pool`, `/var/lib/grounded_docs`, backed up (the library index is the user's
    curation).
  - 5 GB `ceph-ssd-pool`, `/var/lib/embeddings`, `backup = false`.
- VM firewall (`modules/vm_firewall`): 8000 + 6280 from mcpgw, 6280 from `admin_sources` (Grounded
  Docs' UI), admin SSH, the node_exporter scrape.

### Content (~240 GB), `local.kb01_zims`

Wikipedia English **with images** (119 GB; user: "silly humans like visuals"), Stack Overflow
(107 GB), unix/serverfault/superuser/askubuntu/dba/security/softwareengineering/codereview/
networkengineering/devops Stack Exchange (~11 GB), Arch + Gentoo wikis, ~22 DevDocs sets (python,
javascript, typescript, rust, go, node, react, postgresql, docker, kubernetes, kubectl, bash, git,
opentofu, terraform, nginx, css, html, sqlite, ansible, man, http). DevDocs ZIMs are title-search only.

### ZIM sync (`kb01-zim-sync`, stdlib Python + systemd timer)

Weekly at 01:00 and once per push: per entry, newest version from the OPDS catalog
(`library.kiwix.org/catalog/v2/entries?name=…`); if missing, download to `.part` (resumable), verify
the `.meta4` SHA-256, rename into place, delete the older dated file, restart openzim-mcp. Failures
leave the old file serving. Freshness metric via node_exporter textfile; alert `KiwixSyncStale`
(> 30 days), not in `fire.yml`. *(Claude's calls.)*

### Containers (Quadlets, images pinned by digest)

- **openzim-mcp** `ghcr.io/cameronrye/openzim-mcp:3.5.2`: ZIMs read-only, streamable HTTP :8000
  `/mcp`, bearer token from Bitwarden `kb01/openzim_mcp_token`.
- **Grounded Docs** `ghcr.io/arabold/docs-mcp-server:3.5.0`: :6280 (UI + `/mcp`),
  `DOCS_MCP_TELEMETRY=false`; libraries added by the user in its UI (`http://kb01.<zone>:6280`, no
  vhost: the UI has no login).
- **Embeddings**: llama.cpp server, CPU, Qwen3-Embedding-0.6B GGUF (pinned URL + SHA-256), private
  Podman network with Grounded Docs only. *(Claude's call.)*

### mcpgw

- `mcp_targets` gain `kiwix` (bearer via `backendAuth`) and `docs`. Tools appear as
  `kiwix_zim_search`, `docs_search_docs`, … at the existing `mcp.<domain>/mcp`, Authentik login,
  homelab-admins get everything (unchanged).
- No agentgateway upgrade, no new hosts, no auth changes.

### Network

- UniFi (user, by hand): allow mcpgw (Lab, `.119`) → kb01 TCP 8000, 6280; admin machines → kb01
  6280; obs01 → kb01 9100 if not already covered. Pushes into AgentSvc are already allowed.

## Out of scope (decided 2026-12-05, separate work later)

- Two gateways (`agw.` human / `cai.` Coder workspaces) on AgentSvc, agentgateway 1.8.
- Coder workspaces using these tools, with Authentik identity rather than workspace tokens.

## Left to the builder

Quadlet details, the sync script's internals, DevDocs list tweaks.
