# runner01: the Forgejo Actions runner (CI for .forgejo/workflows). Jobs run as containers on
# this VM's podman through its Docker-compatible API (podman.socket), and get that socket
# mounted: release jobs build images with buildx (a docker-container BuildKit builder, set up
# in each workflow) and run bootc-image-builder and the KVM boot tests as sibling containers.
# That is root on this VM for any job, so it's a dedicated build box: nothing else lives here,
# and SELinux separation between its containers is off (the nested podman, /dev/kvm and the
# socket need it; containers.conf.d below).
# Cattle: no HA, no backup, no data disk; a rebuild re-registers it from the shared secret
# (Bitwarden all/forgejo_runner_secret, which forgejo registered with forgejo-cli).
# Rebuilt fresh in Phase 5 (step 4).

locals {
  runner_files = "${path.module}/files/runner01"
  runner_image = "code.forgejo.org/forgejo/runner:13.2.1@sha256:568cea8c15ddc01fc8f330124892f572af7db37fa28344a2c1914405793bf61d"
  # The image every job runs in, under the GitHub-style labels workflows use. catthehacker's act
  # images carry what GitHub's hosted runner has that workflows lean on (docker CLI + buildx,
  # node for JS actions, python3, git). Pinned to a dated tag + digest, at least 14 days old
  # like every other dependency; the floating act-24.04 tag is rebuilt weekly.
  runner_job_image = "ghcr.io/catthehacker/ubuntu:act-24.04-20260815@sha256:62d572b92f9f32d3427b6d220ad1f9dca9c7b6ffad37d295425037dbff78abaf"
  runner_binfmt    = "docker.io/tonistiigi/binfmt:qemu-v10.2.3@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0"

  # One entry; the key is the VM's name. Concurrent jobs: each is a cargo or image build, and
  # 8 vCPU / 16 GiB carries two.
  runners = {
    runner01 = { vmid = 118 }
  }
}

module "runner" {
  source   = "./modules/bootc_vm"
  for_each = local.runners

  name      = each.key
  vmid      = each.value.vmid
  cores     = 8
  memory    = 16384
  disk_size = 100 # images, build cache, the job image
  channel   = "stable"
  tags      = ["forgejo_runner"]

  node_name       = local.common.node_name
  datastore       = local.common.datastore
  install_disk_id = local.common.install_disk_id
  image           = local.common.image
  network         = local.common.network
  admin_ssh_key   = local.common.admin_ssh_key
  loki_url        = local.common.loki_url
  registry_mirror = local.common.registry_mirror
  user_keys       = local.common.user_keys

  files = [
    { path = "/etc/containers/systemd/forgejo-runner.container", content = templatefile("${local.runner_files}/forgejo-runner.container.tftpl", { image = local.runner_image }) },
    {
      path = "/etc/forgejo-runner/config.yml.in"
      content = templatefile("${local.runner_files}/config.yml.tftpl", {
        capacity     = 2
        labels       = ["ubuntu-latest:docker://${local.runner_job_image}", "ubuntu-24.04:docker://${local.runner_job_image}"]
        cache_host   = cidrhost(var.network.subnet, each.value.vmid)
        cache_port   = 4000
        instance_url = "https://code.${var.domain}"
      })
    },
    # A dedicated build box: jobs and their sibling containers share the podman socket, nested
    # podman and /dev/kvm, which SELinux separation between containers would refuse.
    { path = "/etc/containers/containers.conf.d/50-runner.conf", content = "# tofu/runner01.tf: no SELinux separation between this build box's containers.\n[containers]\nlabel = false\n" },
    # The runner hands jobs the socket by the path it sees (/var/run/docker.sock, where its
    # Quadlet mounts podman's), and podman resolves that path on the host: without this link
    # it bind-mounts a fresh empty directory instead, and jobs have no Docker API.
    { path = "/etc/tmpfiles.d/docker-sock.conf", content = "# tofu/runner01.tf: the Docker socket path, for jobs, is podman's API socket.\nL+ /run/docker.sock - - - - /run/podman/podman.sock\n" },
    { path = "/etc/systemd/system/binfmt-qemu.service", content = templatefile("${local.runner_files}/binfmt.service.tftpl", { image = local.runner_binfmt }) },
    { path = "/etc/greenboot/check/required.d/50-runner.sh", content = file("${local.runner_files}/50-runner.sh"), mode = "0755" },
  ]

  run = [
    "install -d -m 0700 /var/lib/forgejo-runner",
    "systemctl daemon-reload",
    "systemctl enable --now podman.socket",
    "systemd-tmpfiles --create /etc/tmpfiles.d/docker-sock.conf",
    "systemctl enable binfmt-qemu.service && (systemctl start binfmt-qemu.service || echo 'warning: binfmt registration failed')",
    # Pre-pull the job image: it is several GB, and the first job would otherwise spend its
    # timeout downloading it. Pinned by digest, so present means current.
    # Straight from the upstream registry when the pull-through cache fails it: podman picks a
    # source by the top-level manifest only, so a mirror that answers the index but fails a
    # platform manifest fails the pull (Zot did that for Docker-format manifests until
    # `compat: docker2s2`, 2026-11-30). A cheap safety net for mixed-format images.
    "podman image exists ${local.runner_job_image} || podman pull -q ${local.runner_job_image} >/dev/null || CONTAINERS_REGISTRIES_CONF=/dev/null podman pull -q ${local.runner_job_image} >/dev/null",
  ]

  # The token file (exactly the secret, no newline) and the UUID forgejo-cli derives from it:
  # the ASCII bytes of its first 16 characters. Both stay on the VM.
  secrets = [{
    item    = "all/forgejo_runner_secret"
    command = "umask 077 && s=$(tr -d '[:space:]') && printf %s \"$s\" > /var/lib/forgejo-runner/token.txt && u=$(printf %s \"$s\" | python3 -c 'import sys, uuid; print(uuid.UUID(bytes=sys.stdin.read()[:16].encode()))') && sed \"s/@UUID@/$u/\" /etc/forgejo-runner/config.yml.in > /var/lib/forgejo-runner/config.yml"
  }]

  run_after_secrets = [
    "systemctl restart forgejo-runner.service",
    "for i in $(seq 60); do [ \"$(podman inspect -f '{{.State.Running}}' forgejo-runner 2>/dev/null)\" = true ] && break; sleep 2; done; [ \"$(podman inspect -f '{{.State.Running}}' forgejo-runner 2>/dev/null)\" = true ]",
  ]
}
