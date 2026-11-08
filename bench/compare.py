#!/usr/bin/env python3
"""Compare two gpu-bench runs and print the before/after delta.

  gpu-compare stock unlocked
  gpu-compare results/stock results/unlocked

Rows with no effect from gpu-unlock are grouped as controls, and the
spread of the controls is reported as the noise floor: if the controls
moved a lot, the two runs were not in the same machine state and the
headline delta is not trustworthy.
"""

import json
import os
import sys

# dtype -> is this the path gpu-unlock sits on?
AFFECTED = {"bf16", "fp16", "tf32"}
CONTROL_BENCHES = {"mem"}


def load(dirpath, label):
    if os.path.isdir(dirpath):
        path = os.path.join(dirpath, "summary.json")
    else:
        path = os.path.join(dirpath, "summary.json")
    if not os.path.exists(path):
        # allow "label" alone with results/<label>/summary.json
        path = os.path.join("results", dirpath, "summary.json")
    with open(path) as f:
        return json.load(f)


def is_control(probe):
    if probe["bench"] in CONTROL_BENCHES:
        return True
    return probe["dtype"] not in AFFECTED


def fmt(v):
    if v is None:
        return "-"
    if abs(v) >= 100:
        return f"{v:.1f}"
    return f"{v:.2f}"


def main():
    if len(sys.argv) < 3:
        print("usage: gpu-compare <before> <after> [--dir results]", file=sys.stderr)
        return 2

    base_label, new_label = sys.argv[1], sys.argv[2]
    root = "results"
    for i, a in enumerate(sys.argv):
        if a == "--dir":
            root = sys.argv[i + 1]

    def load_one(label):
        path = os.path.join(root, label, "summary.json")
        if not os.path.exists(path):
            sys.exit(f"gpu-compare: missing {path}; run gpu-bench {label} first")
        return json.load(open(path))

    base = load_one(base_label)
    new = load_one(new_label)

    keys = list(base["probes"].keys())
    for k in new["probes"]:
        if k not in keys:
            keys.append(k)

    rows = []
    control_deltas = []
    for k in keys:
        b = base["probes"].get(k)
        n = new["probes"].get(k)
        if not b or not n:
            continue
        bv, nv = b["value"], n["value"]
        if bv in (0, None) or nv is None:
            continue
        delta = (nv / bv - 1.0) * 100.0
        rows.append((k, b, n, delta, is_control(b)))
        if is_control(b):
            control_deltas.append(delta)

    name = f"{base_label} -> {new_label}"
    print("=" * 74)
    print(f"  {name}  ({base['meta'].get('gpu')})")
    print("=" * 74)

    def state(m):
        return f"state={m.get('state')} limit={m.get('power_limit')}W kernel={m.get('kernel')}"

    print(f"  before: {state(base['meta'])}")
    print(f"  after:  {state(new['meta'])}")

    bs, ns = base.get("sampler", {}), new.get("sampler", {})
    if bs and ns:
        print(f"  before: avg {bs['avg_power_w']} W, avg SM {bs['avg_sm_mhz']} MHz, "
              f"{bs['pct_power_limited']}% power-limited, max {bs['max_temp_c']} C")
        print(f"  after:  avg {ns['avg_power_w']} W, avg SM {ns['avg_sm_mhz']} MHz, "
              f"{ns['pct_power_limited']}% power-limited, max {ns['max_temp_c']} C")
    print()

    print(f"{'probe':<34} {'before':>10} {'after':>10} {'delta':>8}  {'metric':>12}")
    print("-" * 74)
    for k, b, n, delta, control in rows:
        tag = "ctrl" if control else "unlocked path"
        p = b["primary"]
        print(f"{k:<34} {fmt(b['value']):>10} {fmt(n['value']):>10} "
              f"{delta:>+7.1f}%  {p:>12}  {tag}")

    affected = [d for k, b, n, d, c in rows if not c]
    print()
    if affected:
        avg = sum(affected) / len(affected)
        best = max(affected)
        worst = min(affected)
        print(f"TENSOR-CORE PROBES (bf16/fp16/tf32): "
              f"mean {avg:+.1f}%, best {best:+.1f}%, worst {worst:+.1f}%, n={len(affected)}")
    if control_deltas:
        spread = max(control_deltas) - min(control_deltas)
        mean_c = sum(control_deltas) / len(control_deltas)
        print(f"CONTROLS (fp32/int8/mem): mean {mean_c:+.1f}%, spread {spread:.1f}%")
        if spread > 5.0:
            print("  WARNING: controls moved by more than 5%. The two runs were not")
            print("  in the same machine state (clocks, power limit, background load).")
            print("  Treat the tensor deltas above as unreliable.")
        else:
            print("  Controls are stable: the deltas are tensor rate, not clocks.")
    print()

    xform = [
        (k, b, n, d) for k, b, n, d, c in rows
        if b["bench"] == "xform" and b["dtype"] in AFFECTED and b["primary"] == "tokens_per_s"
    ]
    if xform:
        print("Headline (LLM prefill proxy, tokens/s):")
        for k, b, n, d in xform:
            print(f"  {k}: {fmt(b['value'])} -> {fmt(n['value'])} ({d:+.1f}%)")
    print("=" * 74)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
