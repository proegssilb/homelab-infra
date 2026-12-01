#!/bin/bash
# greenboot required check on obs01: after an update, Prometheus and Alertmanager must
# report ready. Up to 10 min (TSDB replay can be slow); self-contained.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  if curl -sf -o /dev/null http://127.0.0.1:9090/-/ready && curl -sf -o /dev/null http://127.0.0.1:9093/-/ready; then
    exit 0
  fi
  sleep 5
done
echo "prometheus (:9090) or alertmanager (:9093) not ready within 10 min" >&2
exit 1
