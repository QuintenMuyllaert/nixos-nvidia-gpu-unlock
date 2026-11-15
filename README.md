# nvidia-gpu-unlock for NixOS

A NixOS module for [Zagitta/gpu-unlock](https://github.com/Zagitta/gpu-unlock),
which restores full-rate FP16/BF16/TF32 tensor-core throughput on NVIDIA GeForce
cards (20/30/40 series). The module builds `gpu_unlock.ko` against your running
kernel, extracts the firmware it needs from official NVIDIA downloads, and loads
it in the initrd before any NVIDIA driver touches the card.

It also ships a benchmark suite so you can measure the change on your own
hardware instead of trusting someone else's screenshot.

Measured on an RTX 3090: **1.695× geometric mean over 15 tensor-core probes**,
with memory bandwidth and FP32 GEMM flat to within 0.4%. The runs, the controls,
and the one control that drifted are below.

Nothing in this repo writes to `/etc/nixos`. You add the config.

## Measured result

Two runs on the same desktop (RTX 3090, GA102, driver 595.112.07, 350 W enforced
power limit), 2026-11-13, ~11 minutes apart. `stock` is the card as shipped;
`unlocked` has this module enabled.

| probe | stock | unlocked | delta |
|---|---|---|---|
| bf16 GEMM, n=4096 | 62.13 TFLOPS | 121.05 | +94.8% |
| bf16 GEMM, n=16384 | 78.05 | 130.91 | +67.7% |
| fp16 GEMM, n=4096 | 71.47 | 130.61 | +82.7% |
| fp16 GEMM, n=16384 | 75.91 | 124.69 | +64.3% |
| tf32 GEMM, n=4096 | 34.83 | 60.74 | +74.4% |
| tf32 GEMM, n=16384 | 37.38 | 62.15 | +66.3% |
| bf16 prefill (seq=2048, 32 layers) | 4629 tok/s | 7699 | +66.3% |
| fp16 prefill | 4457 tok/s | 7533 | +69.0% |
| tf32 prefill | 2300 tok/s | 3846 | +67.3% |

Headline from `gpu-compare stock unlocked`: geometric mean **1.695×** across the
15 `bf16`/`fp16`/`tf32` probes (GEMM at four sizes plus prefill).

Controls, which nvidia-gpu-unlock does not touch:

| control | delta |
|---|---|
| device memory copy, 512 MiB | +0.2% |
| FP32 GEMM, four sizes | +0.0% to +0.4% |
| FP32 prefill | −0.1% |
| INT8 GEMM, four sizes | −3.0% to +0.1% |
| INT8 prefill | +0.3% |

The sampler ran at 1 Hz through both runs. The unlocked run used *less* average
power and a *lower* average SM clock while doing 1.7× the work: 243.9 W and
1632 MHz against 256.0 W and 1717 MHz, both power-limited most of the time
(69.6% and 76.6% of samples at the 350 W limit), both peaking at 1980 MHz and
74 °C. The gain comes from the tensor path, not from clock headroom.

Two things to know about these numbers before you quote them. The stock run was
on kernel 7.3.1 and the unlocked run on 7.3.4, because `nixos-rebuild` moved the
kernel between them. And `gpu-compare` flagged one control: INT8 GEMM at n=4096
moved −3.0%, past its 3% threshold, so the tool prints its warning that the
delta is not fully attributable. The other ten controls moved by at most 0.4%.
Reproduce with the commands under [The benchmark suite](#the-benchmark-suite);
`results/` is gitignored, so the raw runs are not in this repo.

## Install

```nix
# flake.nix
inputs.nvidia-gpu-unlock = {
  url = "github:QuintenMuyllaert/nixos-nvidia-gpu-unlock";
  # or, while developing locally:
  # url = "path:../nvidia-gpu-unlock";
};

# in a host config
{ inputs, config, ... }:
{
  imports = [ inputs.nvidia-gpu-unlock.nixosModules.nvidia-gpu-unlock ];

  nvidia-gpu-unlock.enable = true;
  nvidia-gpu-unlock.targets = [ "0000:e1:00.0" ];
  nvidia-gpu-unlock.resume = true;   # keep the unlock across suspend
}
```

Then `nixos-rebuild switch` and **reboot**. The unlock has to run before the
NVIDIA driver binds the card, which means the initrd. Loading the module by hand
after boot does nothing: the driver has already initialised the card, and
nvidia-gpu-unlock refuses a card another driver has initialised.

`"all"` works on a single-GPU machine and is the default. With two cards, list
both addresses. The display card gets unlocked too, and its boot framebuffer is
removed just before that card's reset, so the screen goes blank from the reset
until `nvidia-drm` takes over.

**Why the name carries an `nvidia-` prefix.** nixpkgs already ships a
`gpu-unlock` package: `pkgs/os-specific/linux/gpu-unlock`, added 2026-10-29,
pinned to the same upstream revision this flake pins, exposed as
`linuxPackages.gpu-unlock` and not at the top level. It builds the same
`gpu_unlock.ko`, so two of them under one name is a confusion waiting to happen.
Every attribute, option and derivation here is therefore `nvidia-gpu-unlock*`.
Two names are not ours to change: the kernel module is still `gpu_unlock`,
because upstream's `Kbuild` sets `obj-m += gpu_unlock.o`, and the firmware
directory is still `lib/firmware/gpu-unlock/`, because upstream's `recipes.h`
hardcodes 16 `request_firmware()` paths under it. nixpkgs has the package but no
NixOS module for it; the initrd ordering, the signing-aware install check and
the benchmark suite are what this flake adds.

### Finding the PCI address

Run this on the machine that will run nvidia-gpu-unlock. On NixOS, `lspci` is at
`/run/current-system/sw/bin/lspci`.

```bash
lspci -Dd 10de:
```

`10de` is NVIDIA's PCI vendor id, `-D` forces the full domain prefix, so the
output starts with exactly the string `nvidia-gpu-unlock.targets` wants:

```
0000:e1:00.0 VGA compatible controller: NVIDIA Corporation GA102 [GeForce RTX 3090] (rev a1)
0000:e1:00.1 Audio device: NVIDIA Corporation GA102 High Definition Audio Controller (rev a1)
```

Take the address from the display-controller line. The `.1` function is the
HDMI/DP audio device, not a GPU. To also see device ids and PCI class, which is
the form upstream's supported-GPU table uses:

```bash
lspci -Dnn | grep -i nvidia
```

```
0000:e1:00.0 VGA compatible controller [0300]: NVIDIA Corporation GA102 [GeForce RTX 3090] [10de:2204] (rev a1)
0000:e1:00.1 Audio device [0403]: NVIDIA Corporation GA102 High Definition Audio Controller [10de:1aef] (rev a1)
```

To check which driver is bound to that slot:

```bash
sudo lspci -Dnnk -s e1:00.0
```

```
0000:e1:00.0 VGA compatible controller [0300]: NVIDIA Corporation GA102 [GeForce RTX 3090] [10de:2204] (rev a1)
	Subsystem: ZOTAC International (MCO) Ltd. Device [19da:1613]
	Kernel driver in use: nvidia
	Kernel modules: nvidiafb, nouveau, nvidia_drm, nvidia
```

### nvidia-smi prints the address in a different format

`nvidia-smi` uses an eight-digit domain and upper-case bus, which is not the
form the module wants:

```bash
nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader
# 00000000:E1:00.0

nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader | sed 's/^00000000/0000/'
# 0000:E1:00.0
```

Upper and lower case hex are both accepted by the kernel module and by this
module's option validation, so `0000:E1:00.0` works. `lspci` prints lowercase,
which sidesteps the question.

The format is `<domain>:<bus>:<device>.<function>` as `lspci -D` prints it.
`gpu-state` reports the trimmed address and `gpu-bench` records it as `pci=` in
`results/<label>/meta.env`, so you can confirm `gpumma` measured the same card
the unlock targets.

## Options

| option | default | what it does |
|---|---|---|
| `nvidia-gpu-unlock.enable` | `false` | everything is `mkIf`; disabling removes the module, firmware, service and kernel params from the system |
| `nvidia-gpu-unlock.targets` | `[ "all" ]` | PCI addresses (`lspci -D` form) or `"all"` |
| `nvidia-gpu-unlock.resume` | `true` | re-unlock after suspend-to-RAM. `false` leaves the card at half speed on resume |
| `nvidia-gpu-unlock.driverVersion` | `"610.43.03"` | the NVIDIA release upstream's firmware is derived from, independent of the driver you have installed |
| `nvidia-gpu-unlock.src` | upstream rev `7eb51bccae0a…` | bump to update; the hash is checked |
| `nvidia-gpu-unlock.patches` | `[ ]` | API-compat patches for kernels outside upstream's tested range |
| `nvidia-gpu-unlock.nvidiaKernelSource` / `nvidiaInstaller` | official NVIDIA downloads, hashed | inputs for firmware extraction |
| `nvidia-gpu-unlock.softdep` | `true` | writes `softdep nvidia pre: gpu_unlock` with `mkBefore` |
| `nvidia-gpu-unlock.initrdService` | `true` | systemd unit in the initrd, ordered before `systemd-udevd` |
| `nvidia-gpu-unlock.package` | built for `config.boot.kernelPackages` | override to use a patched module build |

The initrd unit is what makes the ordering hold. Stage 1 is systemd in current
nixpkgs (scripted stage 1 was removed in 26.11), so a unit ordered before
`systemd-udevd` puts the unlock before any driver probes the card.

`nvidia-gpu-unlock.resume` defaults to `true`, so the card is re-unlocked on resume
from suspend-to-RAM. Setting it to `false` leaves the card at half speed after
every suspend, which is the behaviour to expect if you are porting a config that
passes `gpu_unlock.resume=0` on the kernel command line.

The install-phase check in [Module signing](#module-signing-and-gpu_unlockkocer)
exists because the alternative is a failure that surfaces much later, inside the
initrd's module closure, as
`cat: extra/gpu_unlock.ko.cer: No such file or directory`.

## The benchmark suite

Five tools, all built by this flake, all runnable on a NixOS system with no CUDA
installed, because the CUDA libraries are baked into the derivation's RPATH.

| tool | what it does |
|---|---|
| `gpumma` | cuBLAS probe. Emits JSON lines for dense GEMM TFLOPS (`bf16`, `fp16`, `tf32`, `fp32`, `int8`), an LLM-prefill-shaped workload reporting `tokens_per_s`, and device memory copy bandwidth. Writes nothing to disk. |
| `gpu-state` | Reports whether the unlock is active, from the kernel command line, `/sys/module/gpu_unlock/` and `journalctl -k -b`, plus driver, power limit, clocks, temperature and pstate. Takes a label and exits non-zero when the label does not match reality, so a "stock" run cannot be recorded on an unlocked card. |
| `gpu-bench <label>` | Runs the suite into `results/<label>/`. Refuses to start if the card is busy or short on free memory. Samples power, clocks and throttle reasons at 1 Hz throughout, writing `raw.jsonl`, `sampler.csv`, `meta.env` and `summary.json`. |
| `gpu-summarize` | Reduces one run's `raw.jsonl` and `sampler.csv` into `summary.json` and a table. `gpu-bench` calls it; run it yourself to re-reduce a saved run. |
| `gpu-compare <before> <after>` | Delta table, geometric mean over the tensor-core probes, and a control check. `--md` for a markdown table, `--csv out.csv` for a spreadsheet. |

### Protocol

```bash
# 1. BEFORE: nvidia-gpu-unlock disabled, rebooted, card in stock state
gpu-bench stock

# 2. add the config, nixos-rebuild switch, reboot

# 3. AFTER: nvidia-gpu-unlock enabled
gpu-bench unlocked

# 4. the answer
gpu-compare stock unlocked
gpu-compare stock unlocked --md > report.md
gpu-compare stock unlocked --csv deltas.csv
```

Shape the workload with env vars: `GPU_BENCH_SIZES`, `GPU_BENCH_SEQ`,
`GPU_BENCH_LAYERS`, `GPU_BENCH_ITERS`, `GPU_BENCH_WARMUP`, `GPU_BENCH_MODES`,
`GPU_BENCH_GPU`, `GPU_BENCH_DIR`. Defaults are sizes `4096,8192,12288,16384`,
`seq=2048`, `layers=32`, `iters=20`, `warmup=2`. A full run takes 6–10 minutes
on a 3090.

### Why the comparison can be trusted

FP32 GEMM and memory bandwidth are in the suite as controls. nvidia-gpu-unlock does not
touch them. If they move by more than 3% between your two runs, the machine was
not in the same state (clocks, power limit, background load, thermal
throttling), and `gpu-compare` says the tensor delta is not attributable to the
unlock. That is the failure mode behind most "I measured a 40% speedup" posts,
and it caught one probe in the run quoted above.

The headline is a geometric mean over the `bf16`/`fp16`/`tf32` probes at four
GEMM sizes plus prefill, so one lucky size cannot carry the result. INT8 is
reported as a reference for the path that already runs at full rate.

An independent check, if you use llama.cpp:

```bash
llama-bench -m /path/to/model.gguf -p 2048 -n 128 -r 5   # before and after
```

## Layout

```
nix/nvidia-gpu-unlock.nix           the NixOS module (options and config, all mkIf)
nix/nvidia-gpu-unlock-module.nix    gpu_unlock.ko built against config.boot.kernelPackages
nix/nvidia-gpu-unlock-firmware.nix  firmware extracted from official NVIDIA inputs
nix/gpumma.nix                      CUDA benchmark derivation
bench/gpumma.cu                     the probe
bench/gpu-state.sh                  unlock detection and state snapshot
bench/gpu-bench.sh                  labelled run driver
bench/summarize.py                  raw.jsonl + sampler.csv -> summary.json
bench/compare.py                    before/after delta and control check
nix/check-module-install.sh         signing-aware install check, used by the build
tests/check-module-install.sh       12-case test for the above
flake.nix                           nixosModules.nvidia-gpu-unlock, packages, checks, devShell
```

`nix build .#all` builds the whole toolset; `nix run .#all` puts it on PATH.
`nix develop` gives a shell with all five tools.

## Module signing and `gpu_unlock.ko.cer`

A build that fails in `installPhase` mentioning `gpu_unlock.ko.cer`, or an initrd
build that fails later with `cat: extra/gpu_unlock.ko.cer`, comes down to module
signing. Until recently this module got it wrong.

When the kernel has `CONFIG_MODULE_SIG_ALL=y`, `modules_install` signs each
module and writes `<module>.ko.cer`. Nixpkgs replaces kbuild's signing command
with its own deterministic tool, `kmodigest`, so the certificate is reproducible.
The kmod aggregator then concatenates those certificates into `modules.cer`. In
`pkgs/os-specific/linux/kmod/aggregator.nix`, `postBuild` runs:

```sh
sed "1,$(wc -l < modules.order)d; s/\.ko.*/.ko.cer/" modules.dep \
    | xargs -d'\n' cat >> modules.cer
```

It skips the first *N* lines of `modules.dep`, where *N* is the line count of
`modules.order` (the in-tree modules) and cats `<module>.ko.cer` for every
remaining line. The remaining lines are the external modules, which here is
`gpu_unlock.ko`. So the file has to exist. This is not hypothetical: an earlier
build on the machine this README was written on failed exactly there, in
`kernel-modules.drv`:

```
kernel version is 7.3.1
cat: extra/gpu_unlock.ko.cer: No such file or directory
```

A working aggregate of the same shape has 7406 lines in `modules.order`, 7407 in
`modules.dep`, and the one extra line is `extra/gpu_unlock.ko`, the single line
the `sed` keeps and cats as `extra/gpu_unlock.ko.cer`.

Kernels with `# CONFIG_MODULE_SIG is not set` cannot produce one at all, and
requiring one there is wrong. Whether they produce one anyway depends on your
nixpkgs channel: nixpkgs overrides kbuild's signing rule with
`cmd_sign=<kmodigest> $(space) $@` in `pkgs/os-specific/linux/kernel/common-flags.nix`,
and that override is in `nixos-unstable` (26.11pre) but not in `nixos-26.05`.
Verified by building a test module against a kernel whose config has
`# CONFIG_MODULE_SIG is not set`: without the override, `modules_install` emits
`hello.ko.xz` only; with it, `hello.ko.xz` plus a 260-byte `hello.ko.cer`. So
the same kernel yields a certificate on one channel and none on the other, and
the check has to handle both.

The check reads the kernel's own
`${kernel.dev}/lib/modules/${kernel.modDirVersion}/build/.config` and branches:

- `CONFIG_MODULE_SIG_ALL=y`: module and non-empty `.cer` both required. The
  kernel signed, so a missing certificate means signing broke. Fail loudly.
- signing disabled: the kernel produced no certificate, so the check creates an
  empty one. The unsigned module loads, because the kernel does not verify
  signatures, and the aggregator's `cat` succeeds, appending zero bytes.
- kernel config unreadable: empty certificate created, reported as such.

`nix build .#nvidia-gpu-unlock-module` runs the check, so it names the reason at build
time instead of failing later inside the initrd build.

An unsigned module loads fine when the kernel does not enforce signing. If
`CONFIG_MODULE_SIG_FORCE=y` is set, or the kernel is in `lockdown` integrity
mode, the kernel refuses unsigned modules and gpu_unlock cannot load. Check
`cat /sys/kernel/security/lockdown` and `CONFIG_MODULE_SIG_FORCE` in your kernel
config before blaming the module.

`Warning: modules_install: missing 'System.map' file. Skipping depmod.` during
the build is harmless. `DEPMOD=true` means depmod is never run against the live
system, and the module closure build runs its own.

`tests/check-module-install.sh`, run by `nix flake check`, covers signed and
unsigned kernels, `.ko`/`.ko.xz`/`.ko.zst`, a missing certificate, an empty one,
a directory with only a certificate, and an unreadable kernel config. All 12
cases pass.

## Custom kernels

`nvidia-gpu-unlock.package` is computed from `config.boot.kernelPackages`, so a kernel
you set yourself is used automatically. A build against a custom `linux-7.2.6`
failed here in `installPhase`: the module compiled (`CC`, `LD`, `MODPOST`, `BTF`)
and `INSTALL`/`STRIP`/`XZ` ran, then the old `postInstall` demanded a
certificate from a kernel whose config has `# CONFIG_MODULE_SIG is not set`. That
kernel cannot sign. Nothing to change on your side; the fix is in the derivation.

To build for a specific kernel family without touching a config:

```bash
nix build .#nvidia-gpu-unlock-module-zen    # 7.2.15-zen1, the 7.2 API family
nix build .#nvidia-gpu-unlock-module-lts    # pkgs.linuxPackages
nix build .#nvidia-gpu-unlock-module-6_12
nix build .#nvidia-gpu-unlock-module        # linuxPackages_latest
```

`nix flake check` builds all four plus the signing test and reports `all checks
passed!`. A kernel API change that breaks `gpu_unlock.ko` fails the check
instead of your rebuild. `linuxPackages_7_2` is not in that list: nixpkgs removed
it as end-of-life, so the 7.2 family is covered by the zen kernel.

## Troubleshooting

**`gpumma` segfaulted on the meta line (fixed).** `cudaDeviceProp.uuid` is
`cudaUUID_t = struct CUuuid_st { char bytes[16]; }`, a 16-byte struct, not a
string. Passing it to `printf` as `%s` pushes the struct through varargs, and
`printf` reads the UUID bytes as a pointer and dereferences them as an address.
It segfaults before measuring anything. GCC says so directly: `format '%s'
expects argument of type 'char*' but argument 2 has type 'cudaUUID_t'`. The code
now formats the 16 bytes into nvidia-smi's `GPU-8-4-4-4-12` hex form and records
the PCI bus id via `cudaDeviceGetPCIBusId`, so `raw.jsonl` pairs with `meta.env`.
Old form segfaults (rc 139), new form prints the UUID (rc 0). The formatted
output is byte-identical to `nvidia-smi --query-gpu=uuid` on the test machine:
`GPU-61edbe13-701d-a3de-6632-283836b721fa`. Rebuild to pick the fix up.

**`CUDA failure ... out of memory` at `cudaSetDevice`.** Something already holds
the card, so the CUDA runtime cannot create a context. `gpu-bench` now refuses
before starting when utilisation exceeds 10% or free memory is under 4 GiB
(exit 5, cause named). Stop the job first; `nvidia-smi` shows `memory.free`. The
largest probe (`n=16384`) needs about 1 GiB per matrix.

**`gpumma --mode=meta`** prints device metadata and does no GPU work. Use it to
confirm the tool runs and sees the right card without benchmarking.

**Exit codes are deliberate.** `gpu-bench` returns 4 when the label does not
match the detected state, 5 when the card is busy or free memory is too low, 3
when `nvidia-smi` is missing, and 2 or 3 when CUDA or cuBLAS calls fail. Numbers
measured alongside another workload are not comparable, so the suite refuses to
produce them.

## Caveats

- The module follows your kernel. NVIDIA 595.112.07 is available in nixpkgs for
  `linuxPackages` (6.18.62), `linuxPackages_6_12` (6.12.116), `linuxPackages_zen`
  (7.2.15-zen1) and `linuxPackages_latest` (7.3.3), and `nix flake check` builds
  the module against all four. Kernels outside upstream's tested range may need
  a patch in `nvidia-gpu-unlock.patches`; the build fails loudly, not silently.
- Blackwell is not supported upstream. GA102 (RTX 3090) is the most-tested
  target.
- Laptops: the card must never be fully powered off, or the unlock resets
  silently.
- `nvidia-gpu-unlock.driverVersion` is upstream's pinned reference (610.43.03) and is
  independent of the driver you have installed. The unlock does not need redoing
  when the driver updates.
- Suspend-to-RAM powers the card off and resets the selectors. `resume = true`,
  the default, re-unlocks on resume through the module's suspend notifier.
  `resume = false` leaves the card at half speed.
- Upstream moves quickly and carries a large backlog of open issues and pull
  requests; API-compat patches for newer kernels land there. `nvidia-gpu-unlock.patches`
  is the escape hatch: drop a `.patch` from a pull request in without editing
  these files.

## Licences

There is no top-level `LICENSE` file in this repo yet, and `flake.nix` declares
no top-level `meta.license`. What is declared, per derivation:

| part | declared licence |
|---|---|
| `gpumma`, `gpu-summarize`, `gpu-compare` | MIT (`nix/gpumma.nix`, `flake.nix`) |
| `gpu_unlock.ko` build | GPL-2.0-only (`nix/nvidia-gpu-unlock-module.nix`) |
| extracted firmware | GPL-2.0-only plus NVIDIA's redistributable-firmware terms (`nix/nvidia-gpu-unlock-firmware.nix`) |
| `nix/nvidia-gpu-unlock.nix`, `gpu-state`, `gpu-bench`, the bench scripts | nothing declared |

`nix/nvidia-gpu-unlock-firmware.nix` installs `NVIDIA-LICENSE` and upstream's
`firmware/NOTICE.md` into `$out/share/licenses/nvidia-gpu-unlock-firmware/`.

Upstream [Zagitta/gpu-unlock](https://github.com/Zagitta/gpu-unlock) has no
top-level `LICENSE` either: GitHub reports no licence for the repository, and
its `/license` API endpoint 404s. What it does have is a per-file
`SPDX-License-Identifier: GPL-2.0-only` header on all 32 of its C, header,
Python and shell files, including `.github/ci/module.sh` and
`packaging/snapshot.sh`, plus `MODULE_LICENSE("GPL")` in `main.c` and a
`License GPL-2.0` badge in its README. It ships `licenses/GPL-2.0.txt` (the
full text), `licenses/NVIDIA-MIT.txt` and `licenses/CMP40HX-MIT.txt` (notices
for NVIDIA source and an EFI reference it audited), and `firmware/NOTICE.md`.

That per-file uniformity is the reason `nix/nvidia-gpu-unlock-module.nix` declares
`gpl2Only`: the `.ko` this flake builds *is* upstream's GPL-2.0-only code
compiled, so no other licence could apply to it.

One caveat upstream states about the firmware, worth reading before you publish a
binary cache of this flake. `firmware/NOTICE.md` says the extracted blobs come
from the NVIDIA 610.43.03 package, that the open-module licence in NVIDIA's
source archive does **not** license NVIDIA firmware, that the binary package
carries the NVIDIA Driver License Agreement (its section 1.1(d) covers
distribution on open-source kernels with unchanged binary files), and that
"personal local packaging is the initial delivery target" with "redistribution
approval is not claimed". This repo commits no blobs: the firmware is extracted
at build time from `fetchurl`-pinned official NVIDIA downloads, so a binary cache
substituting `nvidia-gpu-unlock-firmware` is a separate distribution act from a source
build.
