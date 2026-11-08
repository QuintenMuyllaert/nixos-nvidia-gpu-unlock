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
      nixosModules.gpu-unlock = ./nix/gpu-unlock.nix;

      packages.${system} = {
        inherit
          gpumma
          gpu-state
          gpu-summarize
          gpu-compare
          gpu-bench
          ;
        gpu-unlock-module = pkgs.callPackage ./nix/gpu-unlock-module.nix {
          kernel = pkgs.linuxPackages_latest.kernel;
          src = pkgs.fetchFromGitHub {
            owner = "Zagitta";
            repo = "gpu-unlock";
            rev = "7eb51bccae0a0b7e599e084d971170e9a1e82d0c";
            hash = "sha256-0wzgld7ykqibqlg9w6x589w1gyskbh6w24va30wj5fxmahkzz86l";
          };
        };
        gpu-unlock-firmware = pkgs.callPackage ./nix/gpu-unlock-firmware.nix {
          src = pkgs.fetchFromGitHub {
            owner = "Zagitta";
            repo = "gpu-unlock";
            rev = "7eb51bccae0a0b7e599e084d971170e9a1e82d0c";
            hash = "sha256-0wzgld7ykqibqlg9w6x589w1gyskbh6w24va30wj5fxmahkzz86l";
          };
          driverVersion = "610.43.03";
          nvidiaKernelSource = pkgs.fetchurl {
            url = "https://download.nvidia.com/XFree86/NVIDIA-kernel-module-source/NVIDIA-kernel-module-source-610.43.03.tar.xz";
            hash = "sha256-053z396ak39v6zhdxnjbas8brpqy87ndyp59c03079wjpdcl3233";
          };
          nvidiaInstaller = pkgs.fetchurl {
            url = "https://download.nvidia.com/XFree86/Linux-x86_64/610.43.03/NVIDIA-Linux-x86_64-610.43.03-no-compat32.run";
            hash = "sha256-141gzqc47s05a95xkxs5r7ikdln495bnakypsclxz9ihnwflb170";
          };
        };
        # Everything, so `nix run .#all` gives the whole toolset.
        all = pkgs.symlinkJoin {
          name = "gpu-unlock-toolset";
          paths = [
            gpumma
            gpu-state
            gpu-summarize
            gpu-compare
            gpu-bench
          ];
        };
      };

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
