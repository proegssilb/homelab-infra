#!/bin/bash
# greenboot required check on immich: after an update, the Immich server must answer (it only
# does once its database is reachable). Up to 15 min: the first start after an image update
# can be slow. Self-contained on purpose: a pushed check must not depend on a helper that an
# older deployment (a rollback target) doesn't have.
deadline=$((SECONDS + 900))
while [ $SECONDS -lt $deadline ]; do
  curl -sf -o /dev/null http://127.0.0.1:2283/api/server/ping && exit 0
  sleep 5
done
echo "Immich did not answer on :2283 within 15 min" >&2
exit 1
