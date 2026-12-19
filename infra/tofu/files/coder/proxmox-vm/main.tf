# Coder template: one Proxmox VM per workspace, VMID 1000-1999.
#
# Pushed to Coder by the coder VM's push (tofu/coder.tf, files/coder/coder-setup.py), with
# the variables Tofu renders. Proxmox credentials (coder@pve, fenced to the "coder" pool) come
# from PROXMOX_VE_* in the Coder server's environment.
#
# Agent bootstrap: cloud-init adds a Coder-owned SSH key for user "coder"; on
# every start, Coder SSHes in and (re)writes the agent's token + systemd unit.
# This avoids snippets, which would need root SSH to a Proxmox node.

terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.19"
    }
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.120.0"
    }
    forgejo = {
      source  = "svalabs/forgejo"
      version = "~> 1.7.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "coder" {}

provider "proxmox" {
  # endpoint, username, password from PROXMOX_VE_ENDPOINT/_USERNAME/_PASSWORD.
}

provider "forgejo" {
  # host, api_token from FORGEJO_HOST/FORGEJO_API_TOKEN: the deploy-key proxy
  # on proxy01 and Coder's token for it — not a Forgejo token. The proxy holds
  # the real one and passes only the deploy-key calls (see
  # tofu/files/proxy/forgejo-keys.conf.tftpl).
}

# ── Template variables (set by `coder templates push --variable`) ──────────────

variable "clone_template_vmid" {
  description = "VMID of the cloud-init template to clone."
  type        = number
}

variable "clone_template_node" {
  description = "Node holding the cloud-init template."
  type        = string
}

variable "nodes" {
  description = "Comma-separated Proxmox nodes workspaces may be placed on."
  type        = string
}

variable "datastore" {
  description = "Storage for workspace disks and the cloud-init drive."
  type        = string
}

variable "bridge" {
  type    = string
  default = "vmbr0"
}

variable "cpu_type" {
  description = "QEMU CPU model for workspaces. Every node must support it; not \"host\"."
  type        = string
  default     = "x86-64-v3"
}

# Disk throttles on the workspace's OS disk (MB/s and IOPS, per direction).
variable "disk_iops" {
  type    = number
  default = 1000
}

variable "disk_iops_burst" {
  type    = number
  default = 4000
}

variable "disk_read_mbps" {
  type    = number
  default = 200
}

variable "disk_read_mbps_burst" {
  type    = number
  default = 400
}

variable "disk_write_mbps" {
  type    = number
  default = 100
}

variable "disk_write_mbps_burst" {
  type    = number
  default = 200
}

variable "vlan_id" {
  description = "VLAN tag for the workspace NIC (0 = untagged). Workspaces belong on the Agents VLAN, fenced off from the rest of the lab by the UniFi firewall; every node in var.nodes needs a VLAN-aware bridge."
  type        = number
  default     = 0
}

variable "agents_cidr" {
  description = "Subnet of the workspace network (e.g. 10.0.30.0/24). No DHCP there: each workspace gets the static address cidrhost(agents_cidr, 10 + vmid - vmid_min), the gateway is the first host, and the VM firewall pins the NIC to that one address."
  type        = string
}

variable "ssh_sources" {
  description = "Comma-separated addresses the workspace VM firewall accepts SSH from. Must include the Coder server, which installs the agent over SSH."
  type        = string
}

variable "pool" {
  description = "Proxmox pool the coder@pve user is fenced to."
  type        = string
  default     = "coder"
}

variable "vmid_min" {
  type    = number
  default = 1000
}

variable "vmid_max" {
  type    = number
  default = 1999
}

variable "ssh_public_key_path" {
  type    = string
  default = "/etc/coder-workspaces/id_ed25519.pub"
}

variable "ssh_private_key_path" {
  type    = string
  default = "/etc/coder-workspaces/id_ed25519"
}

variable "forgejo_ssh_url_prefix" {
  description = "Forgejo SSH clone URL up to owner/repo, e.g. ssh://git@code.example.com:2222/. Repos under it (or under forgejo_web_url_prefix) get a per-workspace deploy key."
  type        = string
}

variable "forgejo_web_url_prefix" {
  description = "Forgejo web URL up to owner/repo, e.g. https://code.example.com/. Such repo URLs are cloned over SSH with the deploy key instead."
  type        = string
}

# ── Egress: what workspaces use instead of the open internet ───────────────────

variable "egress_proxy_url" {
  description = "HTTP(S) proxy for workspace sessions (mitmproxy on egress01), e.g. http://egress01.example.com:8080."
  type        = string
}

variable "no_proxy" {
  description = "Comma-separated NO_PROXY for workspace sessions: lab names reached directly (Coder, Forgejo), never through the egress proxy (which refuses private addresses anyway)."
  type        = string
}

variable "llm_base_url" {
  description = "OpenAI-compatible base URL of the lab's local models (agentgateway on mcpgw), e.g. https://mcp.example.com/llm/v1. Called through the workspace's llm-auth-proxy with the owner's Authentik token. Empty: no Kilo Code config or proxy."
  type        = string
  default     = ""
}

variable "apt_proxy_url" {
  description = "apt proxy for workspaces (the lab apt cache), e.g. http://aptcache01.example.com:3142."
  type        = string
}

variable "ntp_server" {
  description = "NTP server for workspaces (chrony on egress01), so they need no internet NTP."
  type        = string
}

# ── Workspace parameters ───────────────────────────────────────────────────────

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

data "coder_parameter" "node" {
  name         = "node"
  display_name = "Proxmox node"
  description  = "Where the VM is first placed. Cannot change after creation."
  type         = "string"
  default      = split(",", var.nodes)[0]
  mutable      = false
  dynamic "option" {
    for_each = split(",", var.nodes)
    content {
      name  = option.value
      value = option.value
    }
  }
}

data "coder_parameter" "cores" {
  name         = "cores"
  display_name = "CPU cores"
  type         = "number"
  default      = 2
  mutable      = true
  validation {
    min = 1
    max = 8
  }
}

data "coder_parameter" "memory" {
  name         = "memory"
  display_name = "Memory (MiB)"
  type         = "number"
  default      = 4096
  mutable      = true
  option {
    name  = "2 GiB"
    value = 2048
  }
  option {
    name  = "4 GiB"
    value = 4096
  }
  option {
    name  = "8 GiB"
    value = 8192
  }
  option {
    name  = "16 GiB"
    value = 16384
  }
}

data "coder_parameter" "disk_size" {
  name         = "disk_size"
  display_name = "Disk size (GiB)"
  type         = "number"
  default      = 30
  mutable      = true
  validation {
    min       = 20
    max       = 200
    monotonic = "increasing"
  }
}

data "coder_parameter" "repo_url" {
  name         = "repo_url"
  display_name = "Git repository (optional)"
  description  = <<-EOT
    Cloned into /home/coder on first start; later starts leave it alone.
    Forgejo (https://code.<domain>/owner/repo or
    ssh://git@code.<domain>:2222/owner/repo.git): the workspace gets its own
    deploy key with push access to that one repo, deleted with the workspace.
    Protect main on the repo: deploy keys must not be allowed to push there.
    Other hosts: public HTTPS clones only; there is no key for them.
  EOT
  type         = "string"
  default      = ""
  mutable      = true
}

# ── VMID selection: lowest free ID in [vmid_min, vmid_max] ─────────────────────
#
# coder@pve only sees VMs in its pool plus the template, so an ID taken by a
# VM outside the pool is invisible here; Proxmox then rejects the clone and the
# build fails rather than touching that VM. The chosen ID is only used at
# creation (ignore_changes below), so later builds don't move the VM.

data "proxmox_virtual_environment_vms" "visible" {}

locals {
  used_vmids = toset([for v in data.proxmox_virtual_environment_vms.visible.vms : v.vm_id])
  free_vmids = [for id in range(var.vmid_min, var.vmid_max + 1) : id if !contains(local.used_vmids, id)]

  vm_name = lower("coder-${data.coder_workspace_owner.me.name}-${data.coder_workspace.me.name}")
  started = data.coder_workspace.me.start_count == 1
}

# The VMID picked at creation, frozen: the MAC and the static IP derive from it,
# so later builds (where free_vmids no longer contains it) must not re-pick.
resource "terraform_data" "vmid" {
  input = try(local.free_vmids[0], null)

  lifecycle {
    ignore_changes = [input]
    precondition {
      condition     = length(local.free_vmids) > 0
      error_message = "No free VMID left in ${var.vmid_min}-${var.vmid_max}."
    }
  }
}

locals {
  vmid = terraform_data.vmid.output
  # Same scheme as the lab VMs (tofu/modules/vm): 02:00:00:00:<vmid/256>:<vmid%256>.
  mac        = format("02:00:00:00:%02x:%02x", floor(local.vmid / 256), local.vmid % 256)
  ip         = cidrhost(var.agents_cidr, 10 + local.vmid - var.vmid_min)
  gateway_ip = cidrhost(var.agents_cidr, 1)
  prefix_len = split("/", var.agents_cidr)[1]
}

# ── Git credentials: one Forgejo deploy key per workspace ─────────────────────
#
# The workspace gets an SSH key that can push to the one repo it was created
# for, and nothing else. Not tied to start_count, so it survives stop/start
# and is deleted (key and Forgejo deploy key) with the workspace. The private
# key sits in this workspace's Terraform state in Coder's database.
#
# Coder's own per-user key (`coder gitssh`) stays reachable from inside any
# workspace through the agent API, so it must not be registered on Forgejo or
# GitHub; GIT_SSH_COMMAND below stops git from offering it.

locals {
  repo_url = trimspace(data.coder_parameter.repo_url.value)

  # owner/repo when repo_url points at this Forgejo, "" otherwise.
  forgejo_rest = (
    startswith(local.repo_url, var.forgejo_ssh_url_prefix) ? trimprefix(local.repo_url, var.forgejo_ssh_url_prefix) :
    startswith(local.repo_url, var.forgejo_web_url_prefix) ? trimprefix(local.repo_url, var.forgejo_web_url_prefix) :
    ""
  )
  forgejo_parts = split("/", trimsuffix(trimsuffix(local.forgejo_rest, "/"), ".git"))
  is_forgejo    = length(local.forgejo_parts) == 2 && alltrue([for p in local.forgejo_parts : length(p) > 0])
  forgejo_owner = local.is_forgejo ? local.forgejo_parts[0] : ""
  forgejo_repo  = local.is_forgejo ? local.forgejo_parts[1] : ""

  # Forgejo repos are always cloned over SSH, so the deploy key can push.
  clone_url = local.is_forgejo ? "${var.forgejo_ssh_url_prefix}${local.forgejo_owner}/${local.forgejo_repo}.git" : local.repo_url

  deploy_key_path = "/home/coder/.ssh/deploy_key"

  # Coder owner and workspace names are lowercase letters, digits and dashes.
  agent_git_name  = "Coder agent (${data.coder_workspace_owner.me.name}/${data.coder_workspace.me.name})"
  agent_git_email = "${data.coder_workspace.me.name}.${data.coder_workspace_owner.me.name}@coder-agent.invalid"

  apt_proxy_conf = <<-EOT
    // Managed by the Coder template: packages through the lab apt cache.
    Acquire::http::Proxy "${var.apt_proxy_url}";
    Acquire::https::Proxy "${var.apt_proxy_url}";
  EOT

  # Empty FallbackNTP: no silent fallback to internet pools.
  timesyncd_conf = <<-EOT
    # Managed by the Coder template: time from egress01, not the internet.
    [Time]
    NTP=${var.ntp_server}
    FallbackNTP=
  EOT
}

data "forgejo_repository" "repo" {
  count = local.is_forgejo ? 1 : 0
  owner = local.forgejo_owner
  name  = local.forgejo_repo
}

resource "tls_private_key" "deploy" {
  count     = local.is_forgejo ? 1 : 0
  algorithm = "ED25519"
}

resource "forgejo_deploy_key" "workspace" {
  count         = local.is_forgejo ? 1 : 0
  repository_id = data.forgejo_repository.repo[0].id
  key           = trimspace(tls_private_key.deploy[0].public_key_openssh)
  title         = "coder ${data.coder_workspace_owner.me.name}/${data.coder_workspace.me.name}"
  read_only     = false
}

# ── Lab models as the workspace's owner ────────────────────────────────────────
# agentgateway's LLM routes on mcpgw take the *user's* Authentik token (app
# coder-llm), never a workspace token. The owner links Authentik once in Coder
# (external auth "authentik", asked for below); Coder keeps and refreshes the
# token. llm-auth-proxy (llm_auth_proxy.py, 127.0.0.1:4141) fetches it from the
# agent API and adds it to each request, so Kilo Code and code-server Chat point
# at the proxy and hold no token at all.
data "coder_external_auth" "authentik" {
  count = var.llm_base_url != "" ? 1 : 0
  id    = "authentik"
}

locals {
  # "https://mcp.example.com/llm/v1" -> origin "https://mcp.example.com", path "/llm/v1".
  llm_url_parts = var.llm_base_url != "" ? regex("^(https?://[^/]+)(.*)$", var.llm_base_url) : ["", ""]
  llm_proxy_url = "http://127.0.0.1:4141${local.llm_url_parts[1]}"
  llm_proxy_key = "set-by-llm-auth-proxy" # ignored: the proxy replaces it
}

# ── Coding agents: Pi and Kilo Code on the lab's local models ──────────────────
#
# One model, qwen4 (Qwen4-35B-A3B on both GPUs), for every agent; qwen4-fast is
# the same model with thinking off, for titles and summaries (Ollama's second
# slot). Pi is the terminal agent and what issue-queue drives; Kilo Code (a fork
# of OpenCode) is the editor extension. Same models, two config formats:
#
# - Kilo: KILO_CONFIG (agent env below), merged over the user's own
#   ~/.config/kilo/kilo.jsonc, so it can be rewritten on every start.
# - Pi: ~/.pi/agent/models.json (the lab provider, template-owned, rewritten on
#   every start) and the template's keys merged into ~/.pi/agent/settings.json,
#   which Pi writes too (pi_settings.py keeps the user's own keys and packages).
#
# limit.context / contextWindow is Ollama's real window (OLLAMA_CONTEXT_LENGTH on
# the ollama VM). Both agents fit each request's max_tokens into what they think
# is left of it, counting reasoning Qwen's template drops, so near a full window
# a turn ends cut off mid-thought with no answer. Kilo just errors out; Pi gets
# two extensions: pi_lab_output_cap.ts (a fixed cap for the lab's models instead
# of the shrinking one) and pi-continuity (an npm package, pinned below: a turn
# cut off at the cap, an empty reply or a dropped stream gets another turn).
locals {
  lab_context = 262144
  lab_output  = 32768

  kilo_config_path = "/home/coder/.config/kilo/lab.jsonc"
  kilo_model       = { tool_call = true, reasoning = true, limit = { context = local.lab_context, output = local.lab_output } }
  kilo_cloud_model = merge(local.kilo_model, { limit = { context = 131072, output = 32768 } })
  kilo_config = jsonencode({
    "$schema"         = "https://app.kilo.ai/config.json"
    enabled_providers = ["lab"]
    share             = "disabled"
    autoupdate        = false
    provider = {
      lab = {
        npm  = "@ai-sdk/openai-compatible"
        name = "Lab (local models)"
        options = {
          baseURL = local.llm_proxy_url
          apiKey  = local.llm_proxy_key
          timeout = 3600000 # long prompts: prefill alone can take minutes
        }
        models = {
          "qwen4"      = merge(local.kilo_model, { name = "Qwen4 35B-A3B" })
          "qwen4-fast" = merge(local.kilo_model, { name = "Qwen4 35B-A3B (no thinking)", reasoning = false })
          # Cloud comparison models through OpenRouter (mcpgw's llm_models).
          "glm-fat"             = merge(local.kilo_cloud_model, { name = "GLM 5.3 (OpenRouter)" })
          "kimi-k3"             = merge(local.kilo_cloud_model, { name = "Kimi K3.1 Pro (OpenRouter)", limit = { context = 409600, output = 32768 } })
          "deepseek-v4.1-flash" = merge(local.kilo_cloud_model, { name = "DeepSeek V4.1 Flash (OpenRouter)" })
        }
      }
    }
    model       = "lab/qwen4"
    small_model = "lab/qwen4-fast"
  })

  # Pi. The provider is plain OpenAI chat completions with the compat flags set
  # by hand (Pi guesses them from the URL, and a localhost URL looks like
  # OpenAI's own API): reasoning_effort for thinking, no `store`, no developer
  # role. qwen4's thinking levels are Ollama's; "off" must be mapped to "none",
  # or Pi sends nothing and the model thinks at its default (high).
  # maxTokens is the fixed cap pi_lab_output_cap.ts sends: 64k for qwen4 (~14
  # min at qwen4's speed, so a runaway reply ends well before the 1 h gateway
  # timeout).
  pi_dir         = "/home/coder/.pi/agent"
  pi_packages    = "/opt/pi-packages"
  pi_cap_ext     = "${local.pi_packages}/lab-output-cap.ts"
  pi_thinking    = { off = "none", minimal = null, xhigh = "xhigh", max = "max" }
  pi_cloud_model = { reasoning = true, contextWindow = 131072, maxTokens = 32768 }
  pi_models = jsonencode({
    providers = {
      lab = {
        name    = "Lab (local models)"
        baseUrl = local.llm_proxy_url
        api     = "openai-completions"
        apiKey  = local.llm_proxy_key
        compat = {
          supportsStore           = false
          supportsDeveloperRole   = false
          supportsReasoningEffort = true
          thinkingFormat          = "openai"
          maxTokensField          = "max_tokens"
        }
        models = [
          { id = "qwen4", name = "Qwen4 35B-A3B", reasoning = true, thinkingLevelMap = local.pi_thinking, contextWindow = local.lab_context, maxTokens = 65536 },
          { id = "qwen4-fast", name = "Qwen4 35B-A3B (no thinking)", reasoning = false, contextWindow = local.lab_context, maxTokens = local.lab_output },
          # qwen4 through ai-engine instead of Ollama (mcpgw.tf), for trying ai-engine.
          { id = "qwen4-aie", name = "Qwen4 35B-A3B (ai-engine)", reasoning = true, thinkingLevelMap = local.pi_thinking, contextWindow = local.lab_context, maxTokens = 65536 },
          merge(local.pi_cloud_model, { id = "glm-fat", name = "GLM 5.3 (OpenRouter)" }),
          merge(local.pi_cloud_model, { id = "kimi-k3", name = "Kimi K3.1 Pro (OpenRouter)", contextWindow = 409600 }),
          merge(local.pi_cloud_model, { id = "deepseek-v4.1-flash", name = "DeepSeek V4.1 Flash (OpenRouter)" }),
        ]
      }
    }
  })
  # Merged into ~/.pi/agent/settings.json by pi_settings.py (null removes a key).
  # httpIdleTimeoutMs: Pi's default (5 min) is shorter than a request can wait
  # for Ollama's slot plus prefill; the gateway chain allows 1 h.
  pi_settings = jsonencode({
    defaultProvider      = "lab"
    defaultModel         = "qwen4"
    defaultThinkingLevel = "high" # qwen4's own default, what Kilo gets
    enabledModels        = ["lab/*"]
    httpIdleTimeoutMs    = 3600000
    packages             = ["${local.pi_packages}/pi-continuity/${local.pi_continuity.version}"]
    extensions           = [local.pi_cap_ext]
  })
  pi_settings_off = jsonencode({ defaultProvider = null, defaultModel = null, enabledModels = null, packages = [], extensions = [] })

  # Third-party Pi package, read before pinning (pure logic: no network, files or
  # processes); its runtime import, @earendil-works/pi-ai, is supplied by Pi.
  # Checked against npm's integrity hash when pinned.
  pi_continuity = {
    version = "0.5.0"
    url     = "https://registry.npmjs.org/pi-continuity/-/pi-continuity-0.5.0.tgz"
    sha256  = "7bced8d7b6f4d402b3b7ba54a0cbad5c22304a63657b9d91ec78735ee628ff3f"
  }
}

# ── Tools from GitHub releases, pinned ─────────────────────────────────────────
# Downloaded through the egress proxy and checked against the release's SHA-256.
# The tarball's top directory (`root`) becomes /opt/<tool>/<version> (Pi's
# binary needs the asset files beside it); a new pin installs beside the old
# one and the /usr/local/bin link moves. gh is for issue-queue and the user's
# own use; it has no login until the user gives it one (a bot account, never
# their own). Pi's own updater is off (PI_OFFLINE in the agent env): pinned here.
locals {
  release_tools = {
    pi = {
      version = "1.8.0"
      url     = "https://github.com/earendil-works/pi/releases/download/v1.8.0/pi-linux-x64.tar.gz"
      sha256  = "acb943e33e71fe6f4db786f869724d3f43fa20dccac5d6b6b7e0d7461831a2f0"
      root    = "pi"
      binary  = "pi"
    }
    gh = {
      version = "2.106.1"
      url     = "https://github.com/cli/cli/releases/download/v2.106.1/gh_2.106.1_linux_amd64.tar.gz"
      sha256  = "1bbab1a7006c882dcfb729ea48dd592958b0a681b38da26692018f941955266d"
      root    = "gh_2.106.1_linux_amd64"
      binary  = "bin/gh"
    }
  }
  release_tool_installs = [for name, t in local.release_tools :
    "test -x /opt/${name}/${t.version}/${t.binary} || { d=$(mktemp -d) && https_proxy='${var.egress_proxy_url}' curl -fsSL --retry 3 -o $d/t.tgz '${t.url}' && echo '${t.sha256}  '$d/t.tgz | sha256sum -c --quiet && tar -xzf $d/t.tgz -C $d && sudo rm -rf /opt/${name}/${t.version} && sudo install -d -m 0755 /opt/${name} && sudo cp -R $d/${t.root} /opt/${name}/${t.version} && rm -rf $d; } && sudo ln -sfn /opt/${name}/${t.version}/${t.binary} /usr/local/bin/${name} || { echo '${name} install failed' >&2; exit 1; }"
  ]
  # pi-continuity (npm tarball, top directory `package`) and the template's own
  # extension, where pi_settings points Pi at them.
  pi_package_installs = [
    "test -f ${local.pi_packages}/pi-continuity/${local.pi_continuity.version}/package.json || { d=$(mktemp -d) && https_proxy='${var.egress_proxy_url}' curl -fsSL --retry 3 -o $d/t.tgz '${local.pi_continuity.url}' && echo '${local.pi_continuity.sha256}  '$d/t.tgz | sha256sum -c --quiet && tar -xzf $d/t.tgz -C $d && sudo rm -rf ${local.pi_packages}/pi-continuity/${local.pi_continuity.version} && sudo install -d -m 0755 ${local.pi_packages}/pi-continuity && sudo cp -R $d/package ${local.pi_packages}/pi-continuity/${local.pi_continuity.version} && rm -rf $d; } || { echo 'pi-continuity install failed' >&2; exit 1; }",
    "echo '${base64encode(file("${path.module}/pi_lab_output_cap.ts"))}' | base64 -d | sudo install -m 0644 /dev/stdin ${local.pi_cap_ext}",
  ]
}

# ── code-server's built-in Chat on the same models ─────────────────────────────
# A Custom Endpoint ("vendor": "customendpoint") in the profile's
# chatLanguageModels.json, through llm-auth-proxy like the agents above. The file
# is rewritten on every build (models added to it by hand in the UI don't survive
# a rebuild). The utility settings (titles, commit messages,
# intent detection) take "<vendor>/<model id>"; they point at qwen4 without
# thinking. Without them, a signed-out code-server leaves those features off.
locals {
  vscode_models_path = "/home/coder/.local/share/code-server/User/chatLanguageModels.json"
  vscode_models = jsonencode([{
    name   = "Lab (local models)"
    vendor = "customendpoint"
    apiKey = local.llm_proxy_key
    models = [for id, name in {
      "qwen4"               = "Qwen4 35B-A3B"
      "qwen4-fast"          = "Qwen4 35B-A3B (no thinking)"
      "glm-fat"             = "GLM 5.3 (OpenRouter)"
      "kimi-k3"             = "Kimi K3.1 Pro (OpenRouter)"
      "deepseek-v4.1-flash" = "DeepSeek V4.1 Flash (OpenRouter)"
      } : {
      id              = id
      name            = name
      url             = local.llm_proxy_url
      toolCalling     = true
      vision          = false
      maxInputTokens  = 229376
      maxOutputTokens = 32768
    }]
  }])
  vscode_utility_model = "customendpoint/qwen4-fast"
}

# ── Agent ──────────────────────────────────────────────────────────────────────

resource "coder_agent" "main" {
  arch = "amd64"
  os   = "linux"

  # GIT_SSH_COMMAND overrides the agent's default `coder gitssh` (manifest
  # variables win): git uses the workspace's deploy key only, never the
  # owner's Coder key.
  #
  # Commits made here carry an obviously-agent identity, never the owner's:
  # anything in a workspace is agent-tier. A .invalid address matches no
  # Forgejo account, so these commits are never attributed to a person. This
  # is labelling, not enforcement (an agent can set any author); what keeps
  # agents from posing as the owner is that only the owner's desktop holds
  # their signing key, and main requires signed commits.
  #
  # Proxy variables send sessions' HTTP(S) through the egress proxy, where
  # every destination is logged (phase 1 of gap 3). Both spellings, since
  # tools disagree on which they read. The agent service itself is not
  # proxied: it talks to Coder directly.
  env = merge({
    HTTP_PROXY          = var.egress_proxy_url
    HTTPS_PROXY         = var.egress_proxy_url
    NO_PROXY            = var.no_proxy
    http_proxy          = var.egress_proxy_url
    https_proxy         = var.egress_proxy_url
    no_proxy            = var.no_proxy
    GIT_SSH_COMMAND     = "ssh -i ${local.deploy_key_path} -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
    GIT_AUTHOR_NAME     = local.agent_git_name
    GIT_AUTHOR_EMAIL    = local.agent_git_email
    GIT_COMMITTER_NAME  = local.agent_git_name
    GIT_COMMITTER_EMAIL = local.agent_git_email
    # Pi: pinned by the template (no pi.dev version checks), and the lab's
    # models are in its models.json (no model-catalog refreshes).
    PI_OFFLINE = "1"
  }, var.llm_base_url != "" ? { KILO_CONFIG = local.kilo_config_path } : {})

  metadata {
    display_name = "CPU"
    key          = "cpu"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Memory"
    key          = "mem"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Home disk"
    key          = "disk"
    script       = "coder stat disk --path /home/coder"
    interval     = 600
    timeout      = 30
  }
}

# Empty URL → the module skips the clone. Forgejo repos clone over SSH with the
# workspace's deploy key (GIT_SSH_COMMAND above).
module "git-clone" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/git-clone/coder"
  version  = "~> 2.0"
  agent_id = coder_agent.main.id
  url      = local.clone_url
  base_dir = "/home/coder"
}

module "code-server" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/code-server/coder"
  version  = "~> 1.3"
  agent_id = coder_agent.main.id
  folder   = module.git-clone[0].repo_dir
  # Open VSX, through the egress proxy.
  extensions = var.llm_base_url != "" ? ["kilocode.kilo-code"] : []
  # Merged into the User settings on every start; the user's other settings stay.
  settings = var.llm_base_url != "" ? {
    "chat.utilityModel"      = local.vscode_utility_model
    "chat.utilitySmallModel" = local.vscode_utility_model
  } : {}
}

# ── VM ─────────────────────────────────────────────────────────────────────────

resource "proxmox_virtual_environment_vm" "workspace" {
  name      = local.vm_name
  node_name = data.coder_parameter.node.value
  vm_id     = local.vmid
  pool_id   = var.pool
  # Keeps these VMs out of the Ansible dynamic inventory (see proxmox.yml).
  tags        = ["coder_workspace"]
  description = "Coder workspace ${data.coder_workspace_owner.me.name}/${data.coder_workspace.me.name}. Managed by Coder; delete the workspace, not the VM."

  started         = local.started
  on_boot         = false
  stop_on_destroy = true

  clone {
    vm_id        = var.clone_template_vmid
    node_name    = var.clone_template_node
    full         = true
    datastore_id = var.datastore
  }

  # A named model, not "host": the guest sees only a fixed feature set, not
  # every flag of the node's CPU, which narrows what an escape attempt has to
  # work with. Every node (and grunt) does x86-64-v3, so AVX2 etc. stay.
  cpu {
    cores = data.coder_parameter.cores.value
    type  = var.cpu_type
  }

  memory {
    dedicated = data.coder_parameter.memory.value
  }

  # The template's OS disk is scsi1 (see tofu/modules/vm).
  disk {
    datastore_id = var.datastore
    size         = data.coder_parameter.disk_size.value
    interface    = "scsi1"
    file_format  = "raw"
    discard      = "on"

    # Workspaces share the Ceph pools with the lab; a runaway agent shouldn't
    # be able to saturate them. Short bursts above the limits are allowed.
    speed {
      iops_read            = var.disk_iops
      iops_write           = var.disk_iops
      iops_read_burstable  = var.disk_iops_burst
      iops_write_burstable = var.disk_iops_burst
      read                 = var.disk_read_mbps
      read_burstable       = var.disk_read_mbps_burst
      write                = var.disk_write_mbps
      write_burstable      = var.disk_write_mbps_burst
    }
  }

  network_device {
    bridge      = var.bridge
    model       = "virtio"
    vlan_id     = var.vlan_id > 0 ? var.vlan_id : null
    mac_address = local.mac
    firewall    = true # filtered by the VM firewall below
  }

  initialization {
    datastore_id = var.datastore
    user_account {
      username = "coder"
      keys     = [trimspace(file(var.ssh_public_key_path))]
    }
    ip_config {
      ipv4 {
        address = "${local.ip}/${local.prefix_len}"
        gateway = local.gateway_ip
      }
    }
    dns {
      servers = [local.gateway_ip]
    }
  }

  agent {
    enabled = true
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    # vm_id/clone: creation-time only. node_name: HA may migrate it. pool_id:
    # set at clone; the provider re-adds membership on every update when it
    # can't read the pool back, which Proxmox rejects ("already a pool member").
    ignore_changes = [vm_id, node_name, clone, pool_id]
    precondition {
      condition     = 10 + var.vmid_max - var.vmid_min < pow(2, 32 - tonumber(local.prefix_len)) - 1
      error_message = "VMIDs ${var.vmid_min}-${var.vmid_max} don't all fit in ${var.agents_cidr} at offset 10; narrow the range or widen the subnet."
    }
  }
}

# ── VM firewall ────────────────────────────────────────────────────────────────
# Proxmox firewall on the workspace NIC (needs the datacenter firewall enabled).
# The UniFi Agents zone fences workspaces off from the rest of the network, but
# workspaces on the same VLAN reach each other at L2 without passing the
# gateway. Dropping all inbound except Coder's SSH closes that: no workspace
# accepts connections from another. Outbound stays open (UniFi filters it),
# minus DHCP/DHCPv6 server replies. macfilter pins the NIC to its MAC, the
# ipfilter-net0 set pins it to its static IP (so it can't pose as another
# workspace, the gateway or the Coder server), and radv (off) stops rogue IPv6
# RAs. The network has no DHCP, so the dhcp option is off too.
#
# The VM boots a few seconds before these apply; the NIC is unfiltered until
# then. The agent is installed only after (depends_on below).

resource "proxmox_virtual_environment_firewall_options" "workspace" {
  node_name = proxmox_virtual_environment_vm.workspace.node_name
  vm_id     = proxmox_virtual_environment_vm.workspace.vm_id

  enabled       = true
  input_policy  = "DROP"
  output_policy = "ACCEPT"
  dhcp          = false
  macfilter     = true
  ipfilter      = true
  ndp           = false
  radv          = false
  # Log inbound policy drops (e.g. another workspace probing this one) to the
  # node's /var/log/pve-firewall.log, which rsyslog ships to Loki
  # ({job="syslog", app="pve-firewall"}). Outbound stays unlogged: its policy is
  # ACCEPT, so it would log every connection.
  log_level_in = "info"
}

resource "proxmox_virtual_environment_firewall_ipset" "ipfilter" {
  node_name = proxmox_virtual_environment_vm.workspace.node_name
  vm_id     = proxmox_virtual_environment_vm.workspace.vm_id
  name      = "ipfilter-net0"
  comment   = "Only source address net0 may use"

  cidr {
    name = local.ip
  }
}

resource "proxmox_virtual_environment_firewall_rules" "workspace" {
  node_name = proxmox_virtual_environment_vm.workspace.node_name
  vm_id     = proxmox_virtual_environment_vm.workspace.vm_id

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "22"
    source  = var.ssh_sources
    comment = "Coder server installs the agent over SSH"
  }

  rule {
    type    = "out"
    action  = "DROP"
    proto   = "udp"
    sport   = "67"
    comment = "No rogue DHCP server"
  }

  rule {
    type    = "out"
    action  = "DROP"
    proto   = "udp"
    sport   = "547"
    comment = "No rogue DHCPv6 server"
  }

  depends_on = [
    proxmox_virtual_environment_firewall_options.workspace,
    proxmox_virtual_environment_firewall_ipset.ipfilter,
  ]
}

# Re-runs on every start: the agent token can change per build.
resource "terraform_data" "agent_install" {
  count = data.coder_workspace.me.start_count
  triggers_replace = [
    coder_agent.main.token,
    proxmox_virtual_environment_vm.workspace.vm_id,
    tls_private_key.deploy[*].public_key_fingerprint_sha256,
  ]

  # SSH in only once the firewall (and its SSH allow rule) is in place.
  depends_on = [proxmox_virtual_environment_firewall_rules.workspace]

  connection {
    type        = "ssh"
    host        = local.ip
    user        = "coder"
    private_key = file(var.ssh_private_key_path)
    timeout     = "5m"
  }

  provisioner "remote-exec" {
    inline = concat([
      "cloud-init status --wait >/dev/null || true",
      # Packages through the lab apt cache and time from egress01, before
      # anything is installed: neither needs the open internet.
      "echo '${base64encode(local.apt_proxy_conf)}' | base64 -d | sudo tee /etc/apt/apt.conf.d/01proxy >/dev/null",
      "sudo install -d -m 0755 /etc/systemd/timesyncd.conf.d",
      "echo '${base64encode(local.timesyncd_conf)}' | base64 -d | sudo tee /etc/systemd/timesyncd.conf.d/agents.conf >/dev/null",
      "sudo systemctl try-restart systemd-timesyncd || true",
      # Deploy key (runs as user coder); removed if the repo isn't on Forgejo.
      "install -d -m 0700 /home/coder/.ssh",
      ], local.is_forgejo ? [
      "echo '${base64encode(tls_private_key.deploy[0].private_key_openssh)}' | base64 -d | install -m 0600 /dev/stdin ${local.deploy_key_path}",
      ] : [
      "rm -f ${local.deploy_key_path}",
      ], [
      # git-clone module needs git; the cloud image doesn't ship it. remote-exec
      # only fails on the script's last command, so exit explicitly: a workspace
      # without git should fail its build, not start. --error-on=any: apt-get
      # update otherwise exits 0 when every index fetch fails.
      "command -v git >/dev/null || { sudo apt-get -o DPkg::Lock::Timeout=300 update -qq --error-on=any && sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq git >/dev/null; } || { echo 'git install failed' >&2; exit 1; }",
      # Pi's find and grep tools use fd (Debian's binary is fdfind, which Pi
      # also looks for) and ripgrep; Pi would download them itself, but
      # PI_OFFLINE stops that. Not fatal: Pi runs without them (it warns at
      # startup and those two tools are missing). No --error-on=any here: one
      # source the cache won't serve shouldn't block these.
      "{ command -v rg >/dev/null && command -v fdfind >/dev/null; } || { sudo apt-get -o DPkg::Lock::Timeout=300 update -qq; sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq fd-find ripgrep >/dev/null; } || echo 'warning: fd-find/ripgrep not installed (Pi find/grep tools unavailable)' >&2",
      ],
      # Pi and gh (pinned releases), Pi's extensions, and issue-queue, which
      # drives them. OpenCode was the previous template's agent: removed.
      local.release_tool_installs,
      local.pi_package_installs,
      [
        "sudo rm -rf /opt/opencode /etc/opencode /usr/local/bin/opencode",
        "echo '${base64encode(file("${path.module}/issue_queue.py"))}' | base64 -d | sudo install -m 0755 /dev/stdin /usr/local/bin/issue-queue",
        "echo '${base64encode(file("${path.module}/pi_settings.py"))}' | base64 -d | sudo install -D -m 0755 /dev/stdin /usr/local/libexec/pi-settings",
        "install -d -m 0700 /home/coder/.pi ${local.pi_dir}",
      ],
      var.llm_base_url != "" ? [
        # The agents' lab config (no token in it: llm-auth-proxy adds the user's).
        "install -d -m 0700 /home/coder/.config/kilo",
        "echo '${base64encode(local.kilo_config)}' | base64 -d | install -m 0600 /dev/stdin ${local.kilo_config_path}",
        "echo '${base64encode(local.pi_models)}' | base64 -d | install -m 0600 /dev/stdin ${local.pi_dir}/models.json",
        "echo '${base64encode(local.pi_settings)}' | base64 -d | python3 -I /usr/local/libexec/pi-settings ${local.pi_dir}/settings.json || { echo 'pi settings failed' >&2; exit 1; }",
        # code-server Chat's models (same).
        "mkdir -p $(dirname ${local.vscode_models_path})",
        "echo '${base64encode(local.vscode_models)}' | base64 -d | install -m 0600 /dev/stdin ${local.vscode_models_path}",
        ] : [
        "rm -f ${local.kilo_config_path} ${local.pi_dir}/models.json",
        "echo '${base64encode(local.pi_settings_off)}' | base64 -d | python3 -I /usr/local/libexec/pi-settings ${local.pi_dir}/settings.json",
        ], [
        "sudo install -d -m 0755 /opt/coder-agent",
        "echo '${base64encode(coder_agent.main.init_script)}' | base64 -d | sudo tee /opt/coder-agent/init >/dev/null",
        "sudo chmod 0755 /opt/coder-agent/init",
        "echo 'CODER_AGENT_TOKEN=${coder_agent.main.token}' | sudo install -m 0600 /dev/stdin /opt/coder-agent/env",
        "printf '%s\\n' '[Unit]' 'Description=Coder agent' 'After=network-online.target' 'Wants=network-online.target' '[Service]' 'User=coder' 'EnvironmentFile=/opt/coder-agent/env' 'ExecStart=/opt/coder-agent/init' 'Restart=always' 'RestartSec=10' '[Install]' 'WantedBy=multi-user.target' | sudo tee /etc/systemd/system/coder-agent.service >/dev/null",
        ], var.llm_base_url != "" ? [
        # llm-auth-proxy: reads the agent token from the same env file, so it's
        # restarted below, after that file is rewritten.
        "sudo install -d -m 0755 /opt/llm-auth-proxy",
        "echo '${base64encode(file("${path.module}/llm_auth_proxy.py"))}' | base64 -d | sudo install -m 0644 /dev/stdin /opt/llm-auth-proxy/llm_auth_proxy.py",
        "printf '%s\\n' '[Unit]' 'Description=Lab models auth proxy (adds the owner Authentik token)' 'After=network-online.target' 'Wants=network-online.target' '[Service]' 'User=coder' 'EnvironmentFile=/opt/coder-agent/env' 'Environment=CODER_URL=${data.coder_workspace.me.access_url}' 'Environment=UPSTREAM=${local.llm_url_parts[0]}' 'ExecStart=/usr/bin/python3 -I /opt/llm-auth-proxy/llm_auth_proxy.py' 'Restart=always' 'RestartSec=5' '[Install]' 'WantedBy=multi-user.target' | sudo tee /etc/systemd/system/llm-auth-proxy.service >/dev/null",
        ] : [
        "sudo systemctl disable --now llm-auth-proxy >/dev/null 2>&1 || true",
        "sudo rm -f /etc/systemd/system/llm-auth-proxy.service",
        ], [
        "sudo systemctl daemon-reload",
        "sudo systemctl enable coder-agent >/dev/null 2>&1",
        "sudo systemctl restart coder-agent",
        ], var.llm_base_url != "" ? [
        "sudo systemctl enable llm-auth-proxy >/dev/null 2>&1",
        "sudo systemctl restart llm-auth-proxy",
    ] : [])
  }
}

resource "coder_metadata" "vm" {
  count       = data.coder_workspace.me.start_count
  resource_id = proxmox_virtual_environment_vm.workspace.id
  item {
    key   = "VMID"
    value = tostring(proxmox_virtual_environment_vm.workspace.vm_id)
  }
  item {
    key   = "IP"
    value = local.ip
  }
}
