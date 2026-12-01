#!/bin/bash
# greenboot required check on coder: after an update, Coder must answer /healthz (which needs
# its database on coderdb). Up to 10 min. Self-contained on purpose: a pushed check must not
# depend on a helper an older deployment doesn't have.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  curl -sf -o /dev/null --max-time 5 http://127.0.0.1:7080/healthz && exit 0
  sleep 5
done
echo "Coder not answering /healthz within 10 min" >&2
exit 1
