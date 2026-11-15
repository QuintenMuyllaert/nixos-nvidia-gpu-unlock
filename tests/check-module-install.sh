#!/usr/bin/env bash
# Test harness for nix/check-module-install.sh.
#
# Each case builds a fake modules_install output plus a fake kernel .config,
# asserts the check's exit status, and asserts what happened to
# gpu_unlock.ko.cer. The point is to cover the kernel configs NixOS ships
# (CONFIG_MODULE_SIG_ALL=y) and kernels with module signing disabled, which is
# the case that broke nvidia-gpu-unlock-module builds on kernel 7.2.6. The
# certificate must exist for pkgs.aggregateModules, which cats
# <module>.ko.cer for every external module in modules.dep, so the check
# creates an empty certificate when the kernel cannot sign.
set -uo pipefail

check=$(readlink -f "$(dirname "$(readlink -f "$0")")/../nix/check-module-install.sh")
# When run from a store path (nix flake check) the sibling nix/ directory is
# not present, so the caller passes the script in.
if [ -n "${CHECK_SCRIPT:-}" ]; then
  check=$CHECK_SCRIPT
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fails=0

# $1 = case name, $2 = expected rc, $3 = dir, $4 = config,
# $5 = expected certificate state: empty | nonempty | absent
run() {
  local name=$1 want=$2 dir=$3 cfg=$4 cerwant=${5:-any} rc=0
  "$check" "$dir" "$cfg" > "$tmp/out" 2>&1 || rc=$?

  local cer="$dir/gpu_unlock.ko.cer" cerstate=absent
  if [ -f "$cer" ]; then
    if [ -s "$cer" ]; then cerstate=nonempty; else cerstate=empty; fi
  fi

  local ok=0
  if [ "$rc" -ne "$want" ]; then ok=1; fi
  if [ "$cerwant" != "any" ] && [ "$cerwant" != "$cerstate" ]; then ok=1; fi

  if [ "$ok" -eq 0 ]; then
    printf 'PASS  %-34s rc=%s  cer=%s  %s\n' "$name" "$rc" "$cerstate" "$(head -1 "$tmp/out")"
  else
    printf 'FAIL  %-34s want_rc=%s got_rc=%s want_cer=%s got_cer=%s\n' \
      "$name" "$want" "$rc" "$cerwant" "$cerstate"
    sed 's/^/        /' "$tmp/out"
    fails=$((fails + 1))
  fi
}

sig_all=$tmp/sig_all.config
cat > "$sig_all" <<'EOF'
CONFIG_MODULES=y
CONFIG_MODULE_SIG_FORMAT=y
CONFIG_MODULE_SIG=y
CONFIG_MODULE_SIG_ALL=y
CONFIG_MODULE_COMPRESS_XZ=y
EOF

no_sig=$tmp/no_sig.config
cat > "$no_sig" <<'EOF'
CONFIG_MODULES=y
# CONFIG_MODULE_SIG is not set
CONFIG_MODULE_COMPRESS_XZ=y
EOF

force_sig=$tmp/force_sig.config
cat > "$force_sig" <<'EOF'
CONFIG_MODULE_SIG=y
CONFIG_MODULE_SIG_FORCE=y
CONFIG_MODULE_SIG_ALL=y
EOF

# Case 1: NixOS-style kernel, signed module + real certificate. Untouched.
d=$tmp/signed; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
echo "cer" > $d/gpu_unlock.ko.cer
run "sig_all + ko.xz + cer" 0 "$d" "$sig_all" nonempty

# Case 2: kernel 7.2.6 reproduction. Kernel cannot sign, so modules_install
# produced no certificate. Must pass, and must create an empty certificate,
# because the aggregator cats every .cer in modules.dep.
d=$tmp/unsigned; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
run "no_sig + ko.xz, no cer (7.2.6)" 0 "$d" "$no_sig" empty

# Case 3: kernel signs, certificate missing. Must fail: signing itself broke,
# and the aggregator would fail on cat extra/gpu_unlock.ko.cer.
d=$tmp/missing_cer; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
run "sig_all + ko.xz, missing cer" 1 "$d" "$sig_all" absent

# Case 4: uncompressed module.
d=$tmp/plain; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko
echo "cer" > $d/gpu_unlock.ko.cer
run "sig_all + plain ko + cer" 0 "$d" "$sig_all" nonempty

# Case 5: zstd-compressed module (CONFIG_MODULE_COMPRESS_ZSTD).
d=$tmp/zst; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.zst
echo "cer" > $d/gpu_unlock.ko.cer
run "sig_all + ko.zst + cer" 0 "$d" "$sig_all" nonempty

# Case 6: nothing installed.
d=$tmp/empty; mkdir -p $d
run "no module at all" 1 "$d" "$sig_all" absent

# Case 7: empty certificate on a signing kernel. Signing produced a zero-byte
# certificate, which is not a signature, so this is a failure, not something
# to paper over.
d=$tmp/empty_cer; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
: > $d/gpu_unlock.ko.cer
run "sig_all + ko.xz + empty cer" 1 "$d" "$sig_all" empty

# Case 8: kernel config not readable. Create an empty certificate so the
# aggregator has a file, and report it.
d=$tmp/no_cfg; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
run "missing .config" 0 "$d" "$tmp/does-not-exist" empty

# Case 9: certificate present on an unsigned kernel: informational, untouched.
d=$tmp/no_sig_with_cer; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
echo "cer" > $d/gpu_unlock.ko.cer
run "no_sig + ko.xz + cer" 0 "$d" "$no_sig" nonempty

# Case 10: CONFIG_MODULE_SIG_FORCE + SIG_ALL, no certificate: fail.
d=$tmp/force_no_cer; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
run "sig_force + ko.xz, missing cer" 1 "$d" "$force_sig" absent

# Case 11: only the certificate, no module (the bug that hid behind the glob).
d=$tmp/only_cer; mkdir -p $d
echo "cer" > $d/gpu_unlock.ko.cer
run "only cer, no module" 1 "$d" "$sig_all" nonempty

# Case 12: unsigned kernel, certificate created, then re-run: idempotent.
d=$tmp/unsigned_again; mkdir -p $d
echo "ko" > $d/gpu_unlock.ko.xz
"$check" "$d" "$no_sig" > /dev/null 2>&1
run "no_sig re-run (idempotent)" 0 "$d" "$no_sig" empty

echo
if [ "$fails" -eq 0 ]; then
  echo "all 12 cases pass"
else
  echo "$fails case(s) failed"
  exit 1
fi
