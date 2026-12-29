# nixos-cli-offline: minimal console installer, upstream Nix, zero network
# attempts at install time. Supports both target shapes: the flake target
# (path-pinned lock bake) and the channels target (a plain configuration.nix).
# Ported from the nixos-26.05-cli branch's flake; the flake-target bake and
# the installer script are the determinate line's newer copies (ADR 0008
# precedence rule). Offline rebuilds after the install rely on the
# offline-rebuild-deps file (ADR 0001) in this variant's example configs.
{
  nixpkgs,
  targetFlake,
  shared,
  system,
}:
let
  bake = shared.mkFlakeTargetBake {
    inherit system targetFlake;
    variantName = "nixos-cli-offline";
  };

  installerModule = shared.mkOfflineCliInstallerModule { };

  slimFlakeInstaller = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      shared.offlineNixModule
      installerModule
      shared.baseCliInstaller
      (shared.mkIsoModule {
        cfgDir = bake.flakeCfgDir;
        inherit (bake) extraStoreContents buildInputs;
      })
    ];
  };

  # Channels installer. The target is built separately, and the ISO carries it
  # with what an install needs to rebuild it for the scanned hardware.
  channelsTarget = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [ ./configs/channels/configuration.nix ];
  };
  channelsToplevel = shared.requireTargetSystem {
    inherit system;
    variantName = "nixos-cli-offline";
    targetConfig = channelsTarget;
  } channelsTarget.config.system.build.toplevel;

  slimChannelsInstaller = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      shared.offlineNixModule
      shared.offlineChannelsModule
      installerModule
      shared.baseCliInstaller
      (shared.mkIsoModule {
        cfgDir = ./configs/channels;
        extraStoreContents = [ channelsToplevel ];
        buildInputs = shared.mkHardwareChangeInputs channelsTarget;
      })
    ];
  };

  flakeInstaller = shared.withBuildGraph bake.targetToplevel slimFlakeInstaller;
  channelsInstaller = shared.withBuildGraph channelsToplevel slimChannelsInstaller;

  configs = {
    flake = flakeInstaller;
    flake-slim = slimFlakeInstaller;
    channels = channelsInstaller;
    channels-slim = slimChannelsInstaller;
  };
in
{
  inherit configs;
  isos = builtins.mapAttrs (_shape: installer: installer.config.system.build.isoImage) configs;
}
