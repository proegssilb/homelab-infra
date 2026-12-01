#!/bin/bash
# greenboot required check on obs03: after an update, Grafana must answer its health
# endpoint (database reachable). Up to 10 min; self-contained.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  curl -sf -o /dev/null http://127.0.0.1:3000/api/health && exit 0
  sleep 5
done
echo "grafana did not answer /api/health on :3000 within 10 min" >&2
exit 1
