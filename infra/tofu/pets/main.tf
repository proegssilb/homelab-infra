# pets — Proxmox and Authentik objects that aren't VMs
#
# Every VM lives in tofu/lab as a bootc VM since Phase 5. What's left here:
# Authentik apps (authentik_apps.tf), Coder's Proxmox objects (coder_proxmox.tf)
# and the firewall of the hand-made ollama VM (ollama_firewall.tf).
#
# IMPORTANT: blade02 is the permanent management/bootstrap node.
# It hosts the Garage S3 backend that stores all OpenTofu state.
# It must not be destroyed via automation. It is provisioned manually
# and is NOT in any state directory.
