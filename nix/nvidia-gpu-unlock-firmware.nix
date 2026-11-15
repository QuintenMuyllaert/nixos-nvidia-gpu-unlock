{ lib
, stdenv
, python3
, zstd
, src
, nvidiaKernelSource
, nvidiaInstaller
, driverVersion
}:

# Deterministic extraction of the NVIDIA boot firmware assets gpu_unlock
# needs. Both inputs are the official NVIDIA downloads, fetched by hash,
# so nothing is pulled from a third-party distro's binary mirror.
stdenv.mkDerivation (finalAttrs: {
  pname = "nvidia-gpu-unlock-firmware";
  version = "2.0.0-${driverVersion}";

  inherit src;

  nativeBuildInputs = [ python3 zstd ];

  # fetchurl keeps the NVIDIA tarball as a file here; unpack it into a
  # writable dir. The tarball wraps everything in one directory named
  # NVIDIA-kernel-module-source-<version>.
  buildPhase = ''
    runHook preBuild

    mkdir -p nvidia-src assets
    tar -xf ${nvidiaKernelSource} -C nvidia-src

    python3 firmware/extract_gsp.py ${nvidiaInstaller} assets
    python3 firmware/extract_boot_assets.py \
      nvidia-src/NVIDIA-kernel-module-source-${driverVersion} assets

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    install -d $out/lib/firmware/gpu-unlock/${driverVersion}
    cp -r assets/*.bin $out/lib/firmware/gpu-unlock/${driverVersion}/

    install -Dm644 assets/NVIDIA-LICENSE \
      $out/share/licenses/nvidia-gpu-unlock-firmware/NVIDIA-LICENSE
    install -Dm644 firmware/NOTICE.md \
      $out/share/licenses/nvidia-gpu-unlock-firmware/NOTICE.md

    runHook postInstall
  '';

  # Firmware blobs, not ELF binaries.
  dontStrip = true;
  dontPatchELF = true;

  meta = {
    description = "NVIDIA Falcon/GSP boot firmware for gpu_unlock";
    homepage = "https://github.com/Zagitta/gpu-unlock";
    # Module code is GPL-2.0; the extracted NVIDIA bytes stay under NVIDIA's
    # own redistributable-firmware terms.
    license = [
      lib.licenses.gpl2Only
      lib.licenses.unfreeRedistributableFirmware
    ];
    platforms = lib.platforms.linux;
  };
})
