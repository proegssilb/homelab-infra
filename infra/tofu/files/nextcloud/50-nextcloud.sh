#!/bin/bash
# greenboot required check on nextcloud: after an update, Nextcloud must report itself installed
# and out of maintenance (its upgrade finished), and Collabora must serve its discovery file. Up
# to 15 min: an image update runs Nextcloud's upgrade on the first start. Self-contained on
# purpose: a pushed check must not depend on a helper an older deployment doesn't have.
deadline=$((SECONDS + 900))
while [ $SECONDS -lt $deadline ]; do
  s=$(curl -sf --max-time 5 http://127.0.0.1:8080/status.php)
  if echo "$s" | grep -q '"installed":true' && echo "$s" | grep -q '"maintenance":false' &&
     curl -sf -o /dev/null --max-time 5 http://127.0.0.1:9980/hosting/discovery; then
    exit 0
  fi
  sleep 5
done
echo "Nextcloud (:8080 status.php) or Collabora (:9980 discovery) not ready within 15 min" >&2
exit 1
