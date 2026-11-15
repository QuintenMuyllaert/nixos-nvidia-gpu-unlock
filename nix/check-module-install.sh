#!/bin/sh
# Verify that kbuild's modules_install produced what this kernel can produce,
# and make the output usable by pkgs.aggregateModules.
#
# usage: check-module-install <extra-module-dir> <kernel-build-.config>
#
# pkgs/os-specific/linux/kmod/aggregator.nix builds system.modulesTree and, in
# its postBuild, runs:
#
#   sed "1,$(wc -l < modules.dep)d; s/\.ko.*/.ko.cer/" modules.dep \
#       | xargs -d'\n' cat >> modules.cer
#
# so every external module listed in modules.dep must have a
# <module>.ko.cer file. Verified: with gpu_unlock.ko.cer removed, the
# aggregator fails with
#   "cat: extra/gpu_unlock.ko.cer: No such file or directory".
#
# NixOS kernels set CONFIG_MODULE_SIG_ALL=y, so modules_install signs the
# module (nixpkgs overrides cmd_sign with kmodigest, see common-flags.nix) and
# emits a real certificate. Kernels with CONFIG_MODULE_SIG unset cannot sign:
# modules_install emits no .cer, and requiring one is a build failure that is
# our fault, not the kernel's. Such a kernel does not verify signatures, so an
# unsigned gpu_unlock.ko loads; create an empty certificate so the aggregator's
# cat finds a file and appends zero bytes to modules.cer.
#
# The module itself may be compressed (.ko, .ko.xz, .ko.zst, .ko.gz) depending
# on the kernel's module compression setting, so match those explicitly.

set -u

extra=$1
cfg=$2

cer="$extra/gpu_unlock.ko.cer"

# gpu_unlock.ko.cer shares the module's prefix, so match the known module
# extensions explicitly instead of globbing gpu_unlock.ko*.
ko=
for f in "$extra/gpu_unlock.ko" "$extra/gpu_unlock.ko.zst" \
         "$extra/gpu_unlock.ko.xz" "$extra/gpu_unlock.ko.gz"; do
  if [ -f "$f" ]; then
    ko=$f
    break
  fi
done

if [ -z "$ko" ]; then
  echo "nvidia-gpu-unlock: gpu_unlock.ko was not installed into $extra" >&2
  exit 1
fi

if [ ! -f "$cfg" ]; then
  # Cannot tell whether the kernel signs. Provide an empty certificate so the
  # aggregator finds a file, and say so.
  if [ ! -f "$cer" ]; then
    : > "$cer"
    echo "nvidia-gpu-unlock: created empty gpu_unlock.ko.cer (kernel config unreadable at $cfg)"
  else
    echo "nvidia-gpu-unlock: ok (certificate present, kernel config unreadable)"
  fi
  exit 0
fi

if grep -q '^CONFIG_MODULE_SIG_ALL=y' "$cfg"; then
  if [ ! -s "$cer" ]; then
    echo "nvidia-gpu-unlock: kernel has CONFIG_MODULE_SIG_ALL=y but gpu_unlock.ko.cer is missing." >&2
    echo "nvidia-gpu-unlock: module signing is enabled, so modules_install should have signed" >&2
    echo "nvidia-gpu-unlock: the module and produced the certificate. A missing .cer makes the" >&2
    echo "nvidia-gpu-unlock: aggregator fail on 'cat extra/gpu_unlock.ko.cer'." >&2
    exit 1
  fi
  echo "nvidia-gpu-unlock: ok (signed: $ko + gpu_unlock.ko.cer)"
  exit 0
fi

# Kernel cannot sign: no certificate is produced, and none is verified. The
# aggregator still needs the file to exist, so create an empty one.
if [ -f "$cer" ]; then
  echo "nvidia-gpu-unlock: note: .cer present although kernel config has no CONFIG_MODULE_SIG_ALL" >&2
  echo "nvidia-gpu-unlock: ok (unsigned kernel: $ko)"
  exit 0
fi
: > "$cer"
echo "nvidia-gpu-unlock: ok (unsigned kernel: $ko + empty gpu_unlock.ko.cer)"
exit 0
