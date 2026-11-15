#!/usr/bin/env python3
"""Reduce one gpu-bench run into summary.json and print a readable table.

Primary metric per probe:
  gemm  -> tflops          (bf16/fp16/tf32 are the ones nvidia-gpu-unlock moves)
  xform -> tokens_per_s
  mem   -> gbytes_per_s    (control)
Plus the 1 Hz power/clock/throttle sampler, so a speedup can be attributed
to tensor rate and not to a clock difference between runs.
"""

import argparse
import csv
import json
import os
import statistics

PROBES = {}
ORDER = []

BENCH_PRIMARY = {"gemm": "tflops", "xform": "tokens_per_s", "mem": "gbytes_per_s"}


def probe_key(d):
    b = d["bench"]
    if b == "gemm":
        return f"{b}/{d['dtype']}/n={d['n']}"
    if b == "xform":
        return f"{b}/{d['dtype']}/seq={d['seq']}"
    if b == "mem":
        return f"{b}/{d['dtype']}/mib={d['mib']}"
    return None


def load_meta(path):
    meta = {}
    if os.path.exists(path):
        for line in open(path):
            line = line.rstrip("\n")
            if not line:
                continue
            k, _, v = line.partition("=")
            meta[k] = v
    return meta


def sampler_stats(path):
    if not os.path.exists(path):
        return {}
    rows = []
    with open(path) as f:
        for row in csv.DictReader(f):
            # nvidia-smi CSV headers carry unit suffixes, e.g.
            # "clocks.current.sm [MHz]" and "power.draw [W]". Normalise them
            # so the lookups below are stable.
            rows.append({k.split(" [")[0].strip(): v for k, v in row.items()})
    if not rows:
        return {}

    def num(col):
        vals = []
        for r in rows:
            v = r.get(col, "")
            v = v.replace(" MHz", "").replace(" W", "").strip()
            try:
                vals.append(float(v))
            except ValueError:
                pass
        return vals

    power_limited = sum(
        1 for r in rows if (r.get("clocks_event_reasons.sw_power_cap") or "").strip() == "Active"
    )
    hw_slow = sum(
        1 for r in rows if (r.get("clocks_event_reasons.hw_slowdown") or "").strip() == "Active"
    )
    sm = num("clocks.current.sm")
    power = num("power.draw")
    temp = num("temperature.gpu")

    def mean(xs):
        return round(statistics.mean(xs), 2) if xs else None

    return {
        "samples": len(rows),
        "avg_power_w": mean(power),
        "max_power_w": round(max(power), 2) if power else None,
        "avg_sm_mhz": mean(sm),
        "max_sm_mhz": round(max(sm)) if sm else None,
        "min_sm_mhz": round(min(sm)) if sm else None,
        "avg_temp_c": mean(temp),
        "max_temp_c": round(max(temp)) if temp else None,
        "pct_power_limited": round(100.0 * power_limited / len(rows), 1),
        "pct_hw_slowdown": round(100.0 * hw_slow / len(rows), 1),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--label", required=True)
    args = ap.parse_args()

    meta = load_meta(os.path.join(args.dir, "meta.env"))

    for line in open(os.path.join(args.dir, "raw.jsonl")):
        line = line.strip()
        if not line:
            continue
        d = json.loads(line)
        if d["bench"] == "meta":
            meta["device_name"] = d["name"]
            meta["cc"] = d["cc"]
            meta["cublas"] = d["cublas"]
            meta["sm_count"] = d["sm_count"]
            continue
        k = probe_key(d)
        if k is None:
            continue
        if k not in PROBES:
            ORDER.append(k)
        PROBES[k] = {
            "bench": d["bench"],
            "dtype": d["dtype"],
            "shape": {
                kk: vv for kk, vv in d.items() if kk not in ("bench", "dtype", "iters", "ms")
            },
            "ms": d.get("ms"),
            "primary": BENCH_PRIMARY[d["bench"]],
            "value": d.get(BENCH_PRIMARY[d["bench"]]),
        }

    summary = {
        "label": args.label,
        "meta": meta,
        "probes": {k: PROBES[k] for k in ORDER},
        "sampler": sampler_stats(os.path.join(args.dir, "sampler.csv")),
    }

    with open(os.path.join(args.dir, "summary.json"), "w") as f:
        json.dump(summary, f, indent=2)

    s = summary["sampler"]
    print(f"run {args.label}: state={meta.get('state')} gpu={meta.get('gpu')} "
          f"limit={meta.get('power_limit')}W kernel={meta.get('kernel')}")
    if s:
        print(f"  sampler: {s['samples']} samples, avg {s['avg_power_w']} W, "
              f"avg SM {s['avg_sm_mhz']} MHz (max {s['max_sm_mhz']}), "
              f"{s['pct_power_limited']}% samples power-limited, "
              f"max {s['max_temp_c']} C")
    print()
    print(f"{'probe':<28} {'value':>12} {'metric':>12}")
    for k in ORDER:
        p = PROBES[k]
        shape = ",".join(f"{a}={b}" for a, b in p["shape"].items() if a not in ("tflops", "tokens_per_s", "gbytes_per_s"))
        name = f"{p['bench']}/{p['dtype']}/{shape}"
        print(f"{name:<28} {p['value']:>12.2f} {p['primary']:>12}")


if __name__ == "__main__":
    main()
