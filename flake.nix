{
  description = "NVIDIA GeForce tensor-core unlock for NixOS, plus a before/after benchmark suite";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config = { allowUnfree = true; };
      };

      inherit (self) nixosModules;

      gpumma = pkgs.callPackage ./nix/gpumma.nix { };

      # Pinned Zagitta/gpu-unlock source, shared by the packages, the checks
      # and the NixOS module's default. Keep in sync with nvidia-gpu-unlock.src.
      moduleSrc = pkgs.fetchFromGitHub {
        owner = "Zagitta";
        repo = "gpu-unlock";
        rev = "7eb51bccae0a0b7e599e084d971170e9a1e82d0c";
        hash = "sha256-1KD/J1S1uyI5GGoTwQ1cU/sXeEKlG54exSvi6U+j73M=";
      };

      moduleFor = kernelPackages: pkgs.callPackage ./nix/nvidia-gpu-unlock-module.nix {
        kernel = kernelPackages.kernel;
        src = moduleSrc;
      };

      # Building the module for several kernel families catches kAPI breakage
      # on the kernels people actually run. linuxPackages_zen is 7.2.15-zen1,
      # so the 7.2 API family is covered; nixpkgs has removed linuxPackages_7_2
      # (end of life), so it cannot be a check input. A kernel outside nixpkgs
      # (a custom linux-7.2.6, for example) is not covered here: build the
      # module for it with `nix build` and an explicit `kernel` argument, and
      # use nvidia-gpu-unlock.patches when the build fails.
      checkKernels = [
        pkgs.linuxPackages
        pkgs.linuxPackages_6_12
        pkgs.linuxPackages_latest
        pkgs.linuxPackages_zen
      ];

      pyApp =
        name: script: description: pkgs.writeShellApplication {
          inherit name;
          runtimeInputs = [ pkgs.python3 ];
          text = ''exec ${pkgs.python3}/bin/python3 ${script} "$@"'';
          meta = {
            inherit description;
            license = pkgs.lib.licenses.mit;
            platforms = pkgs.lib.platforms.linux;
          };
        };

      gpu-state = pkgs.writeShellApplication {
        name = "gpu-state";
        runtimeInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnused
          pkgs.gnugrep
          pkgs.kmod
        ];
        text = builtins.readFile ./bench/gpu-state.sh;
      };

      gpu-summarize = pyApp "gpu-summarize" ./bench/summarize.py "Summarise one benchmark run";

      gpu-compare = pyApp "gpu-compare" ./bench/compare.py "Compare two benchmark runs";

      gpu-bench = pkgs.writeShellApplication {
        name = "gpu-bench";
        runtimeInputs = [
          gpumma
          gpu-state
          gpu-summarize
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.procps
          pkgs.kmod
        ];
        text = builtins.readFile ./bench/gpu-bench.sh;
      };

    in
    {
      nixosModules.nvidia-gpu-unlock = ./nix/nvidia-gpu-unlock.nix;

      packages.${system} = {
        inherit
          gpumma
          gpu-state
          gpu-summarize
          gpu-compare
          gpu-bench
          ;
        nvidia-gpu-unlock-module = moduleFor pkgs.linuxPackages_latest;
        # Build the module for a specific kernel family, so a kernel outside
        # the default can be tested without editing any file. In a NixOS
        # config nvidia-gpu-unlock.package is computed from config.boot.kernelPackages,
        # so your own kernel is used automatically.
        nvidia-gpu-unlock-module-lts = moduleFor pkgs.linuxPackages;
        nvidia-gpu-unlock-module-6_12 = moduleFor pkgs.linuxPackages_6_12;
        nvidia-gpu-unlock-module-zen = moduleFor pkgs.linuxPackages_zen;
        nvidia-gpu-unlock-firmware = pkgs.callPackage ./nix/nvidia-gpu-unlock-firmware.nix {
          src = moduleSrc;
          driverVersion = "610.43.03";
          nvidiaKernelSource = pkgs.fetchurl {
            url = "https://download.nvidia.com/XFree86/NVIDIA-kernel-module-source/NVIDIA-kernel-module-source-610.43.03.tar.xz";
            hash = "sha256-fhGJI8eiPtw2EU1jJzpG4+BOmvmGlaQiA+esLf6fwdw=";
          };
          nvidiaInstaller = pkgs.fetchurl {
            url = "https://download.nvidia.com/XFree86/Linux-x86_64/610.43.03/NVIDIA-Linux-x86_64-610.43.03-no-compat32.run";
            hash = "sha256-4IRFHbcwpt8p09dPZVdJxNI248lF99lLUgXoQxj+L5A=";
          };
        };
        # Everything, so `nix run .#all` gives the whole toolset.
        all = pkgs.symlinkJoin {
          name = "nvidia-gpu-unlock-toolset";
          paths = [
            gpumma
            gpu-state
            gpu-summarize
            gpu-compare
            gpu-bench
          ];
        };
      };

      checks.${system} = {
        # Runs the same check the module build runs, against synthetic kernel
        # configs, so `nix flake check` catches signing regressions.
        module-install-check = pkgs.runCommand "nvidia-gpu-unlock-module-install-check" {
          nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.gnugrep ];
        } ''
          CHECK_SCRIPT=${./nix/check-module-install.sh} bash ${./tests/check-module-install.sh}
          touch $out
        '';

        # gpu_unlock.ko built for each kernel family in checkKernels. Each build
        # runs nix/check-module-install.sh in postInstall, so the signing
        # behaviour of that kernel is asserted for real, not simulated.
      } // pkgs.lib.listToAttrs (map
        (kp: pkgs.lib.nameValuePair "nvidia-gpu-unlock-module-${kp.kernel.modDirVersion}" (moduleFor kp))
        checkKernels);

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          gpumma
          gpu-state
          gpu-summarize
          gpu-compare
          gpu-bench
        ];
      };
    };
}
