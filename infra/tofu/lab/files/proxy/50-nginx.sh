#!/bin/bash
# greenboot required check on the proxies: after an update, nginx must answer HTTPS locally
# (any HTTP status counts; 000 = no answer). Up to 10 min; self-contained.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 https://127.0.0.1/)
  if [ "$code" != "000" ]; then
    exit 0
  fi
  sleep 5
done
echo "nginx doesn't answer on https://127.0.0.1/ within 10 min" >&2
exit 1
