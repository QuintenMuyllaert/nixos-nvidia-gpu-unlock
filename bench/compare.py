#!/usr/bin/env python3
"""Compare two gpu-bench runs and print the before/after delta.

  gpu-compare results/stock results/unlocked
  gpu-compare stock unlocked            # resolves to results/<label>
  gpu-compare stock unlocked --csv out.csv
  gpu-compare stock unlocked --md       # markdown table for a report

The delta column is the headline answer. The control column is the honesty
check: memory bandwidth and FP32/INT8 GEMM are not touched by nvidia-gpu-unlock, so
if they move by more than a few percent the two runs were not in the same
machine state (clocks, power limit, background load) and the tensor-core
delta is not attributable to the unlock.
"""

import argparse
import json
import math
import os
import sys
import csv as csvmod

# Probes nvidia-gpu-unlock is expected to move, and probes that must stay flat.
CONTROL_PREFIXES = ("mem/", "gemm/fp32", "gemm/int8", "xform/fp32", "xform/int8")
TENSOR_DTYPES = ("bf16", "fp16", "tf32")

METRIC_UNITS = {"tflops": "TFLOPS", "tokens_per_s": "tok/s", "gbytes_per_s": "GB/s"}


def load(label):
    """Accept a directory path or a bare label under results/."""
    for cand in (label, os.path.join("results", label)):
        p = os.path.join(cand, "summary.json")
        if os.path.exists(p):
            return json.load(open(p))
    sys.exit(f"gpu-compare: no summary.json for '{label}'. Run gpu-bench {label} first.")


def shape_str(p):
    return ",".join(f"{k}={p['shape'][k]}" for k in ("n", "seq", "mib") if k in p["shape"])


def is_control(keyname):
    return any(keyname.startswith(c) for c in CONTROL_PREFIXES)


def geomean(ratios):
    if not ratios:
        return None
    return math.exp(sum(math.log(r) for r in ratios) / len(ratios))


def fmt(x, nd=2):
    return "-" if x is None else f"{x:.{nd}f}"


def sampler_line(name, s):
    if not s:
        return f"  {name}: no sampler data"
    return (f"  {name}: avg {s['avg_power_w']} W, avg SM {s['avg_sm_mhz']} MHz "
            f"(max {s['max_sm_mhz']}), {s['pct_power_limited']}% power-limited, "
            f"max {s['max_temp_c']} C, {s['samples']} samples")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("before")
    ap.add_argument("after")
    ap.add_argument("--csv", help="write a CSV of the deltas")
    ap.add_argument("--md", action="store_true", help="markdown table")
    args = ap.parse_args()

    b, a = load(args.before), load(args.after)

    rows = []
    shared = [k for k in b["probes"] if k in a["probes"]]
    for k in shared:
        pb, pa = b["probes"][k], a["probes"][k]
        vb, va = pb["value"], pa["value"]
        delta = ratio = None
        if vb not in (None, 0) and va is not None:
            delta = (va - vb) / vb * 100.0
            ratio = va / vb
        rows.append({
            "key": k,
            "dtype": pb["dtype"],
            "shape": shape_str(pb),
            "unit": METRIC_UNITS.get(pb["primary"], pb["primary"]),
            "before": vb,
            "after": va,
            "delta_pct": delta,
            "ratio": ratio,
            "control": is_control(k),
        })

    # Table
    if args.md:
        head = f"| {'probe':<30} | {'before':>10} | {'after':>10} | {'delta':>9} |"
        print(head)
        print("|" + "-" * (len(head) - 2) + "|")
    else:
        width = max((len(r["dtype"] + "/" + r["shape"]) for r in rows), default=20)
        print(f"{'probe'.ljust(width)} {'before':>10} {'after':>10} {'delta':>9}  ratio")
        print("-" * (width + 34))

    for r in rows:
        d = "-" if r["delta_pct"] is None else f"{r['delta_pct']:+.1f}%"
        probe = r["dtype"] + "/" + r["shape"]
        if args.md:
            tag = " (control)" if r["control"] else ""
            print(f"| {probe + tag:<30} | {fmt(r['before']):>10} | {fmt(r['after']):>10} | {d:>9} |")
        else:
            ra = "-" if r["ratio"] is None else f"{r['ratio']:.3f}x"
            tag = " *" if r["control"] else ""
            print(f"{probe + tag:<{width}} {fmt(r['before']):>10} {fmt(r['after']):>10} {d:>9}  {ra}")

    # Headline: geometric mean speedup over the tensor-core probes.
    tensor = [r["ratio"] for r in rows
              if not r["control"] and r["ratio"] and r["dtype"] in TENSOR_DTYPES]
    noncontrol = [r["ratio"] for r in rows if not r["control"] and r["ratio"]]

    g_tensor = geomean(tensor)
    g_all = geomean(noncontrol)

    print()
    print("HEADLINE")
    if g_tensor:
        print(f"  tensor-core probes (bf16/fp16/tf32): geometric mean {g_tensor:.3f}x "
              f"({(g_tensor - 1) * 100:+.1f}%) over {len(tensor)} probes")
    if g_all:
        print(f"  all non-control probes:              geometric mean {g_all:.3f}x "
              f"over {len(noncontrol)} probes")

    # Control check: the honesty gate.
    controls = [r for r in rows if r["control"] and r["delta_pct"] is not None]
    print()
    print("CONTROL CHECK (must be flat; nvidia-gpu-unlock does not touch these)")
    drifted = []
    for r in controls:
        flag = "  <-- drift" if abs(r["delta_pct"]) > 3.0 else ""
        if abs(r["delta_pct"]) > 3.0:
            drifted.append(r)
        print(f"  {r['key']:<34} {r['delta_pct']:+.1f}%{flag}")

    if drifted:
        worst = max(drifted, key=lambda r: abs(r["delta_pct"]))
        print()
        print(f"WARNING: {len(drifted)} control probe(s) moved by more than 3% "
              f"(worst: {worst['key']} at {worst['delta_pct']:+.1f}%).")
        print("The two runs were not in the same machine state, so the tensor-core "
              "delta is NOT attributable to the unlock. Check:")
        print("  - power limit / clock limits, listed below")
        print("  - background load, thermal throttling, suspend state")
        print("  - identical gpumma flags for both runs (sizes, seq, layers, iters)")
        print("  - that the 'stock' run was taken after a reboot, not just a rebuild")

    meta_b, meta_a = b["meta"], a["meta"]
    print()
    print("MACHINE STATE")
    print(f"  before: state={meta_b.get('state')} gpu={meta_b.get('gpu')} "
          f"limit={meta_b.get('power_limit')}W kernel={meta_b.get('kernel')} "
          f"driver={meta_b.get('driver')}")
    print(f"  after:  state={meta_a.get('state')} gpu={meta_a.get('gpu')} "
          f"limit={meta_a.get('power_limit')}W kernel={meta_a.get('kernel')} "
          f"driver={meta_a.get('driver')}")
    print(sampler_line("before", b.get("sampler", {})))
    print(sampler_line("after", a.get("sampler", {})))

    keys = ("power_limit", "gpu", "kernel", "driver", "sizes", "seq", "layers", "iters")
    diffs = [k for k in keys if meta_b.get(k) != meta_a.get(k)]
    if diffs:
        print(f"  NOTE: these differ between the runs: {', '.join(diffs)}")
    if meta_b.get("state") == meta_a.get("state"):
        print(f"  NOTE: both runs report state={meta_b.get('state')}. Labels "
              f"'{meta_b.get('label')}' / '{meta_a.get('label')}' are swapped, "
              "or the unlock is not active in either run.")

    only_b = [k for k in b["probes"] if k not in a["probes"]]
    only_a = [k for k in a["probes"] if k not in b["probes"]]
    if only_b or only_a:
        print()
        print("NOT COMPARED (only present in one run)")
        for k in only_b:
            print(f"  before only: {k}")
        for k in only_a:
            print(f"  after only:  {k}")

    if args.csv:
        with open(args.csv, "w", newline="") as f:
            w = csvmod.writer(f)
            w.writerow(["probe", "bench", "dtype", "shape", "unit",
                        "before", "after", "delta_pct", "ratio", "control"])
            for r in rows:
                w.writerow([r["key"], r["key"].split("/")[0], r["dtype"], r["shape"],
                            r["unit"], r["before"], r["after"],
                            None if r["delta_pct"] is None else round(r["delta_pct"], 3),
                            None if r["ratio"] is None else round(r["ratio"], 6),
                            r["control"]])
        print(f"\ngpu-compare: wrote {args.csv}")


if __name__ == "__main__":
    main()
