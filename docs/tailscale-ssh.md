# SSH into the lab over the tailnet

People on the tailnet reach the lab VMs' sshd through the subnet routers (tsrouter01/02, `tofu/tsrouters.tf`:
tailscaled in a Quadlet, both advertising `var.tsrouter_routes`, failing over between them), and **the
Tailscale admin console's policy file is the control point for who reaches which VM**. This is not native
Tailscale SSH — plain sshd over the tailnet, with the ACL grants as the gate; native Tailscale SSH is
deliberately not used (nothing in the router container enables it).

## How a connection flows

```
user's device (tailnet; Linux clients need `tailscale set --accept-routes`)
  → tsrouter01/02 (approved routes; policy file decides src → dst:22)
  → SNAT to the router's lab IP → VM:22 → sshd, per-person key
```

Reachability and identity are two separate layers:

- **Reachability — the console ACLs.** A grant decides who may REACH `<vm-ip>:22` (dst = the VM's address
  or a subnet, `ip: ["tcp:22"]`). Without a grant the connection is refused or times out. The policy file
  stays console-managed (decision: no Tailscale Terraform provider, no API key): the repo contributes the
  plumbing and this runbook, not the ACLs themselves. Console-managed means drift is possible; the console
  file is the reference model.
- **Identity — Linux accounts.** `user_keys` in `terraform.tfvars` (username → public key) creates an
  account on every bootc VM and infer01: `modules/bootc_vm/files/homelab-users.sh`, run by every push
  (idempotent; no sudo, no sudoers entries). Everyone's key sits on every VM; the per-VM access split lives
  only in the console ACLs — one control point.

**SNAT stays on** (Tailscale's subnet-router default, and a decision): tailnet traffic arrives at a VM
source-NATed to the router's lab IP, so no return route is needed on UniFi or on any VM. VM logs (`last`,
the journal) show the router's IP, not the person's — that is expected; attribution comes from the account
name. Never "fix" this by disabling SNAT (`--snat-subnet-routes=false` would need a `100.64.0.0/10` return
route on every VM).

The six VMs with a Proxmox firewall (coder, coderdb, forgejo, infer01, mcpgw, egress01 —
`modules/vm_firewall`) additionally allow tcp/22 **from the two router IPs only** (`tailnet_ssh_sources`,
set in `tofu/main.tf`; the tailnet ACLs still gate who actually gets through). The other VMs take SSH from
anything routable, as on the LAN. Note: egress01 sits on AgentSvc (VLAN 31) — if that subnet isn't in
`var.tsrouter_routes`, egress01 is unreachable from the tailnet regardless; its rule is harmless but inert.

## Console setup (the policy file; by hand, once and as needed)

Keep the file default-deny: no broad `src: ["*"]` grants. Groups first, then grants that name them — one
`group:lab-ssh` for everyone who may reach the lab subnet, say:

```json
"groups": {
  "group:lab-ssh": ["alice@example.com", "bob@example.com"]
},
"acls": [
  { "action": "accept", "src": ["group:lab-ssh"], "dst": ["10.0.20.0/24"], "ip": ["tcp:22"] }
]
```

As the "who SSHes where" split matures, narrow `dst` from the whole advertised subnet to per-VM /32s:

```json
{ "action": "accept", "src": ["group:lab-ssh"], "dst": ["10.0.20.116/32"], "ip": ["tcp:22"] }
```

`dst` entries must fall inside `var.tsrouter_routes` (the values live in the gitignored
`terraform.tfvars`, not the example file).

**Recommended one-time setting**: an `autoApprovers.routes` entry mapping each advertised CIDR to
`["tag:homelab-router"]`, so a rebuilt tsrouter's routes re-approve themselves instead of waiting for a
manual click. A rebuild means a new node identity and a fresh login with the Bitwarden key
(`tailscale_router/tailscale_authkey`; console auth keys last 90 days at most — `tofu/tsrouters.tf` warns
about both). Tagged nodes have key expiry off by default; check it after a rebuild anyway.

## Adding or revoking a person

**Add:**

1. Add the public key to `user_keys` in `terraform.tfvars` (public keys are not secrets, like
   `admin_ssh_key`; the file stays gitignored) and apply (`just cluster-up`). The account appears on every
   bootc VM and infer01 with that push; nothing reboots.
2. Console: put the person in the group and check their grants cover the VMs they need.

**Revoke:** remove the ACL grant (they can't reach sshd anymore), and/or remove the `user_keys` entry and
apply — their key stops working on the next push. The account itself stays; deleting it is manual day-2.

## Testing from a tailnet device

Linux clients need `tailscale set --accept-routes` first (routes aren't accepted by default there).

1. An allowed user connects: `ssh <user>@<vm-ip>` works — on a sample VM, one of the six firewalled ones
   (e.g. coder) and infer01 (the custom-push path).
2. A user without a grant gets a refused or timed-out connection (confirms enforcement).
3. On the VM: `last` / the journal shows the router's IP (confirms SNAT) and the right account name
   (confirms attribution).

## Out of scope

Native Tailscale SSH; the Proxmox hypervisors and blade02; Coder workspaces and AgentSvc/agents (advertise
those subnets later if tailnet access to them is ever wanted); exit nodes; MagicDNS split-DNS for the lab
zone; sudo for the new accounts; per-VM key scoping (the ACLs gate instead); any Tailscale Terraform
provider or API key.