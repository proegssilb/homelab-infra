#!/bin/bash
# homelab-users: create the lab's per-person accounts and their SSH keys.
# Reads /etc/homelab/users.tsv (username<TAB>public key, one per line; rendered by
# Tofu from user_keys, modules/bootc_vm). Idempotent: every push re-runs it, and a
# VM with a fresh OS comes back with its accounts on the next push.
#   - the account is created only when missing (useradd -m -s /bin/bash);
#   - ~/.ssh/authorized_keys is replaced with the rendered key (0600, the user's):
#     the Tofu map is the source of truth;
#   - no sudoers entries: these accounts log in and nothing more. Who may reach the
#     VM at all is gated by the tailnet ACLs (docs/tailscale-ssh.md).
# SELinux: without the ssh_home_t label on ~/.ssh and its files, sshd refuses the key
# silently (StrictModes), so restorecon the home when SELinux is active. Debian (e.g.
# infer01) has no SELinux and skips this.
set -euo pipefail

users_tsv=/etc/homelab/users.tsv
[ -f "$users_tsv" ] || { echo "no $users_tsv; nothing to do"; exit 0; }

selinux=0
if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
  selinux=1
fi

while IFS=$'\t' read -r user key; do
  case "$user" in ''|'#'*) continue ;; esac
  [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "$users_tsv: bad username '$user'" >&2; exit 1; }
  if [ "$user" = admin ] || [ "$user" = root ]; then
    echo "$users_tsv: refusing to manage $user" >&2
    exit 1
  fi
  case "$key" in
    ssh-*|ecdsa-*|sk-*) ;;
    *) echo "$users_tsv: '$user': the value does not look like a public key" >&2; exit 1 ;;
  esac

  id -u "$user" >/dev/null 2>&1 || useradd -m -s /bin/bash "$user"
  home=$(getent passwd "$user" | cut -d: -f6)
  install -d -m 0700 -o "$user" -g "$user" "$home/.ssh"
  printf '%s\n' "$key" > "$home/.ssh/authorized_keys"
  chown "$user:$user" "$home/.ssh/authorized_keys"
  chmod 0600 "$home/.ssh/authorized_keys"
  if [ "$selinux" = 1 ]; then
    restorecon -R "$home"
  fi
  echo "$user: ok"
done < "$users_tsv"