# mcpgw: agentgateway, the lab's MCP gateway (mcp.<domain> for MCP clients, its UI at
# mcp-admin.<domain>, both through proxy01): Authentik login for MCP clients, per-tool CEL rules,
# upstream MCP servers. It also serves the lab's local models to Coder workspaces at
# mcp.<domain>/llm/v1: callers present their user's Authentik token (app coder-llm, which Coder
# holds per user and each workspace's llm-auth-proxy adds), limited to llm_group. Upstreams:
# ai-engine and Ollama on the hand-managed ollama VM, whose Proxmox firewall admits only this VM
# (tofu/ollama_firewall.tf), and OpenRouter for the cloud models the local lineup is compared against (the lab's key: Bitwarden agentgateway_app/openrouter_api_key).
# Hybrid storage: the rendered config is the read-only baseline; servers and policies added in the UI
# (prototypes; promote what sticks to local.mcpgw_config) live in SQLite on the data disk.
# Every request's full LLM prompt and completion, and each MCP tool call's arguments, go to a
# separate SQLite log on its own disk: kept 30 days (mcpgw-prune-logs.timer), left out of vzdump,
# never sent to Loki. Read it on the VM with /etc/mcpgw/llm_logs.py. obs01 scrapes the metrics (:15020).
#   scsi2, 5G SSD   /var/lib/agentgateway       data/ (data.db, owned by the image's uid 1000).
#   scsi3, 20G HDD  /var/lib/agentgateway_logs  requests.db (not backed up: may be lost with the VM).

locals {
  mcpgw_data_dir = "/var/lib/agentgateway"
  mcpgw_logs_dir = "/var/lib/agentgateway_logs"
  mcpgw_files    = "${path.module}/files/mcpgw"
  mcpgw_image    = "cr.agentgateway.dev/agentgateway:v1.8.1@sha256:d6298255637ec9712b02287d7eb097dc419dd2093b0946567714b51838b9b695"

  mcpgw_config = {
    mcp_port      = 3000
    ui_port       = 4001
    mcp_host      = "mcp.${var.domain}"
    admin_host    = "mcp-admin.${var.domain}"
    authentik_url = "https://auth.${var.domain}"
    mcp_client_id = "agentgateway"    # Authentik clients (tofu/authentik_apps.tf)
    ui_client_id  = "agentgateway-ui" # its secret: Bitwarden agentgateway_app/agentgateway_ui_client_secret
    llm_client_id = "coder-llm"       # /llm callers' tokens (Coder's external auth)
    llm_group     = "coder-users"     # who may use the models: same people as Coder itself
    admin_group   = "homelab-admins"  # allowed into the UI, and allowed every MCP tool
    # Local upstreams on the hand-managed ollama VM, by an llm_models entry's `upstream`.
    # Ollama serves qwen4; ai-engine serves qwen4-aie until it takes over, and the embedding model.
    local_upstream_urls = {
      aiengine = "http://ollama.${var.domain}:11435/v1"
      ollama   = "http://ollama.${var.domain}:11434/v1"
      # A plain llama-server (llama.cpp master) for eval candidates Ollama and ai-engine can't
      # load yet, run by hand from /srv/ollama/architect-eval on the VM. It needs both GPUs, so
      # it takes turns with Ollama's qwen4: only one of them is loaded at a time.
      llamacpp = "http://ollama.${var.domain}:8090/v1"
    }

    # Upstream MCP servers, file-defined (the IaC half; the UI can add more on top). Each entry:
    # {name, url}. Names: lowercase, digits, '-' and '.' only.
    mcp_targets = []
    # Extra mcpAuthorization rules (CEL), OR-ed with the admin-group rule. Put per-server rules
    # here as servers are added, e.g.
    #   'mcp.tool.target == "anamnesis" && "anamnesis-admins" in jwt.groups'
    mcp_rules = []

    # name: what clients ask for; model: what the upstream calls it. Optional defaults /
    # overrides: request-body fields the gateway sets when the client didn't / always
    # (agentgateway's llm.models[].defaults and .overrides).
    llm_models = [
      # Qwen4-35B-A3B (MoE), the lab's coding model, from Ollama until ai-engine's cutover (user, 2026-12-19).
      # Ollama keeps it on both GPUs, preloaded, two slots (hand-managed on the ollama VM). Thinking
      # defaults to "high" (levels low..max via reasoning_effort).
      { name = "qwen4", model = "qwen4:35b-a3b", upstream = "ollama" },
      # Same model, thinking off: editors' utility calls (titles, commit messages, summaries).
      # Ollama's second slot takes them, so they don't wait behind an agent turn.
      { name = "qwen4-fast", model = "qwen4:35b-a3b", upstream = "ollama", overrides = { reasoning_effort = "none" } },
      # The same model through ai-engine, for trying it before the cutover. It shares the GPUs
      # with Ollama, which holds them while qwen4 is loaded there.
      { name = "qwen4-aie", model = "hf.co/unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL", upstream = "aiengine" },
      # Embeddings (/llm/v1/embeddings) from ai-engine: Ollama's qwen3-embedding:0.6b file, added to
      # its store by hand, all in RAM with an 8192-token context (its saved placement), so it takes
      # no VRAM from the chat models. A longer input is refused (400), where Ollama cut it.
      { name = "qwen3-embedding", model = "local/qwen3-embedding:0.6b", upstream = "aiengine" },
      # Temp hack: the architect eval's other graders, on Ollama (dropped in d9ab57b, not restored by #22).
      { name = "gemma4:31b", model = "gemma4:31b", upstream = "ollama" },
      { name = "muse-glimmer:30b", model = "muse-glimmer:30b", upstream = "ollama" },
      { name = "flint", model = "flint:latest", upstream = "ollama" },
      # Mistral 5 Nano (NemoChonk-Nano-95B-A7B-Preview, unsloth UD-Q4_K_XL), an architect-eval
      # candidate; only up while qwen4 is unloaded.
      { name = "mistral-5-nano", model = "NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL", upstream = "llamacpp" },
      # Cloud comparison models. "@preset/..." is an OpenRouter preset in the account
      # (provider pinning and the like), so routing changes there, not here.
      { name = "glm-fat", model = "z-ai/glm-5.3@preset/glm-fat", upstream = "openrouter" },
      { name = "kimi-k3", model = "moonshotai/kimi-k3.1-pro@preset/kimi-k3-locked", upstream = "openrouter" },
      { name = "deepseek-v4.1-flash", model = "deepseek/deepseek-v4.1-flash-1017@preset/deepseek-v41-flash", upstream = "openrouter" },
      # Any other OpenRouter model, for experiments: ask for "OpenRouter/<vendor>/<model>"; no
      # params.model, so the name minus the prefix goes upstream as is. Not in the editors' lists.
      { name = "OpenRouter/*", upstream = "openrouter", transformation = { model = "llmRequest.model.stripPrefix(\"OpenRouter/\")" } },
    ]
    # One name over several llm_models entries (agentgateway's llm.virtualModels, failover
    # routing): targets at the same priority are picked by health and latency, so a request
    # goes to the idle instance and a dead one is skipped. Lower priority = tried first.
    llm_virtual_models = []
  }
}

module "mcpgw" {
  source = "./modules/bootc_vm"

  name      = "mcpgw"
  vmid      = 119
  cores     = 2
  memory    = 2048
  disk_size = 20
  channel   = "stable"
  tags      = ["agentgateway"]
  pool_id   = proxmox_virtual_environment_pool.ha_prod.pool_id
  firewall  = true

  data_disks = [
    { size = 5, datastore = "ceph-ssd-pool", mount = local.mcpgw_data_dir },
    # The request log: prompts must never reach the backup NAS.
    { size = 20, datastore = "ceph-hdd-pool", mount = local.mcpgw_logs_dir, owner = "1000:1000", backup = false },
  ]

  node_name       = local.common.node_name
  datastore       = local.common.datastore
  install_disk_id = local.common.install_disk_id
  image           = local.common.image
  network         = local.common.network
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror

  files = [
    { path = "/etc/containers/systemd/mcpgw.network", content = file("${local.mcpgw_files}/mcpgw.network") },
    {
      path = "/etc/containers/systemd/agentgateway.container"
      content = templatefile("${local.mcpgw_files}/agentgateway.container.tftpl", {
        image    = local.mcpgw_image
        data_dir = local.mcpgw_data_dir
        logs_dir = local.mcpgw_logs_dir
        mcp_port = local.mcpgw_config.mcp_port
        ui_port  = local.mcpgw_config.ui_port
      })
    },
    # Holds no secrets: they're ${VAR} references, expanded from the Podman secrets.
    { path = "/etc/mcpgw/config.yaml", content = templatefile("${local.mcpgw_files}/config.yaml.tftpl", local.mcpgw_config) },
    # The request log's prune (timer) and on-demand breakdown; its test stays in the repo.
    { path = "/etc/mcpgw/llm_logs.py", content = file("${local.mcpgw_files}/llm_logs.py"), mode = "0755" },
    { path = "/etc/systemd/system/mcpgw-prune-logs.service", content = file("${local.mcpgw_files}/mcpgw-prune-logs.service") },
    { path = "/etc/systemd/system/mcpgw-prune-logs.timer", content = file("${local.mcpgw_files}/mcpgw-prune-logs.timer") },
    { path = "/etc/greenboot/check/required.d/50-mcpgw.sh", content = file("${local.mcpgw_files}/50-mcpgw.sh"), mode = "0755" },
  ]

  run = [
    # coder-authz (the old /llm check, replaced by jwtAuth): gone from VMs that had it.
    "systemctl stop coder-authz.service 2>/dev/null || true",
    "rm -f /etc/containers/systemd/coder-authz.container /etc/mcpgw/coder_authz.py",
    "systemctl daemon-reload",
    "systemctl reset-failed coder-authz.service 2>/dev/null || true",
    "systemctl enable --now mcpgw-prune-logs.timer",
    # SQLite for hybrid storage, owned by the image's uid.
    "install -d -m 0750 -o 1000 -g 1000 ${local.mcpgw_data_dir}/data",
  ]

  secrets = [
    # The UI session cookie key (AES-256-GCM, 64 hex chars).
    { item = "agentgateway_app/oidc_cookie_secret", command = "tr -d '[:space:]' | podman secret create --replace mcpgw-oidc-cookie - >/dev/null" },
    { item = "agentgateway_app/agentgateway_ui_client_secret", command = "tr -d '[:space:]' | podman secret create --replace mcpgw-ui-client-secret - >/dev/null" },
    # OpenRouter's API key, for the cloud comparison models.
    { item = "agentgateway_app/openrouter_api_key", command = "tr -d '[:space:]' | podman secret create --replace mcpgw-openrouter-key - >/dev/null" },
  ]

  run_after_secrets = [
    "systemctl restart agentgateway.service",
    "for i in $(seq 60); do [ \"$(curl -s -o /dev/null -w '%%{http_code}' --max-time 5 http://127.0.0.1:4001/)\" != 000 ] && break; sleep 2; done; [ \"$(curl -s -o /dev/null -w '%%{http_code}' --max-time 5 http://127.0.0.1:4001/)\" != 000 ]",
  ]

  # agentgateway reads its Authentik apps' JWKS/discovery at startup (MCP clients, the UI, /llm), so
  # on an empty cluster the push waits for all three.
  depends_on = [authentik_application.agentgateway_mcp, authentik_application.agentgateway_ui, authentik_application.coder_llm]
}

# In: the MCP and UI ports from proxy01 only, agentgateway's metrics from obs01 (plus admin SSH and
# the node_exporter scrape, from the module).
# Out: open (Authentik and Coder through proxy01, the ollama VM, image pulls).
module "mcpgw_firewall" {
  source = "./modules/vm_firewall"

  node_name     = local.common.node_name
  vm_id         = module.mcpgw.vmid
  ip            = module.mcpgw.ip
  admin_sources = var.admin_sources
  scrape_source = module.obs01.ip

  rules = [
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "${local.mcpgw_config.mcp_port},${local.mcpgw_config.ui_port}", source = module.proxy["proxy01"].ip, comment = "MCP and UI from the reverse proxy (mcp., mcp-admin.<domain>)" },
    { type = "in", action = "ACCEPT", proto = "tcp", dport = "15020", source = module.obs01.ip, comment = "agentgateway metrics scrape" },
  ]

  # After the first push: the push comes in on SSH before any rule exists.
  depends_on = [module.mcpgw]
}
