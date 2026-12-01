#!/bin/bash
# greenboot required check on homeassistant: after an update, Home Assistant must answer and
# its broker must be running. Up to 15 min (HA's first start after an image update can install
# Python deps), so a slow start isn't mistaken for a broken update. Self-contained on purpose:
# a pushed check must not depend on a helper that an older deployment doesn't have.
deadline=$((SECONDS + 900))
while [ $SECONDS -lt $deadline ]; do
  if systemctl is-active -q mosquitto.service \
     && curl -sf -o /dev/null http://127.0.0.1:8123/manifest.json; then
    exit 0
  fi
  sleep 5
done
echo "Home Assistant did not answer on :8123 (or Mosquitto isn't running) within 15 min" >&2
exit 1
