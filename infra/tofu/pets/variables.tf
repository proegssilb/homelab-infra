variable "proxmox_node" {
  description = "Proxmox node to place pets VMs on."
  type        = string
  default     = "pve01"
}

variable "template_node" {
  description = "Proxmox node for the Coder workspace template VM 903 (default: var.proxmox_node)."
  type        = string
  default     = ""
}

variable "datastore" {
  description = "Proxmox storage ID for VM disks."
  type        = string
  default     = "local-lvm"
}

variable "domain" {
  description = "Base domain for OIDC redirect URIs and application launch URLs (e.g. i.example.com)."
  type        = string
}

variable "oidc_client_secrets" {
  description = "Map of app slug to OIDC client secret. Set via TF_VAR_oidc_client_secrets in .env."
  type        = map(string)
  sensitive   = true
}



variable "coder_proxmox_password" {
  description = "Password for coder@pve (Coder's workspace provisioner). Set via TF_VAR_coder_proxmox_password in .env; the coder VM reads the same Bitwarden item (coder/coder_proxmox_password, tofu/lab/coder.tf)."
  type        = string
  sensitive   = true
}

variable "zone" {
  description = "The lab DNS zone bootc VMs are named in (tofu/lab var.zone, e.g. l.example.com). Set in terraform.tfvars."
  type        = string
}

variable "agentgateway_ui_client_secret" {
  description = "OIDC client secret for agentgateway's UI (Authentik app agentgateway-ui). The mcpgw VM reads the same Bitwarden value (agentgateway_app/agentgateway_ui_client_secret, tofu/lab/mcpgw.tf)."
  type        = string
  sensitive   = true
}

variable "workspace_disk_url" {
  description = "Override for the Coder workspace base disk's download URL (coder_proxmox.tf). Null = Forgejo's package. In a rebuild from scratch (Forgejo empty), blade02's DR copy: http://<blade02>:3902/workspace-base-<workspace_disk_version>.qcow2 (roles/bootc_disk_mirror)."
  type        = string
  default     = null
}
