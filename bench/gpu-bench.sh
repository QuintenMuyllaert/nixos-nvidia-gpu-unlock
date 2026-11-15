#!/usr/bin/env bash
# gpu-bench: run the whole suite once, labelled, into results/<label>/.
#
#   gpu-bench stock      # before: nvidia-gpu-unlock disabled, rebooted
#   gpu-bench unlocked   # after:  nvidia-gpu-unlock enabled, rebooted
#   gpu-compare stock unlocked
#
# Tunables (env):
#   GPU_BENCH_DIR=results  GPU_BENCH_SIZES=4096,8192,12288,16384
#   GPU_BENCH_SEQ=2048     GPU_BENCH_LAYERS=32   GPU_BENCH_ITERS=20
#   GPU_BENCH_WARMUP=2     GPU_BENCH_MODES=mem,gemm,xform  GPU_BENCH_GPU=0
#   GPU_BENCH_MAX_UTIL=10  (refuse to run if the card is already busy)
set -euo pipefail

LABEL=${1:-}
if [ -z "$LABEL" ]; then
  echo "usage: gpu-bench <label>   e.g. gpu-bench stock" >&2
  exit 2
fi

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
  echo "gpu-bench: nvidia-smi not found" >&2
  exit 3
}

DIR=${GPU_BENCH_DIR:-results}/$LABEL
SIZES=${GPU_BENCH_SIZES:-4096,8192,12288,16384}
SEQ=${GPU_BENCH_SEQ:-2048}
LAYERS=${GPU_BENCH_LAYERS:-32}
ITERS=${GPU_BENCH_ITERS:-20}
WARMUP=${GPU_BENCH_WARMUP:-2}
MODES=${GPU_BENCH_MODES:-mem,gemm,xform}
GPU=${GPU_BENCH_GPU:-0}
MAX_UTIL=${GPU_BENCH_MAX_UTIL:-10}

mkdir -p "$DIR"

# 1. Refuse to run against a busy card. A run that overlaps another
#    workload is not comparable to anything.
max_util=0
tick=0
while [ "$tick" -lt 3 ]; do
  u=$("$NVSMI" --query-gpu=utilization.gpu --format=csv,noheader,nounits | head -1)
  if [ "$u" -gt "$max_util" ]; then max_util=$u; fi
  tick=$((tick + 1))
  sleep 1
done
if [ "$max_util" -gt "$MAX_UTIL" ]; then
  echo "gpu-bench: GPU utilisation is ${max_util}% (max allowed ${MAX_UTIL}%)." >&2
  echo "gpu-bench: stop whatever is using the card, then run again." >&2
  exit 5
fi

# 1b. Refuse to run when the card has no free memory: a job already on the
#     card makes cudaSetDevice fail with "out of memory", and any numbers
#     produced alongside it are not comparable to anything.
min_free=${GPU_BENCH_MIN_FREE:-4096}
mem_free=$("$NVSMI" --query-gpu=memory.free --format=csv,noheader,nounits | head -1)
if [ "$mem_free" -lt "$min_free" ]; then
  echo "gpu-bench: only ${mem_free} MiB of GPU memory is free; this run needs at least ${min_free}." >&2
  echo "gpu-bench: stop the job using the card (check 'nvidia-smi'), then run again." >&2
  exit 5
fi

# 2. Record the GPU state. gpu-state exits non-zero when the label does not
#    match reality, so a "stock" run cannot be taken on an unlocked card.
set +e
STATE_OUT=$(gpu-state "$LABEL")
STATE_RC=$?
set -e
echo "$STATE_OUT" > "$DIR/state.txt"
if [ "$STATE_RC" -ne 0 ]; then
  cat "$DIR/state.txt" >&2
  exit "$STATE_RC"
fi
STATE=$(awk -F': ' '/^state: /{print $2}' "$DIR/state.txt")

cat > "$DIR/meta.env" <<EOF
label=$LABEL
state=$STATE
date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
host=$(hostname)
kernel=$(uname -r)
cmdline=$(cat /proc/cmdline)
driver=$("$NVSMI" --query-gpu=driver_version --format=csv,noheader | head -1)
gpu=$("$NVSMI" --query-gpu=name --format=csv,noheader | head -1)
pci=$("$NVSMI" --query-gpu=pci.bus_id --format=csv,noheader | head -1)
power_limit=$("$NVSMI" --query-gpu=enforced.power.limit --format=csv,noheader,nounits | head -1)
power_default=$("$NVSMI" --query-gpu=power.default_limit --format=csv,noheader,nounits | head -1)
sm_max=$("$NVSMI" --query-gpu=clocks.max.sm --format=csv,noheader,nounits | head -1)
sizes=$SIZES
seq=$SEQ
layers=$LAYERS
iters=$ITERS
warmup=$WARMUP
modes=$MODES
gpu_index=$GPU
EOF

# 3. Sample power, clocks and throttle reasons at 1 Hz while the suite runs,
#    so any speedup can be attributed to the tensor rate and not to a clock
#    difference.
"$NVSMI" --query-gpu=timestamp,utilization.gpu,temperature.gpu,power.draw,power.limit,\
enforced.power.limit,clocks.current.sm,clocks.current.memory,pstate,\
clocks_event_reasons.active,clocks_event_reasons.sw_power_cap,clocks_event_reasons.hw_slowdown \
  --format=csv -lms 1000 > "$DIR/sampler.csv" &
SAMPLER=$!
trap 'kill $SAMPLER 2>/dev/null || true' EXIT

: > "$DIR/raw.jsonl"

run_mode() {
  local mode=$1
  echo "gpu-bench: running mode=$mode" >&2
  gpumma --mode="$mode" --sizes="$SIZES" --seq="$SEQ" --layers="$LAYERS" \
    --iters="$ITERS" --warmup="$WARMUP" --gpu="$GPU" >> "$DIR/raw.jsonl"
}

IFS=, read -r -a mode_list <<< "$MODES"
for m in "${mode_list[@]}"; do
  run_mode "$m"
done

kill "$SAMPLER" 2>/dev/null || true
trap - EXIT

# 4. Reduce to summary.json + a readable table.
gpu-summarize --dir "$DIR" --label "$LABEL"

echo >&2
echo "gpu-bench: wrote $DIR/summary.json" >&2
echo "gpu-bench: run the same command after rebooting with the other setting," >&2
echo "gpu-bench: then 'gpu-compare stock unlocked' for the delta table." >&2
