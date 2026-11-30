#!/bin/bash
# greenboot required check on forgejo: after an update, Forgejo must answer its health endpoint
# (which checks the database) and the SSH port must accept connections. Up to 10 min.
# Self-contained on purpose: a pushed check must not depend on a helper an older deployment
# doesn't have.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  if curl -sf -o /dev/null --max-time 5 http://127.0.0.1:3000/api/healthz \
     && timeout 5 bash -c '</dev/tcp/127.0.0.1/2222' 2>/dev/null; then
    exit 0
  fi
  sleep 5
done
echo "Forgejo not healthy (3000 /api/healthz, 2222) within 10 min" >&2
exit 1
