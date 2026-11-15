{ lib
, stdenv
, pkgs
, kernel
, src
, patches ? [ ]
}:

# Out-of-tree gpu_unlock.ko built against the *running* NixOS kernel.
#
# Two NixOS-specific details that a hand-rolled `make modules` misses:
#   * NixOS kernels are signed. kbuild's `modules_install` signs the module
#     and emits gpu_unlock.ko.cer, which the kmod aggregator concatenates
#     into modules.cer. Without the .cer the module closure build fails with
#     "cat: extra/gpu_unlock.ko.cer: No such file or directory".
#   * DEPMOD=true stops depmod from touching the live /run/current-system.
stdenv.mkDerivation (finalAttrs: {
  pname = "nvidia-gpu-unlock-module";
  version = "2.0.0";

  inherit src patches;

  # fetchFromGitHub's tarball has a top-level directory; the module source is
  # one level below it.
  sourceRoot = "source/kernel/gpu_unlock";

  nativeBuildInputs = kernel.moduleBuildDependencies;

  kbuild = "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build";

  # Shared with the test harness in tests/, so the check that runs during the
  # build is the same code the harness exercises.
  checkScript = pkgs.writeShellScript "check-module-install"
    (builtins.readFile ./check-module-install.sh);

  # Equivalent to linuxPackages.kernelModuleMakeFlags, which is not a
  # top-level package, so building it from the kernel keeps this derivation
  # self-contained.
  makeFlags = kernel.commonMakeFlags ++ [
    "KBUILD_OUTPUT=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "DEPMOD=true"
    "INSTALL_MOD_STRIP=1"
    "INSTALL_MOD_DIR=extra"
  ];

  buildFlags = [ "modules" ];

  buildPhase = ''
    runHook preBuild
    make -C ${finalAttrs.kbuild} M=$PWD $makeFlags $buildFlags
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    make -C ${finalAttrs.kbuild} M=$PWD $makeFlags \
      INSTALL_MOD_PATH=${placeholder "out"} \
      modules_install
    runHook postInstall
  '';

  # The kernel installs compressed modules, so accept .ko or .ko.xz, and
  # require gpu_unlock.ko.cer: the signing certificate the kmod aggregator
  # concatenates into modules.cer. Without it the initrd module closure build
  # fails with "cat: extra/gpu_unlock.ko.cer: No such file or directory".
  postInstall = ''
    "${finalAttrs.checkScript}" \
      "$out/lib/modules/${kernel.modDirVersion}/extra" \
      "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build/.config"
  '';

  # Kernels newer than upstream's tested range can need API-compat patches;
  # nvidia-gpu-unlock.patches exists so those can be added from the config without
  # editing this file.
  meta = {
    description = "Kernel module unlocking full-rate FP16/BF16/TF32 tensor cores on NVIDIA GeForce";
    homepage = "https://github.com/Zagitta/gpu-unlock";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
  };
})
