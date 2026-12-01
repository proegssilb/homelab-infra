#!/bin/bash
# greenboot required check on obs02: after an update, Loki must report ready and
# Alloy must be listening for syslog (TCP 1514). Up to 10 min; self-contained.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  if curl -sf -o /dev/null http://127.0.0.1:3100/ready && ss -Hlnt 'sport = :1514' | grep -q .; then
    exit 0
  fi
  sleep 5
done
echo "loki not ready on :3100 or nothing listening on tcp :1514 within 10 min" >&2
exit 1
