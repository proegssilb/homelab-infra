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
      version = "~> 2026.8.0"
    }
    dns = {
      source  = "hashicorp/dns"
      version = "~> 3.6"
    }
    # data.external.stable_disk (main.tf): which install disk :stable points at.
    external = {
      source  = "hashicorp/external"
      version = "~> 2.3"
    }
  }
  required_version = ">= 1.8"
}
