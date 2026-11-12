{ lib
, cudaPackages
, stdenv
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "gpumma";
  version = "1.0.0";

  src = lib.sourceByRegex ../bench [ "gpumma\\.cu" ];

  nativeBuildInputs = [
    cudaPackages.cudatoolkit
    cudaPackages.cuda_nvcc
  ];

  # Automatic RPATH: the binary finds libcublas/libcudart at runtime.
  buildInputs = [
    cudaPackages.libcublas
    cudaPackages.cuda_cudart
  ];

  buildPhase = ''
    runHook preBuild

    # sm_86 is the RTX 3090 (GA102). fat keeps it usable on Ada/Turing too.
    nvcc -O3 -DNDEBUG -Xcompiler=-Wall,-Wextra \
      -gencode arch=compute_86,code=sm_86 \
      -gencode arch=compute_86,code=compute_86 \
      -o gpumma gpumma.cu -lcublas -lcudart

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    install -Dm755 gpumma $out/bin/gpumma

    runHook postInstall
  '';

  meta = {
    description = "cuBLAS tensor-core throughput probe (BF16/FP16/TF32/FP32/INT8)";
    homepage = "https://github.com/Zagitta/gpu-unlock";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
})
