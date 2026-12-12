variable "proxmox_node" {
  description = "Node for initial VM placement and for downloading the install disk (to shared cephfs)."
  type        = string
}

variable "datastore" {
  description = "Storage for OS disks and cloud-init drives (e.g. ceph-ssd-pool)."
  type        = string
}

variable "admin_ssh_key" {
  description = "SSH public key for the `admin` user on bootc VMs."
  type        = string
}

variable "domain" {
  description = "The lab's base domain (VMs' search domain; the registry is code.<domain>)."
  type        = string
}

variable "zone" {
  description = "The Tofu-managed DNS zone dns01 serves (e.g. l.example.com); UniFi forwards it to dns01."
  type        = string
}

variable "network" {
  description = "Lab network for bootc VMs: subnet CIDR (VMID = host part), gateway, DNS servers, and the DHCP pool's first/last host numbers."
  type = object({
    subnet      = string
    gateway     = string
    dns_servers = list(string)
    dhcp_first  = number
    dhcp_last   = number
  })
}

variable "dns_update_from" {
  description = "CIDRs dns01 accepts RFC 2136 updates from (TSIG is required on top): the networks the workstation and blade02 run Tofu from."
  type        = list(string)
}

variable "dns_update_key_secret" {
  description = "TSIG secret for record updates to dns01. Comes from Bitwarden (dns/tsig-tofu) as TF_VAR_dns_update_key_secret via secrets.env.map; never in tfvars."
  type        = string
  sensitive   = true
}

variable "install_disk_url" {
  description = "Override for the install disk's download URL. Null = Forgejo's package. In a rebuild from scratch, blade02's DR copy: http://<blade02>:3902/bootc-base-<install_disk_version>.qcow2 (roles/bootc_disk_mirror)."
  type        = string
  default     = null
}

variable "install_disk_version" {
  description = "Override for the install disk's version (bootc-base-disk). Null = the one :stable points at, read from Forgejo's registry on each plan. In a rebuild from scratch (Forgejo empty), the newest on blade02's DR copy (its bootc_disk_mirror_newest_info metric, or the bucket listing), set together with install_disk_url."
  type        = string
  default     = null
}

variable "tsrouter_routes" {
  description = "Subnets the Tailscale subnet routers advertise into the tailnet (tsrouters.tf), e.g. [\"10.0.1.0/24\"]. Private site values: set in terraform.tfvars."
  type        = list(string)
}

variable "proxmox_ui_nodes" {
  description = "Proxmox nodes behind the proxmox.<domain> vhost (proxy.tf), as short names; each is <node>.<domain>:8006."
  type        = list(string)
}

variable "proxy_default_deny" {
  description = "Source CIDRs every proxy vhost refuses unless it sets `access_deny: []` (proxy.tf): the Coder workspaces' and agent support VMs' subnets."
  type        = list(string)
}

variable "freshrss_default_user" {
  description = "FreshRSS's default user (shown to visitors who aren't logged in): the Authentik username of the main reader. Logins are SSO; this only picks whose public view is the default."
  type        = string
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]{1,64}$", var.freshrss_default_user))
    error_message = "A FreshRSS username: letters, digits, _ . - only."
  }
}

variable "anamnesis_bootstrap_admin" {
  description = "ANAMNESIS_BOOTSTRAP_ADMIN: the Authentik user Anamnesis makes its first admin (only acts on a database without one)."
  type        = string
}

variable "pg01_backup_nfs" {
  description = "NFS share on the backup NAS for pg01's nightly dumps (pg01.tf): server name and export path. Site-specific, so it lives in the gitignored tfvars."
  type = object({
    server = string
    path   = string
  })
  validation {
    condition     = !strcontains(var.pg01_backup_nfs.server, "{{") && !strcontains(var.pg01_backup_nfs.path, "{{")
    error_message = "pg01_backup_nfs holds a literal value: no Ansible {{ placeholders }} (Tofu doesn't expand them)."
  }
}

variable "admin_sources" {
  description = "Addresses allowed in on SSH through the VM firewalls (modules/vm_firewall): where Tofu pushes from."
  type        = list(string)
}

variable "coder_workspace_nodes" {
  description = "Proxmox nodes for Coder workspaces (coder.tf): the node holding coder-template (VM 903, coder_proxmox.tf) and the nodes workspaces may land on."
  type = object({
    template_node = string
    nodes         = list(string)
  })
}

variable "agentsvc_network" {
  description = "The agent support services' network (UniFi AgentSvc, VLAN 31) for egress01: subnet (VMID = host part), gateway, DNS servers and the DHCP pool's first/last host numbers, as var.network."
  type = object({
    subnet      = string
    gateway     = string
    dns_servers = list(string)
    dhcp_first  = number
    dhcp_last   = number
  })
}

variable "agents_cidr" {
  description = "Coder workspace subnet (UniFi Agents, VLAN 30), e.g. 10.0.30.0/24: Coder SSHes into it, and egress01 serves it."
  type        = string
}

# Coder's Proxmox objects (coder_proxmox.tf) and the Authentik apps (authentik_apps.tf)

variable "workspace_disk_url" {
  description = "Override for the Coder workspace base disk's download URL (coder_proxmox.tf). Null = Forgejo's package. In a rebuild from scratch (Forgejo empty), blade02's DR copy: http://<blade02>:3902/workspace-base-<workspace_disk_version>.qcow2 (roles/bootc_disk_mirror)."
  type        = string
  default     = null
}

variable "workspace_disk_version" {
  description = "Override for the Coder workspace base disk's version (workspace-base-disk). Null = the newest release version on Forgejo, read on each plan. In a rebuild from scratch (Forgejo empty), the newest on blade02's DR copy (the bucket listing), set together with workspace_disk_url."
  type        = string
  default     = null
}

variable "coder_proxmox_password" {
  description = "Password for coder@pve (Coder's workspace provisioner). TF_VAR_coder_proxmox_password from Bitwarden; the coder VM reads the same item (coder/coder_proxmox_password, coder.tf)."
  type        = string
  sensitive   = true
}

variable "oidc_client_secrets" {
  description = "Map of app slug to OIDC client secret (authentik_apps.tf). TF_VAR_oidc_client_secrets from Bitwarden."
  type        = map(string)
  sensitive   = true
}

variable "agentgateway_ui_client_secret" {
  description = "OIDC client secret for agentgateway's UI (Authentik app agentgateway-ui). The mcpgw VM reads the same Bitwarden value (agentgateway_app/agentgateway_ui_client_secret, mcpgw.tf)."
  type        = string
  sensitive   = true
}

variable "coder_llm_client_secret" {
  description = "Client secret of Authentik app coder-llm, Coder's external auth for the lab models. The coder VM reads the same Bitwarden item (coder/coder_llm_client_secret, coder.tf)."
  type        = string
  sensitive   = true
}

variable "infer01" {
  description = <<-EOT
    The GPU VM (tofu/infer01.tf), replacing the hand-made ollama VM. Off until its cutover
    (docs/bootc-vm-operations.md, "GPU VM cutover"):
      enabled           create it (and its DNS record, firewall, disk download)
      node              the node with the cards (the VM is pinned there: no HA, no migration)
      gpus              the cards to pass through, as cluster PCI mappings this state creates:
                        from `lspci -nnD` and `pvesh get /nodes/<node>/hardware/pci` on that node:
                        path (e.g. 0000:01:00.0), id (vendor:device, e.g. 10de:1234),
                        subsystem_id (vendor:device), iommu_group. Empty: the VM runs without
                        them (the data copy step of the cutover, while the old VM holds them)
      os_datastore      the OS and EFI disks (default: var.datastore); must be reachable from node
      models_datastore  the models disk (default local-lvm: on the node, fastest model loads)
      models_size       GiB
      memory            MiB (default 53248, the ollama VM's; the node has 64 GiB, so while the old
                        VM still runs, the cutover's copy step gives this one a few GiB)
  EOT
  type = object({
    enabled = optional(bool, false)
    node    = optional(string, "grunt")
    gpus = optional(list(object({
      path         = string
      id           = string
      subsystem_id = string
      iommu_group  = number
    })), [])
    os_datastore     = optional(string)
    models_datastore = optional(string, "local-lvm")
    models_size      = optional(number, 500)
    memory           = optional(number, 53248)
  })
  default = {}
}

variable "gpu_disk_version" {
  description = "bootc-gpu-disk version for a new GPU VM. Null: the one :pinned points at (scripts/disk-version.py). Set it in a rebuild from scratch, with gpu_disk_url."
  type        = string
  default     = null
}

variable "gpu_disk_url" {
  description = "Where to download the bootc-gpu disk from instead of Forgejo (blade02's DR copy). Null: Forgejo."
  type        = string
  default     = null
}
