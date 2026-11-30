variable "zone" {
  description = "The lab DNS zone bootc VMs are named in (tofu/lab var.zone, e.g. l.example.com). Set in terraform.tfvars."
  type        = string
}

variable "metrics_otlp_host" {
  description = "Host whose Prometheus receives the Proxmox OpenTelemetry metrics (proxmox_metrics.tf). Null = obs01.<zone> (a bootc VM, tofu/lab/obs01.tf)."
  type        = string
  default     = null
}
