{ lib
, stdenv
, kernel
, src
, patches ? [ ]
}:

# Out-of-tree gpu_unlock.ko built against the *running* NixOS kernel.
# kernel.moduleBuildDependencies is the canonical NixOS dep set for this.
stdenv.mkDerivation (finalAttrs: {
  pname = "gpu-unlock-module";
  version = "2.0.0";

  inherit src patches;

  nativeBuildInputs = kernel.moduleBuildDependencies;

  # Upstream's own Makefile hardcodes `uname -r`; invoking Kbuild for the
  # specific NixOS kernel is the robust way to build.
  buildFlags = [ "modules" ];

  makeFlags = [
    "KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "M=$(pwd)/kernel/gpu_unlock"
  ];

  installPhase = ''
    runHook preInstall

    install -D -m644 kernel/gpu_unlock/gpu_unlock.ko \
      $out/lib/modules/${kernel.modDirVersion}/extra/gpu_unlock.ko

    runHook postInstall
  '';

  # Kernels newer than the upstream test matrix can need API-compat
  # patches; gpu-unlock.patches exists so those can be added from the
  # config without touching this file.
  meta = {
    description = "Kernel module unlocking full-rate FP16/BF16/TF32 tensor cores on NVIDIA GeForce";
    homepage = "https://github.com/Zagitta/gpu-unlock";
    license = lib.licenses.gpl20only;
    platforms = lib.platforms.linux;
  };
})
