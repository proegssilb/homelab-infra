#!/bin/bash
# greenboot required check on authentik: after an update, the server must report ready
# (database reachable, migrations done). Up to 10 min; self-contained.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  curl -sf -o /dev/null http://127.0.0.1:9000/-/health/ready/ && exit 0
  sleep 5
done
echo "authentik did not report ready on :9000 within 10 min" >&2
exit 1
