terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.124.0"
    }
    authentik = {
      source = "goauthentik/authentik"
      # Keep the minor in step with Authentik's image (authentik.tf), so an `init -upgrade`
      # can't pull a provider newer than the server's API.
      version = "~> 2026.5.2"
    }
    dns = {
      source  = "hashicorp/dns"
      version = "~> 3.6"
    }
  }
  required_version = ">= 1.8"
}
