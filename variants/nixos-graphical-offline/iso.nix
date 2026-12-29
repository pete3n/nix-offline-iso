# nixos-graphical-offline: stock Calamares (GNOME) installer, upstream Nix,
# zero network attempts at install time. Supports the flake target (baked
# path-pinned lock; Calamares' nixos module is injected with config-copy.py
# to install the pre-built system) and the channels target (a plain
# configuration.nix). Ported from the nixos-26.05-graphical branch's flake; the
# flake-target bake is the determinate line's newer copy (ADR 0008).
{
  nixpkgs,
  targetFlake,
  shared,
  system,
}:
let
  calamaresOverlay = final: prev: {
    calamares-nixos-extensions = prev.calamares-nixos-extensions.overrideAttrs (old: {
      postInstall = (old.postInstall or "") + ''
        # 1. Disable the online check.
        cp ${../../calamares/welcome-offline.conf} $out/etc/calamares/modules/welcome.conf

        # 2. Drop the GeoIP lookup that Calamares makes when it starts. The
        # offline contract is zero network attempts. The stock installPhase
        # substitutes @glibcLocales@ before postInstall runs, so this file
        # needs its own substitution.
        cp ${../../calamares/locale.conf} $out/etc/calamares/modules/locale.conf
        substituteInPlace $out/etc/calamares/modules/locale.conf \
        	--replace-fail '@glibcLocales@' '${final.glibcLocales}'

        main=$out/lib/calamares/modules/nixos/main.py

        # 3. Inject the user-config copy + flake detection.
        awk 'FNR==NR { block = block $0 ORS; next }
        		 /# build nixos-install command/ && !done { printf "%s", block; done = 1 }
        		 { print }' \
        	${../../calamares/inject/config-copy.py.in} "$main" > "$main.new"
        grep -q "offline-iso: copy user-provided configuration" "$main.new" \
        	|| { echo "ERROR: config-copy anchor missing in main.py"; exit 1; }
        mv "$main.new" "$main"

        # 4. For a flake install, pass the PRE-BUILT system path via
        # --system (config-copy.py builds it in the live store first).
        sed -i 's|^\([ \t]*\)"nixos-install",|\1"nixos-install",\n\1*(["--system", offline_system_path, "--no-channel-copy"] if offline_system_path else []),|' "$main"
        grep -q -- '"--system", offline_system_path' "$main" \
        	|| { echo "ERROR: nixos-install anchor missing in main.py"; exit 1; }

        # Leave the build inputs on the target, once nixos-install succeeded.
        awk 'FNR==NR { block = block $0 ORS; next }
        		 /^    libcalamares.job.setprogress\(INSTALL_PROGRESS_END\)$/ && !done { printf "%s", block; done = 1 }
        		 { print }' \
        	${../../calamares/inject/keep-build-inputs.py.in} "$main" > "$main.new"
        grep -q "offline-iso: keep the build inputs" "$main.new" \
        	|| { echo "ERROR: INSTALL_PROGRESS_END anchor missing in main.py"; exit 1; }
        mv "$main.new" "$main"

        # 5. Strip the Calamares pages/jobs whose choices the
        # user-provided configuration overrides.
        settings=$out/etc/calamares/settings.conf
        for anchor in users packagechooser 'notesqml@unfree'; do
        	grep -qE "^[[:space:]]*-[[:space:]]*$anchor[[:space:]]*\$" "$settings" \
        		|| { echo "ERROR: expected a '$anchor' entry in settings.conf sequence"; exit 1; }
        done
        awk '
        	/^[[:space:]]*-[[:space:]]*users[[:space:]]*$/ { next }
        	/^[[:space:]]*-[[:space:]]*packagechooser[[:space:]]*$/ { next }
        	/^[[:space:]]*-[[:space:]]*notesqml@unfree[[:space:]]*$/ { next }
        	{ print }
        ' "$settings" > "$settings.new"
        # Guard: all three must now be gone from the sequence. Anything
        # left means the sequence changed upstream — fail loudly.
        for anchor in users packagechooser 'notesqml@unfree'; do
        	grep -qE "^[[:space:]]*-[[:space:]]*$anchor[[:space:]]*\$" "$settings.new" \
        		&& { echo "ERROR: '$anchor' still present in settings.conf sequence"; exit 1; }
        done
        mv "$settings.new" "$settings"
      '';
    });
  };

  zfsWarningFix = {
    boot.zfs.forceImportRoot = false;
  };

  # GNOME asks geoclue for a location at login, and geoclue looks up an online
  # service. The offline contract is zero network attempts, so never start it.
  noLocationLookup =
    { lib, ... }:
    {
      systemd.services.geoclue.enable = lib.mkForce false;
    };

  # A search in GNOME's overview starts the search providers of other programs.
  # GNOME Web's provider then downloads an ad-block list. Search only the
  # installed applications, which needs no other program.
  localSearchOnly = {
    services.desktopManager.gnome.extraGSettingsOverrides = ''
      [org.gnome.desktop.search-providers]
      disable-external=true
    '';
  };

  bake = shared.mkFlakeTargetBake {
    inherit system targetFlake;
    variantName = "nixos-graphical-offline";
  };

  slimFlakeInstaller = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      { nixpkgs.overlays = [ calamaresOverlay ]; }
      shared.offlineNixModule
      zfsWarningFix
      noLocationLookup
      localSearchOnly
      shared.baseGraphicalInstaller
      (shared.mkIsoModule {
        # Bake the path-pinned copy (not the raw target) so the installed
        # flake resolves nixpkgs from the store offline.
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
    variantName = "nixos-graphical-offline";
    targetConfig = channelsTarget;
  } channelsTarget.config.system.build.toplevel;

  slimChannelsInstaller = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      { nixpkgs.overlays = [ calamaresOverlay ]; }
      shared.offlineNixModule
      shared.offlineChannelsModule
      zfsWarningFix
      noLocationLookup
      localSearchOnly
      shared.baseGraphicalInstaller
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
