#!/bin/bash
# greenboot required check on the tsrouters: after an update, tailscaled must be logged in and
# running (BackendState Running). Up to 10 min; self-contained.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  if podman exec tailscale tailscale status --json 2>/dev/null | grep -q '"BackendState": *"Running"'; then
    exit 0
  fi
  sleep 5
done
echo "tailscale is not Running within 10 min" >&2
exit 1
