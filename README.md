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
  url = "github:QuintenMuyllaert/nixos-nvidia-gpu-unlock";
  # or, while developing locally:
  # url = "path:/home/quinten/Desktop/benchmark";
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

### Finding the PCI address (the `0000:e1:00.0` string)

Run this on the machine that will run gpu-unlock, not on a different box.
`lspci` is at `/run/current-system/sw/bin/lspci` on NixOS:

```bash
lspci -Dd 10de:
```

`10de` is NVIDIA's PCI vendor id and `-D` forces the full domain prefix, so the
output starts with exactly the string `gpu-unlock.targets` wants. On this
machine, verbatim:

```
0000:e1:00.0 VGA compatible controller: NVIDIA Corporation GA102 [GeForce RTX 3090] (rev a1)
0000:e1:00.1 Audio device: NVIDIA Corporation GA102 High Definition Audio Controller (rev a1)
```

Take the address from the **display controller** line (the `.1` function is the
HDMI/DP audio device, not a GPU). With device ids and PCI class, which is the
form upstream's supported-GPU table uses:

```bash
lspci -Dnn | grep -i nvidia
```

```
0000:e1:00.0 VGA compatible controller [0300]: NVIDIA Corporation GA102 [GeForce RTX 3090] [10de:2204] (rev a1)
0000:e1:00.1 Audio device [0403]: NVIDIA Corporation GA102 High Definition Audio Controller [10de:1aef] (rev a1)
```

To confirm which driver is bound to that slot (gpu-unlock refuses a card some
driver has already initialised, so `nvidia` must *not* be bound when the unlock
runs, which is what the initrd ordering guarantees):

```bash
sudo lspci -Dnnk -s e1:00.0
```

```
0000:e1:00.0 VGA compatible controller [0300]: NVIDIA Corporation GA102 [GeForce RTX 3090] [10de:2204] (rev a1)
	Subsystem: ZOTAC International (MCO) Ltd. Device [19da:1613]
	Kernel driver in use: nvidia
	Kernel modules: nvidiafb, nouveau, nvidia_drm, nvidia
```

### nvidia-smi's format is different: trim it

`nvidia-smi` prints the domain with **eight** digits and the bus in **upper
case**, which is not the form the module wants:

```bash
nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader
# 00000000:E1:00.0
```

Trim the domain:

```bash
nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader | sed 's/^00000000/0000/'
# 0000:E1:00.0
```

Upper and lower case hex are both accepted by the kernel module (per upstream)
and by this module's `gpu-unlock.targets` validation, so `0000:E1:00.0` works.
`lspci` output is lowercase, so using `lspci` avoids the question.

The format is `<domain>:<bus>:<device>.<function>` as `lspci -D` prints it.
`gpu-state` prints the trimmed address (`gpu: NVIDIA GeForce RTX 3090 at
0000:e1:00.0`) and `gpu-bench` records it as `pci=` in
`results/<label>/meta.env`, so you can confirm `gpumma` measured the same card
the unlock targets.

`"all"` is fine on a single-GPU box. With two cards, list both addresses; the
display card is unlocked too, and its boot framebuffer is removed just before
the card's reset, so the screen goes blank from that reset until `nvidia-drm`
takes over.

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
nix/check-module-install.sh   signing-aware install check (used by the build)
tests/check-module-install.sh 11-case harness for the above
flake.nix                      nixosModules.gpu-unlock, packages, checks, devShell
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

- `gpu_unlock.ko` **compiled on your kernel** (`linux-7.2.6`): your build log
  shows `CC`, `LD`, `MODPOST`, `BTF` succeeding and `INSTALL`/`STRIP`/`XZ`
  running. Only the `.cer` assertion failed, and that is fixed as described in
  Troubleshooting.
- The signing check passes your kernel's **real** `.config`
  (`# CONFIG_MODULE_SIG is not set`) against a directory containing only
  `gpu_unlock.ko.xz`, and still fails a signing kernel
  (`CONFIG_MODULE_SIG_ALL=y`) against the same directory, so the check is not
  just relaxed, it is conditional.
- `tests/check-module-install.sh`: 11 cases, all pass, and it runs as
  `nix flake check`.
- `nix flake check` also builds `gpu_unlock.ko` for `linuxPackages` (6.18.62),
  `linuxPackages_6_12` (6.12.116), `linuxPackages_latest` (7.3.3) and
  `linuxPackages_zen` (7.2.15-zen1). All four pass, so the 7.2 API family your
  `linux-7.2.6` sits in is covered by a real build, not by simulation.
  `nix flake check` reports `all checks passed!`.
- `gpumma` compiles with `-Wall -Wextra` through `-Xcompiler` with no
  warnings. The UUID format is byte-identical to `nvidia-smi
  --query-gpu=uuid` on this machine (`GPU-61edbe13-701d-a3de-6632-283836b721fa`).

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


### Kernel module signing: the `gpu_unlock.ko.cer` failure

A build that fails in `installPhase` with a message about
`gpu_unlock.ko.cer` means the kernel you are building against does not sign
modules. Recent nixpkgs kernels set `CONFIG_MODULE_SIG_ALL=y` and sign every
module with `kmodigest`, which emits `<module>.ko.cer`; the kmod aggregator cats
those certificates into `modules.cer`, so a missing certificate does break the
initrd build. Kernels with `# CONFIG_MODULE_SIG is not set` cannot sign at all:
no certificate is produced, and requiring one is a bug in this module, not in
the kernel.

The certificate is genuinely required downstream.
`pkgs/os-specific/linux/kmod/aggregator.nix` runs, in `postBuild`:

```sh
sed "1,$(wc -l < modules.order)d; s/\.ko.*/.ko.cer/" modules.dep \
    | xargs -d'\n' cat >> modules.cer
```

It skips the first *N* lines of `modules.dep` (*N* = line count of
`modules.order`, the in-tree modules) and cats `<module>.ko.cer` for every
remaining line. Remaining lines are the **external** modules, which is exactly
`gpu_unlock.ko`. Verified by building `pkgs.aggregateModules` with the
certificate removed:

```
cat: extra/gpu_unlock.ko.cer: No such file or directory
```

So the file must exist. The check reads the kernel's own config
(`${kernel.dev}/lib/modules/${kernel.modDirVersion}/build/.config`) and
handles each case:

- `CONFIG_MODULE_SIG_ALL=y` → module **and** non-empty `.cer` required. The
  kernel signed, so a missing certificate means signing itself broke; fail
  loudly.
- signing disabled (`# CONFIG_MODULE_SIG is not set`) → the kernel produced no
  certificate, so the check **creates an empty one**. The unsigned module
  loads (the kernel does not verify signatures) and the aggregator's `cat`
  succeeds, appending zero bytes to `modules.cer`.
- kernel config unreadable → empty certificate created, reported as such.

`nix build .#gpu-unlock-module` runs the check, so it fails loudly with the
reason named rather than in the initrd build.

An unsigned module loads fine when the kernel does not enforce signing. If
`CONFIG_MODULE_SIG_FORCE=y` is set, or the kernel is in `lockdown` integrity
mode, the kernel refuses unsigned modules and gpu_unlock cannot load. Check
`cat /sys/kernel/security/lockdown` and `CONFIG_MODULE_SIG_FORCE` in your
kernel config before blaming the module.

`Warning: modules_install: missing 'System.map' file. Skipping depmod.` printed
during the build is harmless: `DEPMOD=true` means depmod is never run against
the live system, and the module closure build runs its own depmod.

`tests/check-module-install.sh` (run by `nix flake check`) covers signed and
unsigned kernels, `.ko`/`.ko.xz`/`.ko.zst`, missing certificate, empty
certificate, certificate-only directories, and unreadable kernel config.

### Custom kernels: the `linux-7.2.6` case

`birdiePC` runs `linux-7.2.6`, a kernel outside nixpkgs. Its build log showed the
module compiling (`CC`, `LD`, `MODPOST`, `BTF`) and `INSTALL` / `STRIP` / `XZ`
running, then failing in `installPhase`. The cause was this module's own
`postInstall` check demanding `gpu_unlock.ko.cer` on a kernel whose config has
`# CONFIG_MODULE_SIG is not set`: that kernel cannot sign, so no certificate
exists, and requiring one was a bug here, not in the kernel.

The check now reads the kernel's own `.config` and requires the certificate only
when `CONFIG_MODULE_SIG_ALL=y`. `gpu_unlock.ko` also builds against
`linuxPackages_zen` (`7.2.15-zen1`), verified as a real nix build that produced
`gpu_unlock.ko.xz` + `gpu_unlock.ko.cer`.

Nothing to change on your side: `gpu-unlock.package` is computed from
`config.boot.kernelPackages`, so your own kernel is used automatically, and the
fix is in the derivation.

To build the module for a specific kernel family without touching a config:

```bash
nix build .#gpu-unlock-module-zen    # 7.2.15-zen1  (the 7.2 API family)
nix build .#gpu-unlock-module-lts    # pkgs.linuxPackages
nix build .#gpu-unlock-module-6_12
nix build .#gpu-unlock-module        # linuxPackages_latest
```

`nix flake check` builds all four plus the signing harness, so a kernel API
change that breaks `gpu_unlock.ko` fails the check instead of your rebuild.
`linuxPackages_7_2` is deliberately not in that list: nixpkgs removed it as end
of life, so the 7.2 family is covered by the zen kernel.

## Caveats

- The module builds against `config.boot.kernelPackages`, so it follows your
  kernel. NVIDIA 595.112.07 (your driver) is available in nixpkgs for
  `linuxPackages` (6.18.62), `linuxPackages_latest` (7.3.3), `linuxPackages_zen`
  (7.2.15-zen1) and `linuxPackages_6_12` (6.12.116); all four are built by
  `nix flake check`. Kernels outside upstream's tested range may need a patch
  from `gpu-unlock.patches`; the module fails loudly, not silently.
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

