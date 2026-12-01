#!/bin/bash
# greenboot required check on egress01: after an update, the proxy must accept connections on
# 8080 and chrony must be running (it serves the workspaces' time). Up to 10 min.
# Self-contained on purpose: a pushed check must not depend on a helper an older deployment
# doesn't have.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  if timeout 5 bash -c '</dev/tcp/127.0.0.1/8080' 2>/dev/null && systemctl is-active --quiet chronyd.service; then
    exit 0
  fi
  sleep 5
done
echo "egress proxy (8080) or chronyd not up within 10 min" >&2
exit 1
