#!/usr/bin/env bash
# gpu-state: report whether the tensor-core unlock is active, and snapshot
# the GPU state a benchmark run needs to be comparable.
#
# Exit codes: 0 = ok, 3 = nvidia-smi unavailable.
set -euo pipefail

find_bin() {
  local name=$1
  if command -v "$name" >/dev/null 2>&1; then
    command -v "$name"
  elif [ -x "/run/current-system/sw/bin/$name" ]; then
    echo "/run/current-system/sw/bin/$name"
  else
    return 1
  fi
}

NVSMI=$(find_bin nvidia-smi) || {
  echo "gpu-state: nvidia-smi not found; is hardware.nvidia enabled?" >&2
  exit 3
}
JOURNALCTL=$(find_bin journalctl) || JOURNALCTL=""
MODPROBE=$(find_bin lsmod) || MODPROBE=""

LABEL=${1:-}

state=stock
detail="no gpu_unlock module in the kernel log"

kernel_param=$(tr ' ' '\n' < /proc/cmdline | grep -E '^gpu_unlock\.' | tr '\n' ' ' || true)
param_targets=$(echo "$kernel_param" | sed -n 's/.*gpu_unlock\.targets=\([^ ]*\).*/\1/p' || true)

log_lines=""
if [ -n "$JOURNALCTL" ]; then
  log_lines=$("$JOURNALCTL" -k -b 2>/dev/null | grep -i 'gpu_unlock' || true)
fi

module_loaded=no
if [ -d /sys/module/gpu_unlock ]; then
  module_loaded=yes
fi

if [ -n "$log_lines" ] && echo "$log_lines" | grep -q 'unlocked'; then
  state=unlocked
  detail=$(echo "$log_lines" | grep 'unlocked' | head -4 | tr '\n' '; ')
elif [ -n "$log_lines" ]; then
  state=partial
  detail=$(echo "$log_lines" | head -4 | tr '\n' '; ')
fi

targets_sys=$(cat /sys/module/gpu_unlock/parameters/targets 2>/dev/null || echo "")
resume_sys=$(cat /sys/module/gpu_unlock/parameters/resume 2>/dev/null || echo "")

read -r gpu_name gpu_pci gpu_pstate gpu_power gpu_limit gpu_sm gpu_mem gpu_temp <<< "$(
  "$NVSMI" --query-gpu=name,pci.bus_id,pstate,power.draw,enforced.power.limit,clocks.current.sm,clocks.current.memory,temperature.gpu \
    --format=csv,noheader,nounits | head -1
)"

pci_slot=$(echo "$gpu_pci" | sed 's/00000000/0000/' | tr 'A-Z' 'a-z')

printf 'state: %s\n' "$state"
printf 'detail: %s\n' "$detail"
printf 'module loaded: %s\n' "$module_loaded"
printf 'kernel params: %s\n' "${kernel_param:-none}"
printf 'module targets param: %s\n' "${targets_sys:-n/a}"
printf 'module resume param: %s\n' "${resume_sys:-n/a}"
printf 'gpu: %s at %s\n' "$gpu_name" "$pci_slot"
printf 'driver: %s\n' "$("$NVSMI" --query-gpu=driver_version --format=csv,noheader | head -1)"
printf 'power: %s W drawn, %s W enforced limit\n' "$gpu_power" "$gpu_limit"
printf 'clocks: SM %s MHz, mem %s MHz (SM max %s MHz)\n' \
  "$gpu_sm" "$gpu_mem" \
  "$("$NVSMI" --query-gpu=clocks.max.sm --format=csv,noheader,nounits | head -1)"
printf 'temperature: %s C, pstate %s\n' "$gpu_temp" "$gpu_pstate"
printf 'kernel: %s\n' "$(uname -r)"

if [ -n "$LABEL" ]; then
  case "$LABEL" in
    stock|baseline|off)
      if [ "$state" != stock ]; then
        printf 'WARNING: label "%s" but the card looks %s. This run is not a clean before-shot.\n' "$LABEL" "$state" >&2
        exit 4
      fi
      ;;
    unlocked|after|on)
      if [ "$state" != unlocked ]; then
        printf 'WARNING: label "%s" but the card looks %s. Reboot after enabling gpu-unlock.\n' "$LABEL" "$state" >&2
        exit 4
      fi
      ;;
  esac
fi
