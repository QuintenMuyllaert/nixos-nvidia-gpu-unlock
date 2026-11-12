# gpu-unlock for NixOS + before/after benchmark suite

Unlocks full-rate FP16/BF16/TF32 tensor cores on NVIDIA GeForce (Zagitta
[`gpu-unlock`](https://github.com/Zagitta/gpu-unlock)) from a NixOS module, and
gives you a benchmark suite to measure the effect yourself.

Nothing here has been applied to `/etc/nixos`. You add the config yourself.

## Your machine (detected)

```
gpu:    NVIDIA GeForce RTX 3090 at 0000:e1:00.0   <- GA102, supported, stable upstream
driver: 595.112.07 (open kernel module)
kernel: 7.3.1
power:  350 W enforced limit, 350 W default
```

`gpu-unlock.targets = [ "0000:e1:00.0" ]` is the address to use. `all` also
works on a single-GPU box.

## Adding it to your config

Add the flake as an input, import the module, enable it:

```nix
# flake.nix
inputs.gpu-unlock = {
  url = "github:your-name/gpu-unlock";   # or path:/home/quinten/Desktop/benchmark
};

# in your host config (e.g. hosts/freedom/configuration.nix)
{ inputs, config, ... }:
{
  imports = [ inputs.gpu-unlock.nixosModules.gpu-unlock ];

  gpu-unlock.enable = true;
  gpu-unlock.targets = [ "0000:e1:00.0" ];
  gpu-unlock.resume = true;   # keep unlocked after suspend
}
```

Then `nixos-rebuild switch` and **reboot**. The unlock runs in the initrd
before the NVIDIA driver binds the card, so a reboot is required: loading the
module by hand after boot does nothing.

Options:

| option | default | what it does |
|---|---|---|
| `gpu-unlock.enable` | `false` | everything is `mkIf`; disabling removes the module, firmware, service, params from the system |
| `gpu-unlock.targets` | `[ "all" ]` | PCI addresses (`lspci -D` form) or `"all"` |
| `gpu-unlock.resume` | `true` | re-unlock after suspend-to-RAM. `false` = card silently drops back to half speed on resume |
| `gpu-unlock.driverVersion` | `"610.43.03"` | the pinned NVIDIA release upstream's firmware is derived from; independent of your installed 595 driver |
| `gpu-unlock.src` | pinned upstream rev `7eb51bcca…` | bump to update; hash is checked |
| `gpu-unlock.patches` | `[ ]` | API-compat patches for kernels outside upstream's tested range |
| `gpu-unlock.nvidiaKernelSource` / `nvidiaInstaller` | official NVIDIA downloads, hashed | inputs for firmware extraction |
| `gpu-unlock.softdep` | `true` | writes `softdep nvidia pre: gpu_unlock` with `mkBefore` |
| `gpu-unlock.initrdService` | `true` | systemd unit in the initrd ordered before `systemd-udevd` |
| `gpu-unlock.package` | built for `config.boot.kernelPackages` | override to use a patched module build |

## The benchmark suite

Five tools, all built by this flake, all runnable from a NixOS system that has
no CUDA installed (the CUDA libraries are baked into the derivation's RPATH):

| tool | what it does |
|---|---|
| `gpumma` | cuBLAS probe. Emits JSON lines for dense GEMM TFLOPS (`bf16`, `fp16`, `tf32`, `fp32`, `int8`), an LLM-prefill-shaped workload reporting `tokens_per_s`, and device memory copy bandwidth. Writes nothing to disk. |
| `gpu-state` | Reports whether the unlock is active: reads the kernel command line, `/sys/module/gpu_unlock/`, and `journalctl -k -b`, plus driver, power limit, clocks, temperature, pstate. Takes a label and **exits non-zero if the label does not match reality**, so a "stock" run cannot be recorded on an already-unlocked card. |
| `gpu-bench <label>` | Runs the suite, labelled, into `results/<label>/`. Refuses to run if the card is busy (>10% util) or has <4 GiB free. Samples power/clocks/throttle reasons at 1 Hz throughout, writes `raw.jsonl`, `sampler.csv`, `meta.env`, `summary.json`. |
| `gpu-summarize` | Reduces one run's `raw.jsonl` + `sampler.csv` to `summary.json` and a table. Called by `gpu-bench`; run it yourself if you want to re-reduce a saved run. |
| `gpu-compare <before> <after>` | Delta table, geometric-mean headline for the tensor-core probes, and a **control check** that refuses to let you believe a speedup the data does not support. `--md` for a markdown table, `--csv out.csv` for a spreadsheet. |

### The protocol

```bash
# 1. BEFORE: gpu-unlock disabled, rebooted, card in stock state
gpu-bench stock

# 2. Add the config, nixos-rebuild switch, REBOOT

# 3. AFTER: gpu-unlock enabled
gpu-bench unlocked

# 4. The answer
gpu-compare stock unlocked
gpu-compare stock unlocked --md > report.md   # for a writeup
gpu-compare stock unlocked --csv deltas.csv
```

Tune the shape with env vars (`GPU_BENCH_SIZES`, `GPU_BENCH_SEQ`,
`GPU_BENCH_LAYERS`, `GPU_BENCH_ITERS`, `GPU_BENCH_WARMUP`, `GPU_BENCH_MODES`,
`GPU_BENCH_GPU`, `GPU_BENCH_DIR`). Defaults: sizes `4096,8192,12288,16384`,
`seq=2048`, `layers=32`, `iters=20`, `warmup=2`. Roughly 6–10 minutes per run
on a 3090.

### Why the comparison is trustworthy

The suite includes **controls**: FP32 GEMM and memory bandwidth. gpu-unlock
does not touch those. If they move by more than 3% between your two runs, the
machine was not in the same state (clocks, power limit, background load,
temperature throttling) and `gpu-compare` prints a warning that the tensor
delta is **not** attributable to the unlock. This is the failure mode of "I
measured a 40% speedup" posts.

The headline is a geometric mean over the `bf16`/`fp16`/`tf32` probes
(`gemm` + `xform`), so a single lucky GEMM size cannot carry the result.
`INT8` is reported as a reference for the "already full speed" path.

A real-world check independent of this suite, if you use llama.cpp:

```bash
llama-bench -m /path/to/model.gguf -p 2048 -n 128 -r 5   # before and after
```

## Files

```
nix/gpu-unlock.nix             the NixOS module (options + config, all mkIf)
nix/gpu-unlock-module.nix      gpu_unlock.ko built against config.boot.kernelPackages
nix/gpu-unlock-firmware.nix    firmware extracted from official NVIDIA inputs
nix/gpumma.nix                 CUDA benchmark derivation
bench/gpumma.cu                the probe
bench/gpu-state.sh             unlock detection + state snapshot
bench/gpu-bench.sh            labelled run driver
bench/summarize.py            raw.jsonl + sampler.csv -> summary.json
bench/compare.py              before/after delta + control check
flake.nix                      nixosModules.gpu-unlock, packages, devShell
```

`nix build .#all` gives the whole toolset; `nix run .#all` puts it on PATH.

## What has been validated here

Nothing has been applied to `/etc/nixos`; you do that yourself. These checks
ran on this machine:

- `gpu_unlock.ko` **compiles** against `linuxPackages_latest` (7.3.3) and
  installs `gpu_unlock.ko.xz` + `gpu_unlock.ko.cer` (the signing certificate
  the kmod aggregator needs; without it the initrd build fails).
- `modinfo` confirms the module requests the `gpu-unlock/610.43.03/…` firmware
  files, and the firmware derivation produces them.
- A **full NixOS system build** with the module enabled produced an initrd
  containing `lib/firmware/gpu-unlock/610.43.03/` (incl. `gsp_ga10x.bin.zst`
  and `booter_load_ga102.bin.zst` for your GA102 card),
  `lib/modules/7.3.1/extra/gpu_unlock.ko.xz`, and
  `gpu-unlock.service` (wired into `initrd.target.wants`) with
  `Before=systemd-udevd.service systemd-modules-load.service`.
- Kernel params in the built system: `gpu_unlock.targets=0000:e1:00.0
  gpu_unlock.resume=1`.
- `gpu-compare` was run on synthetic before/after data. On clean data it
  reports the tensor-core geomean and flat controls. On deliberately drifted
  data it flags the FP32/memory-bandwidth controls as moved and prints which
  machine-state fields differ (`power_limit`), the check that stops a bogus
  speedup claim.
- `gpu-state` reports `state: stock` on your current system and exits 4 when
  labelled `unlocked`, so a mislabelled run cannot slip through.
- `gpumma` compiles with `nvcc` against `cudaPackages` (CUDA 13) for
  `sm_86`, with no format warnings. The UUID segfault was reproduced with the
  old code and fixed (see Troubleshooting). `gpumma --mode=meta` runs on this
  machine and reaches `cudaSetDevice`; it fails with "out of memory" only
  because your own job currently holds the card (100% util, 208 MiB free).
  **The GPU benchmarks themselves have not been run**. That is yours.
- `gpu-bench` was exercised end-to-end with `GPU_BENCH_MODES=meta` (no GPU
  work): guards, `gpu-state`, `sampler.csv`, `meta.env` and `gpu-summarize` all
  ran and wrote the expected files. With the guards at their defaults it
  correctly refused your busy card with exit 5.

## Troubleshooting

**`gpumma` segfaulted on the meta line (fixed).** `cudaDeviceProp.uuid` is
`cudaUUID_t = struct CUuuid_st { char bytes[16]; }`, a 16-byte struct, not a
string. Passing it to `printf` as `%s` pushes the struct through varargs;
`printf` reads the UUID bytes as a pointer and dereferences them as an address,
so it segfaults before any work is measured. GCC states it directly:
`format '%s' expects argument of type 'char*', but argument 2 has type
'cudaUUID_t'`. The code now formats the 16 bytes into nvidia-smi's canonical
`GPU-8-4-4-4-12` hex form, and records the PCI bus id via
`cudaDeviceGetPCIBusId` so `raw.jsonl` pairs with `meta.env`'s `pci`.
Reproduced and fixed: old form segfaults (rc 139), new form prints the UUID
(rc 0). **Rebuild to pick the fix up** (`nix build .#all`, or rebuild if you
installed the toolset into a profile).

**`CUDA failure ... out of memory` at `cudaSetDevice`.** The card is saturated
by a job already running on it, so the CUDA runtime cannot create a context.
`gpu-bench` now refuses before starting when utilisation exceeds 10% or free
memory is under 4 GiB (exit 5, with the cause named). Stop the job using the
card first; `nvidia-smi` shows `memory.free`. The largest probe (`n=16384`)
needs about 1 GiB per matrix.

**`gpumma --mode=meta`** prints device metadata and does zero GPU work. Use it
to check the tool runs and sees the right card, without benchmarking.

**Refusing to run is intentional.** `gpu-bench` exits non-zero when the label
does not match the detected state (4), the card is busy (5), free memory is
insufficient (5), `nvidia-smi` is missing (3), or CUDA/cuBLAS calls fail (2/3).
Numbers measured alongside another workload are not comparable, so the suite
refuses to produce them.


## Caveats

- The module builds against `config.boot.kernelPackages`, so it follows your
  kernel. NVIDIA 595.112.07 is available in nixpkgs for `linuxPackages_latest`
  (7.3.1, your current setup), `linuxPackages_zen` (7.2.15-zen1) and
  `linuxPackages_6_12` (6.12.115). Kernels outside upstream's tested range may
  need a patch from `gpu-unlock.patches`; the module will fail loudly, not
  silently.
- Laptops: the card must never be fully powered off, or the unlock silently
  resets. Your box is a desktop, so this does not apply.
- Blackwell is not supported. Your 3090 is GA102, the most-tested target.
- `gpu-unlock.driverVersion` is upstream's pinned reference (610.43.03) and is
  **independent of your installed 595 driver**: the unlock does not need
  redoing when the driver updates.
- Upstream is at 59 issues / 59 open PRs; API-compat patches for newer kernels
  land there. `gpu-unlock.patches` is the escape hatch: add a `.patch` from
  the PR without editing these files.
- Suspend-to-RAM powers the card off and resets the selectors. `resume = true`
  (the default) re-unlocks on resume via the module's suspend notifier;
  `resume = false` means the card silently returns to half speed.

