variable "node_name" {
  description = "Any cluster node (the API answers for a VM through any node)."
  type        = string
}

variable "vm_id" {
  description = "The VM (module.<vm>.vmid, so the rules wait for the VM)."
  type        = number
}

variable "ip" {
  description = "The VM's static address (module.<vm>.ip): its only allowed source address."
  type        = string
}

variable "admin_sources" {
  description = "Addresses allowed in on SSH (where Tofu pushes from)."
  type        = list(string)
}

variable "tailnet_ssh_sources" {
  description = "Addresses tailnet SSH arrives from: the subnet routers' lab IPs (tailscaled source-NATs tailnet traffic to them; docs/tailscale-ssh.md). Who actually gets through is decided by the tailnet ACLs, not here. Empty: no rule."
  type        = list(string)
  default     = []
}

variable "scrape_source" {
  description = "Prometheus' address (obs01), allowed in on node_exporter's port."
  type        = string
}

variable "output_policy" {
  description = "ACCEPT, or DROP for a VM treated as exposed (then every outbound need is a rule)."
  type        = string
  default     = "ACCEPT"

  validation {
    condition     = contains(["ACCEPT", "DROP"], var.output_policy)
    error_message = "output_policy is ACCEPT or DROP."
  }
}

variable "internet_ipset" {
  description = "Create the ipset `internet` (public IPv4), for rules with dest +guest/internet."
  type        = bool
  default     = false
}

variable "rules" {
  description = "The VM's own rules, after the shared ones: objects with type, action, comment and any of proto, dport, sport, macro, source, dest."
  type        = list(any)
  default     = []
}
