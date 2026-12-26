# Shared by images/apps/*/test.sh (sourced). The tests drive the container only through the
# Docker API (create, cp, exec), never bind mounts: a CI job's paths don't exist on the host
# whose podman it talks to. So they run the same in CI and on a workstation. Helpers inside
# the containers use bash and perl, which every Debian image has.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TMP=$(mktemp -d)
CONTAINERS=()

cleanup() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    for c in "${CONTAINERS[@]}"; do
      echo "--- logs of $c" >&2
      docker logs "$c" >&2 2>&1 || true
    done
  fi
  [ "${#CONTAINERS[@]}" -eq 0 ] || docker rm -f -v "${CONTAINERS[@]}" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }

# create <docker create arguments>: sets CID; removed at exit.
create() {
  CID=$(docker create "$@")
  CONTAINERS+=("$CID")
}

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1")" = true ]; }

ip_of() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }

# wait_for <container> <seconds> <command...>: until the command succeeds; fails at once if
# the container stops.
wait_for() {
  local c=$1 deadline=$((SECONDS + $2)); shift 2
  until "$@" >/dev/null 2>&1; do
    running "$c" || fail "the container stopped while waiting for: $*"
    [ "$SECONDS" -lt "$deadline" ] || fail "timed out waiting for: $*"
    sleep 1
  done
}

# rendered <file>: a template the test filled in must have no template syntax left.
rendered() {
  if grep -nE '[$%]\{' "$1" | grep -vE '^[0-9]+:[[:space:]]*#'; then
    fail "the template changed: teach the test to fill in the lines above"
  fi
  chmod 0644 "$1"
}
