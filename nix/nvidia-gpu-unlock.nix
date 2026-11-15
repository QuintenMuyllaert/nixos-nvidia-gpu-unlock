{ config, lib, pkgs, ... }:

let
  cfg = config.nvidia-gpu-unlock;

  inherit
    (lib)
    mkBefore
    mkEnableOption
    mkIf
    mkOption
    optionals
    strings
    types
    ;

  # Official NVIDIA inputs, pinned and hashed. Nothing is pulled from a
  # third-party distro's binary mirror.
  defaultKernelSource = pkgs.fetchurl {
    url = "https://download.nvidia.com/XFree86/NVIDIA-kernel-module-source/NVIDIA-kernel-module-source-610.43.03.tar.xz";
    hash = "sha256-fhGJI8eiPtw2EU1jJzpG4+BOmvmGlaQiA+esLf6fwdw=";
  };

  defaultInstaller = pkgs.fetchurl {
    url = "https://download.nvidia.com/XFree86/Linux-x86_64/610.43.03/NVIDIA-Linux-x86_64-610.43.03-no-compat32.run";
    hash = "sha256-4IRFHbcwpt8p09dPZVdJxNI248lF99lLUgXoQxj+L5A=";
  };

  defaultSrc = pkgs.fetchFromGitHub {
    owner = "Zagitta";
    repo = "gpu-unlock";
    rev = "7eb51bccae0a0b7e599e084d971170e9a1e82d0c";
    hash = "sha256-1KD/J1S1uyI5GGoTwQ1cU/sXeEKlG54exSvi6U+j73M=";
  };

  firmware = pkgs.callPackage ./nvidia-gpu-unlock-firmware.nix {
    inherit (cfg) src driverVersion nvidiaKernelSource nvidiaInstaller;
  };

  module = pkgs.callPackage ./nvidia-gpu-unlock-module.nix {
    inherit (cfg) src patches;
    kernel = config.boot.kernelPackages.kernel;
  };

  targetsParam = "gpu_unlock.targets=${strings.concatStringsSep "," cfg.targets}";
  resumeParam = "gpu_unlock.resume=${if cfg.resume then "1" else "0"}";

  # The NVIDIA kernel module is what binds the card; if it is not in the
  # system, gpu_unlock has nothing to race against and the unlock is moot.
  hasNvidiaDriver =
    builtins.any
      (p: p ? pname && strings.hasPrefix "nvidia" p.pname)
      config.boot.extraModulePackages;

  validTarget = t: t == "all" || builtins.match "[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\\.[0-9a-fA-F]" t != null;
in
{
  options.nvidia-gpu-unlock = {

    enable = mkEnableOption ''
      full-rate FP16/BF16/TF32 tensor cores on NVIDIA GeForce (Zagitta gpu-unlock).
      The unlock runs in the initrd, before the NVIDIA driver binds the card,
      so a reboot is required for it to take effect.
    '';

    targets = mkOption {
      type = types.listOf types.str;
      default = [ "all" ];
      example = [ "0000:e1:00.0" ];
      description = ''
        Which cards to unlock, as full PCI addresses in the form lspci -D
        prints them, or the literal string "all" for every supported card.
        Passed through as the {option}`gpu_unlock.targets` kernel parameter.
        Unsupported cards (Blackwell, AMD, etc.) are logged and skipped by
        the kernel module, not by this module.
      '';
    };

    resume = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Re-unlock cards after suspend-to-RAM. Suspend powers the card off,
        which resets the speed selectors, so leaving this true is what keeps
        a desktop unlocked. Set false only for a headless machine that never
        suspends.
      '';
    };

    driverVersion = mkOption {
      type = types.str;
      default = "610.43.03";
      description = ''
        The NVIDIA release the firmware assets are extracted from. This is
        upstream's pinned reference release and is deliberately independent of
        the driver you have installed: the unlock does not need to be redone
        when the driver updates.
      '';
    };

    src = mkOption {
      type = types.package;
      default = defaultSrc;
      description = ''
        The Zagitta/gpu-unlock source tree. Bump the revision to update; the
        hash is checked, so a bump requires a new hash.
      '';
    };

    patches = mkOption {
      type = types.listOf types.path;
      default = [ ];
      example = [ (pkgs.fetchurl { url = "https://github.com/Zagitta/gpu-unlock/pull/72.patch"; hash = "sha256-..."; }) ];
      description = ''
        Extra patches applied to the source, for kernels outside upstream's
        tested range. Leave empty until a build failure proves one is needed.
      '';
    };

    nvidiaKernelSource = mkOption {
      type = types.package;
      default = defaultKernelSource;
      description = ''
        NVIDIA-kernel-module-source tarball for {option}`nvidia-gpu-unlock.driverVersion`.
      '';
    };

    nvidiaInstaller = mkOption {
      type = types.package;
      default = defaultInstaller;
      description = ''
        Official NVIDIA .run installer for {option}`nvidia-gpu-unlock.driverVersion`.
        The GSP firmware is read out of its payload, without running it.
      '';
    };

    package = mkOption {
      type = types.package;
      default = module;
      description = ''
        The gpu_unlock.ko kernel module, built for the current kernel.
        Override this to use a patched build, e.g.
        {option}`nvidia-gpu-unlock.package = pkgs.callPackage ./my-ko.nix { };`.
      '';
    };

    firmware = mkOption {
      type = types.package;
      internal = true;
      readOnly = true;
      default = firmware;
      description = "The extracted gpu_unlock firmware assets.";
    };

    initrdService = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Run gpu_unlock from a systemd unit ordered strictly before
        systemd-udevd, so the card is unlocked before any driver probes it.
        Turning this off leaves only the initrd module load order, which is
        usually enough but is not a strict guarantee.
      '';
    };

    softdep = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Add {command}`softdep nvidia pre: gpu_unlock` to modprobe config,
        using {option}`lib.mkBefore` so it wins against the
        {command}`softdep nvidia post: nvidia-uvm` line that
        {option}`hardware.nvidia` writes. kmod honours only the first
        {command}`softdep nvidia` line it reads.
      '';
    };
  };

  config = mkIf cfg.enable {

    # 1. Build the module against the kernel NixOS actually boots.
    boot.extraModulePackages = [ cfg.package ];

    # 2. Get gpu_unlock.ko and its firmware into the initrd.
    #    availableKernelModules is what pulls the out-of-tree module into
    #    the initrd closure; kernelModules is what loads it.
    boot.initrd.availableKernelModules = [ "gpu_unlock" ];
    boot.initrd.kernelModules = [ "gpu_unlock" ];

    hardware.firmware = [ cfg.firmware ];
    # extraFirmwarePaths is relative to ${config.hardware.firmware}/lib/firmware.
    boot.initrd.extraFirmwarePaths = [ "gpu-unlock" ];

    # 3. Stage-1 is systemd. Scripted stage 1 was deprecated in 26.05 (where
    #    boot.initrd.systemd.enable defaulted to true and could be set false to
    #    revert) and removed in 26.11, where using that option now errors. So a
    #    unit ordered before systemd-udevd is what guarantees the card is
    #    unlocked before any driver probes it. Do not set
    #    boot.initrd.systemd.enable here: it breaks evaluation on 26.11.
    boot.initrd.systemd.services.nvidia-gpu-unlock = mkIf cfg.initrdService {
      description = "Unlock NVIDIA GeForce tensor cores before the NVIDIA driver binds the card";
      wantedBy = [ "initrd.target" ];
      before = [ "systemd-udevd.service" "systemd-modules-load.service" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.kmod}/bin/modprobe gpu_unlock";
        RemainAfterExit = true;
      };
    };

    # 4. Stage-2 ordering: gpu_unlock before nvidia, winning the
    #    first-softdep-wins race against nvidia's own post: nvidia-uvm.
    boot.extraModprobeConfig = mkBefore (
      strings.optionalString cfg.softdep "softdep nvidia pre: gpu_unlock\n"
    );

    # 5. The module does nothing without an explicit opt-in on the command
    #    line. These params are the opt-in.
    boot.kernelParams = [ targetsParam resumeParam ];

    warnings =
      optionals (!cfg.resume) [
        "nvidia-gpu-unlock: resume = false means the card silently returns to half tensor-core speed after every suspend-to-RAM."
      ]
      ++ optionals (!hasNvidiaDriver) [
        "nvidia-gpu-unlock: the NVIDIA kernel module is not in boot.extraModulePackages, so there is no driver to unlock ahead of. Enable hardware.nvidia."
      ]
      ++ optionals (builtins.length cfg.targets > 1 && builtins.any (t: t == "all") cfg.targets) [
        "nvidia-gpu-unlock: mixing \"all\" with explicit PCI addresses is logged and ignored by the kernel module; use one or the other."
      ];

    assertions = [
      {
        assertion = builtins.all validTarget cfg.targets;
        message = "nvidia-gpu-unlock.targets must be \"all\" or full PCI addresses like 0000:e1:00.0, got ${strings.concatStringsSep ", " cfg.targets}";
      }
      {
        assertion = cfg.targets != [ ];
        message = "nvidia-gpu-unlock.targets is empty; the module would load and do nothing.";
      }
    ];

    # gpu_unlock.ko is an out-of-tree module, so the kernel has to build
    # modules at all. That is the only kernel-config requirement asserted here.
    #
    # Do NOT require MODULE_SIG_ALL at eval time. It is not present in the
    # kernel.config attrset for nixpkgs kernels (verified: linuxPackages_latest
    # returns false for it), so requiring it would block the build on kernels
    # that work fine. The signing question is decided at *build* time by
    # nix/check-module-install.sh, which reads the kernel's own build .config.
    #
    # Why the certificate matters: pkgs/os-specific/linux/kmod/aggregator.nix
    # runs, in postBuild,
    #   sed "1,$(wc -l < modules.order)d; s/\.ko.*/.ko.cer/" modules.dep \
    #       | xargs -d'\n' cat >> modules.cer
    # which skips the first N lines of modules.dep (N = the line count of
    # modules.order, i.e. the in-tree modules) and cats <module>.ko.cer for
    # every remaining line. Remaining lines are the external modules, which is
    # exactly gpu_unlock.ko. So the .cer file must exist for it. Verified: with
    # gpu_unlock.ko.cer removed, pkgs.aggregateModules fails with
    #   "cat: extra/gpu_unlock.ko.cer: No such file or directory".
    #
    # So the check requires the certificate when CONFIG_MODULE_SIG_ALL=y (the
    # kernel signed, so a missing .cer means signing broke), and creates an
    # empty one when the kernel cannot sign (CONFIG_MODULE_SIG unset), which
    # makes the aggregator's cat succeed and append zero bytes to modules.cer.
    system.requiredKernelConfig =
      mkBefore [ (config.lib.kernelConfig.isYes "MODULES") ];

    # Symlink the built module and firmware into the system path so
    # `ls /run/current-system` can confirm what is installed.
    system.systemBuilderCommands = ''
      ln -sv ${cfg.package} $out/nvidia-gpu-unlock-module
      ln -sv ${cfg.firmware} $out/nvidia-gpu-unlock-firmware
    '';
  };
}
