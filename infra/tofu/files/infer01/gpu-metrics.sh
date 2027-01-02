#!/bin/bash
# gpu-metrics.timer's ExecStart: one nvidia-smi query into node_exporter's textfile collector, so
# Prometheus sees GPU use next to the rest of the VM's metrics. When nvidia-smi fails (driver gone,
# card fallen off the bus) the file is removed: stale numbers age out instead of being scraped as
# if current. Names follow nvidia-smi's fields, not DCGM's; Volta reports every one below.
set -euo pipefail
out=/var/lib/prometheus/node-exporter/gpu.prom
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# csv,noheader: one line per card — index,name,utilization.gpu,memory.used MiB,memory.total MiB,
# temperature.gpu,power.draw W (N/A on some cards). Names hold no commas.
if ! rows=$(nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw \
  --format=csv,noheader,nounits); then
  rm -f "$out"
  echo "gpu-metrics: nvidia-smi failed; no metrics left behind" >&2
  exit 1
fi

mib=1048576 # nounits reports memory in MiB
{
  echo '# HELP nvidia_smi_utilization_gpu_percent Percent of time over the last sample that the GPU ran kernels'
  echo '# TYPE nvidia_smi_utilization_gpu_percent gauge'
  while IFS=',' read -r i name util mu mt temp power; do
    printf 'nvidia_smi_utilization_gpu_percent{gpu="%s",name="%s"} %s\n' "$i" "${name# }" "${util//[[:space:]]/}"
  done <<< "$rows"

  echo '# HELP nvidia_smi_memory_used_bytes GPU memory in use'
  echo '# TYPE nvidia_smi_memory_used_bytes gauge'
  while IFS=',' read -r i name util mu mt temp power; do
    printf 'nvidia_smi_memory_used_bytes{gpu="%s",name="%s"} %s\n' "$i" "${name# }" "$(( ${mu//[[:space:]]/} * mib ))"
  done <<< "$rows"

  echo '# HELP nvidia_smi_memory_total_bytes Total GPU memory'
  echo '# TYPE nvidia_smi_memory_total_bytes gauge'
  while IFS=',' read -r i name util mu mt temp power; do
    printf 'nvidia_smi_memory_total_bytes{gpu="%s",name="%s"} %s\n' "$i" "${name# }" "$(( ${mt//[[:space:]]/} * mib ))"
  done <<< "$rows"

  echo '# HELP nvidia_smi_temperature_celsius GPU temperature in degrees C'
  echo '# TYPE nvidia_smi_temperature_celsius gauge'
  while IFS=',' read -r i name util mu mt temp power; do
    printf 'nvidia_smi_temperature_celsius{gpu="%s",name="%s"} %s\n' "$i" "${name# }" "${temp//[[:space:]]/}"
  done <<< "$rows"

  # Cards that don't report power simply have no series for it.
  echo '# HELP nvidia_smi_power_draw_watts GPU power draw in watts'
  echo '# TYPE nvidia_smi_power_draw_watts gauge'
  while IFS=',' read -r i name util mu mt temp power; do
    if [ "${power//[[:space:]]/}" = "N/A" ]; then continue; fi
    printf 'nvidia_smi_power_draw_watts{gpu="%s",name="%s"} %s\n' "$i" "${name# }" "${power//[[:space:]]/}"
  done <<< "$rows"
} > "$tmp"
chmod 0644 "$tmp" # mktemp made it 0600; node_exporter runs as prometheus
mv -T "$tmp" "$out"
trap - EXIT