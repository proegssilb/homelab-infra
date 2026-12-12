#!/bin/bash
# greenboot required check (tofu/infer01.tf): after an update the driver must still see every
# card and ai-engine must answer, or greenboot boots back into the previous deployment.
# Self-contained (no helper an older deployment lacks); waits up to 10 minutes, like the other
# pushed checks. /etc/ai-engine/gpu-count = 0 (the VM without its cards, during a cutover):
# nothing to check.
want=$(cat /etc/ai-engine/gpu-count 2>/dev/null || echo 0)
[ "$want" -gt 0 ] || exit 0
for _ in $(seq 1 120); do
  have=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ')
  if [ "$have" -ge "$want" ] && curl -sf -o /dev/null --max-time 5 http://127.0.0.1:11435/api/version; then
    exit 0
  fi
  sleep 5
done
echo "after 10 min: nvidia-smi sees ${have:-0} of $want GPUs, or ai-engine doesn't answer on :11435" >&2
exit 1
