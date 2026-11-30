#!/bin/bash
# greenboot required check on the CI runner: after an update, podman's API socket must answer
# and the runner container must be running. Up to 10 min. Self-contained on purpose: a pushed
# check must not depend on a helper an older deployment doesn't have.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  if curl -sf -o /dev/null --max-time 5 --unix-socket /run/podman/podman.sock http://d/_ping \
     && [ "$(podman inspect -f '{{.State.Running}}' forgejo-runner 2>/dev/null)" = true ]; then
    exit 0
  fi
  sleep 5
done
echo "podman API or the forgejo-runner container not up within 10 min" >&2
exit 1
