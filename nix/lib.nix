# Shared library for building all ISO variants.
# Variant specific configs are found in: variants/<variant>/iso.nix
{
  nixpkgs,
  # This repo's own source (the flake's self.outPath). The default targets
  # are relative inputs inside it; see flakeSubdir.
  builderSource ? null,
}:
rec {
  systems = [
    "x86_64-linux"
    "aarch64-linux"
  ];
  forAllSystems = nixpkgs.lib.genAttrs systems;

  # Builder prefills: the single point where builder-supplied
  # environment reaches evaluation. Under pure eval getEnv returns "", so a
  # plain `nix build` sees every prefill as null and each consumer keeps its
  # tracked default; tools/build-with-env.sh sources .env and builds with
  # --impure to make these visible. Only names read here can influence a
  # build — grep for builderPrefills to find every consumer.
  builderPrefills =
    let
      readPrefill =
        name:
        let
          value = builtins.getEnv name;
        in
        if value == "" then null else value;

      rawCacheUrl = readPrefill "ISO_CACHE_URL";
    in
    {
      # The same shape check proxy-setup applies before interpolating the
      # URL into nix.conf syntax. A bad value should kill the build here,
      # not surface as a broken prompt on a burned stick.
      cacheUrl =
        if rawCacheUrl != null && builtins.match "https?://[A-Za-z0-9.:/_-]+" rawCacheUrl == null then
          throw ''
            nix-offline-iso: ISO_CACHE_URL is not a usable Cache URL: ${rawCacheUrl}
            Expected http(s)://host[:port][/path] with no spaces or quotes.
          ''
        else
          rawCacheUrl;
    };

  baseCliInstaller = "${nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix";
  baseGraphicalInstaller = "${nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-graphical-calamares-gnome.nix";

  # Silence Determinate's telemetry/crash reporting (Sentry, IDS) in the
  # live installer, shared by both determinate products: the offline
  # contract's bar is zero network ATTEMPTS, and on the proxied contract the
  # reporting endpoints are unreachable by construction — best case noise, worst case a hang in
  # the crash path. Repo policy, deliberately NOT a Builder prefill:
  # its correct value is the same for every builder. Both settings
  # are needed: environment.variables covers login shells and the nix
  # client; determinate-nixd runs as nix-daemon.service, which reads no
  # shell profile. Runtime-only — as of Determinate 3.18 sentry-native is
  # linked into the closure regardless (a substitution concern).
  # Installer-only either way: Targets declare their own (installed == evaluated == committed).
  determinateTelemetryOff = {
    environment.variables.DETSYS_IDS_TELEMETRY = "disabled";
    systemd.services.nix-daemon.environment.DETSYS_IDS_TELEMETRY = "disabled";
  };

  # Force the installer's nix to run offline (no cache.nixos.org probe, no
  # global flake-registry fetch), and enable flakes for the flake install.
  # nix.registry is forced empty for both variants: Determinate's module
  # pins a FlakeHub `nixpkgs` registry entry and stock NixOS pins one to the
  # system nixpkgs.
  offlineNixModule =
    { lib, ... }:
    {
      nix.settings = {
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        substituters = lib.mkForce [ ];
        trusted-substituters = lib.mkForce [ ];
        # Empty string disables fetching the global flake registry.
        flake-registry = "";
      };
      nix.registry = lib.mkForce { };

      # The offline contract is zero network attempts, and the time client looks
      # up its servers from boot. This affects the live installer only: each
      # target configuration decides whether the installed system syncs time.
      services.timesyncd.enable = lib.mkForce false;
    };

  # Channels installs build from <nixpkgs>. NixOS points that name at the flake
  # registry, which offlineNixModule empties, so name the live system's channel
  # instead. The installers copy that channel to the target, where rebuilds
  # look for it. Building from the same copy keeps the first rebuild small.
  offlineChannelsModule =
    { lib, ... }:
    {
      nix.nixPath = lib.mkForce [ "nixpkgs=/nix/var/nix/profiles/per-user/root/channels/nixos" ];
    };

  # Shared ISO image module. `cfgDir` is copied to /iso/nix-cfg; the
  # installer copies it into /etc/nixos at install time.
  mkIsoModule =
    {
      cfgDir,
      extraStoreContents ? [ ],
      # What the installed system needs for offline rebuilds. The installers
      # copy it to the target.
      buildInputs ? [ ],
    }:
    (
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        storeContents = [ config.system.build.toplevel ] ++ extraStoreContents;
      in
      {
        options.offlineInstaller = {
          buildInputs = lib.mkOption {
            type = lib.types.listOf lib.types.raw;
            description = "Store paths that the installers keep on the target for offline rebuilds.";
          };
          buildGraph = lib.mkOption {
            type = lib.types.listOf lib.types.raw;
            default = [ ];
            description = "Derivations whose whole build graph the installers also keep, if the disk has room.";
          };
        };

        config = {
          offlineInstaller = { inherit buildInputs; };
          # Each of these is one store path that refers to everything it lists, so
          # the ISO carries all of that, and one garbage collector root on the
          # target protects it. The second list is for a disk with no room for the
          # first.
          environment.etc."offline-build-inputs".source =
            pkgs.closureInfo {
              rootPaths = config.offlineInstaller.buildInputs ++ config.offlineInstaller.buildGraph;
            }
            + "/store-paths";
          environment.etc."offline-rebuild-inputs".source =
            pkgs.closureInfo { rootPaths = config.offlineInstaller.buildInputs; } + "/store-paths";
          environment.systemPackages = [
            (pkgs.writeShellApplication {
              name = "offline-keep-build-inputs";
              runtimeInputs = [
                pkgs.coreutils
                pkgs.gawk
                config.nix.package
              ];
              text = builtins.readFile ../cli/keep-build-inputs.sh;
            })
          ];

          # What tools/test-hardware-change.sh needs to repeat an install's build
          # without an ISO: the configuration, and the list of baked store paths.
          system.build.installProbe = pkgs.runCommand "install-probe" { } ''
            mkdir $out
            ln -s ${cfgDir} $out/config
            cp ${pkgs.writeText "store-contents" (nixpkgs.lib.concatLines (map toString storeContents))} $out/store-contents
          '';
          isoImage = {
            inherit storeContents;
            contents = [
              {
                source = cfgDir;
                target = "/nix-cfg";
              }
            ];
            # nixpkgs asks mksquashfs for 1 MiB blocks. Small files share blocks,
            # and the kernel keeps only three of those unpacked, so parallel
            # copies unpack the same blocks many times. Installs took two to three
            # times as long. mksquashfs obeys the last -b it receives.
            squashfsCompression = "gzip -Xcompression-level 1 -b 131072";
          };
        };
      }
    );

  # The console offline installer environment, shared by the CLI offline
  # products (nixos-cli-offline, determinate-cli-offline).
  mkOfflineCliInstallerModule =
    {
      extraPackages ? (_pkgs: [ ]),
    }:
    (
      { pkgs, lib, ... }:
      let
        # The CLI installer: the offline-install script + a login hint.
        offlineInstaller = pkgs.writeShellApplication {
          name = "offline-install";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.util-linux
            pkgs.parted
            pkgs.dosfstools
            pkgs.e2fsprogs
            pkgs.nixos-install-tools
            pkgs.nix
          ];
          text = builtins.readFile ../cli/offline-install.sh;
        };

        # A console cheat-sheet of manual partitioning commands (encrypted
        # root + swap). Shipped on the ISO so it is readable offline at the
        # install prompt.
        partitionHelp = pkgs.writeShellApplication {
          name = "partition-help";
          runtimeInputs = [ pkgs.coreutils ];
          text = "cat ${../cli/partition-help.txt}";
        };
      in
      {
        environment.systemPackages = [
          offlineInstaller
          partitionHelp
          pkgs.cryptsetup
          pkgs.lvm2
          pkgs.tmux
        ]
        ++ extraPackages pkgs;

        boot.zfs.forceImportRoot = false;
        networking.wireless.enable = lib.mkForce false;
        networking.networkmanager.enable = true;

        # Seed a writable copy of the baked config into /tmp/nix-cfg at boot.
        systemd.services.seed-nix-cfg = {
          description = "Seed an editable config copy into /tmp/nix-cfg";
          wantedBy = [ "multi-user.target" ];
          path = [ pkgs.coreutils ];
          unitConfig = {
            RequiresMountsFor = "/iso";
            ConditionPathExists = [
              "/iso/nix-cfg"
              "!/tmp/nix-cfg"
            ];
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            cp -rT /iso/nix-cfg /tmp/nix-cfg
            chmod -R u+w /tmp/nix-cfg
          '';
        };

        # Shown at the console login of the live installer.
        users.motd = lib.mkForce ''
          	NixOS offline installer

          	Keyboard not US-QWERTY? Change the console layout, e.g. loadkeys dvorak
          	(back to QWERTY: loadkeys us  |  list layouts: localectl list-keymaps)

          	1. Partition and mount your target at /mnt
          		- For help with partitioning commands run: partition-help
          		- Let the installer auto-partition a basic Linux layout
          		 (EFI and root, no swap) with: sudo offline-install --disk /dev/sdX
          		- If disko has been configured, just run: sudo offline-install --host <name>

          	2. Edit /tmp/nix-cfg/configuration.nix if needed (e.g. for LUKS device)

          	3. Run: sudo offline-install

          	The target host configuration is located at: /tmp/nix-cfg
        '';

        # Allow SSH in to run offline-install. The stock installer
        # enables sshd but leaves root key-only with no password; set one here.
        # These credentials are for the throwaway installer environment only.
        services.openssh.enable = true;
        services.openssh.settings.PermitRootLogin = lib.mkForce "yes";
        # `password` (not initialPassword) so it applies regardless of the
        # installer's users.mutableUsers setting. Installer-only, plaintext.
        users.users.root.initialHashedPassword = lib.mkForce null;
        users.users.root.password = "nixos";
        # users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAA... you@host" ];
      }
    );

  # Returns `value` only when the target runs on the installer's architecture.
  # The example targets are x86_64-linux whatever the ISO is built for, so an
  # aarch64 ISO would otherwise carry a system its machine cannot boot.
  requireTargetSystem =
    {
      variantName,
      system,
      targetConfig,
    }:
    value:
    let
      targetSystem = targetConfig.pkgs.stdenv.hostPlatform.system;
    in
    if targetSystem == system then
      value
    else
      throw ''
        nix-offline-iso (${variantName}): target architecture mismatch.
        The installer is ${system} but the target configuration is
        ${targetSystem}. Supply a ${system} target configuration.
      '';

  # Turns on what the installer's hardware scan can turn on, and what the
  # documented manual partitioning needs. The scan runs on a machine that the
  # builder has never seen, so the ISO must carry the packages for all of it.
  anyHardwareModule =
    {
      lib,
      pkgs,
      modulesPath,
      ...
    }:
    let
      isX86 = pkgs.stdenv.hostPlatform.isx86_64;
      filesystems = [
        "btrfs"
        "ext4"
        "f2fs"
        "vfat"
        "xfs"
      ];
    in
    {
      imports = [
        (modulesPath + "/installer/scan/not-detected.nix")
        (modulesPath + "/profiles/qemu-guest.nix")
      ];
      hardware.cpu.amd.updateMicrocode = lib.mkIf isX86 (lib.mkForce true);
      hardware.cpu.intel.updateMicrocode = lib.mkIf isX86 (lib.mkForce true);
      virtualisation.hypervGuest.enable = lib.mkForce true;
      virtualisation.virtualbox.guest.enable = lib.mkIf isX86 (lib.mkForce true);
      boot.supportedFilesystems = filesystems;
      boot.initrd.supportedFilesystems = filesystems;
      boot.initrd.luks.devices.offline-iso-any-hardware.device = "/dev/disk/by-uuid/any";
    };

  # Everything an offline install needs to rebuild the target after the hardware
  # scan replaces hardware-configuration.nix. A scan can add the packages that
  # anyHardwareModule turns on. Beyond those, it only repeats the steps that
  # assemble the system, so the ISO carries the inputs of those steps. The
  # target's build graph (see withBuildGraph) lacks the packages that a scan adds.
  mkHardwareChangeInputs =
    targetConfig:
    let
      anyHardware = targetConfig.extendModules { modules = [ anyHardwareModule ]; };
      assemblySteps =
        target:
        let
          inherit (target.config.system) build;
        in
        [
          build.toplevel
          build.etc
          build.modulesClosure
          target.config.system.path
          # The initrd drops its references, and its inputDerivation would too,
          # so Nix would not see that it needs them.
          (build.initialRamdisk.overrideAttrs { unsafeDiscardReferences = { }; })
        ]
        # A channels install evaluates the manual a little differently.
        ++ nixpkgs.lib.optionals (build ? manual) [
          build.manual.optionsJSON
          build.manual.manualHTML
          build.manual.nixos-configuration-reference-manpage
        ];
    in
    [ anyHardware.config.system.build.toplevel ]
    ++ map (step: step.inputDerivation) (assemblySteps targetConfig ++ assemblySteps anyHardware)
    # The udev and D-Bus steps have no attribute of their own, so name the tools
    # that only they use. tools/test-hardware-change.sh finds a missing one.
    ++ [
      targetConfig.pkgs.mdadm
      targetConfig.pkgs.findXMLCatalogs
    ];

  # Adds the target's whole build graph to an installer's ISO: every compiler,
  # source archive and build-time output. An operator can then change a package
  # and compile it with no network, during the install and on the installed
  # system. It adds many gigabytes to both, so each variant also offers a slim
  # ISO without it, for quick tests.
  # Nix bakes all of the graph or none: one output that no cache publishes and
  # that cannot be rebuilt makes the ISO unbuildable. No cache publishes
  # Determinate Nix's debug symbols, so a Determinate target compiles Determinate
  # Nix, whose sources the builder must be able to fetch from GitHub.
  withBuildGraph =
    targetToplevel: slimInstaller:
    slimInstaller.extendModules {
      modules = [ { offlineInstaller.buildGraph = [ targetToplevel.drvPath ]; } ];
    };

  # The flake-target bake: everything an offline flake install needs in the
  # ISO store, derived from the target flake input (so a production build
  # can point it at a private flake with:
  # `--override-input target-<product> path:/your/flake`. This reads the lock
  # from the input's own source, not a hardcoded repo path.
  mkFlakeTargetBake =
    {
      system,
      targetFlake,
      variantName,
    }:
    let
      pkgs = nixpkgs.legacyPackages.${system};

      # Pick which nixosConfiguration's closure to bake. At install time the
      # script selects a config by hostname (--host), but the ISO must bake
      # exactly one config's closure so the offline build finds its store
      # paths.
      targetConfigs = targetFlake.nixosConfigurations;
      targetNames = builtins.attrNames targetConfigs;
      targetConfig =
        targetConfigs.nixos or (
          if builtins.length targetNames == 1 then
            targetConfigs.${builtins.head targetNames}
          else
            throw ''
              nix-offline-iso (${variantName}): the target flake exposes multiple
              nixosConfigurations (${builtins.concatStringsSep ", " targetNames})
              and none named "nixos". The ISO bakes exactly one config's closure,
              so name your install target "nixos" or expose a single
              configuration.
            ''
        );

      targetToplevel = requireTargetSystem {
        inherit variantName system targetConfig;
      } targetConfig.config.system.build.toplevel;

      # If the target declares a disko layout, bake its partition/format/mount
      # script (and its runtime closure) into the ISO store so offline-install
      # can partition the disk fully offline. `system.build.diskoScript` only
      # exists when the disko module is imported, so guard on its presence and
      # contribute nothing for a plain (non-disko) target.
      diskoStoreContents =
        if targetConfig.config.system.build ? diskoScript then
          [ targetConfig.config.system.build.diskoScript ]
        else
          [ ];

      # A target can be a flake in a subdirectory of its source tree
      # (`--override-input target-<product> 'path:/repo?dir=hosts/foo'`),
      # typically so it can reach sibling directories through relative path
      # inputs (`path:../../lib`). Its outPath is then <source>/<subdir>, and
      # the ISO must carry the whole source tree, or those inputs are out of
      # reach at install time. "" for a flake at the root of its source.
      # A default target (path:./variants/<v>/configs/flake) is a relative
      # input, so Nix reports this repo as its source too. It has no relative
      # inputs of its own, so it is self-contained: bake just the flake, not
      # the whole builder. A target in this repo that does have relative
      # inputs still needs the tree.
      sourceRoot = targetFlake.sourceInfo.outPath or targetFlake.outPath;
      hasRelativeInputs = builtins.any isRelativePath (builtins.attrValues rawLock.nodes);
      flakeSubdir =
        let
          root = toString sourceRoot;
          flakePath = toString targetFlake.outPath;
        in
        if flakePath == root || (root == toString builderSource && !hasRelativeInputs) then
          ""
        else
          builtins.substring (builtins.stringLength root + 1) (-1) flakePath;

      # The target flake must ship a committed lock. Read from the input's
      # source, so --override-input targets bring their own.
      targetLockPath = "${targetFlake}/flake.lock";
      committedLock =
        if builtins.pathExists targetLockPath then
          builtins.fromJSON (builtins.readFile targetLockPath)
        else
          throw ''
            nix-offline-iso (${variantName}): the target flake carries no
            flake.lock. The flake target must ship a committed, git-tracked
            lock so its inputs can be pinned into the ISO for offline install.
            Generate it with:
              nix flake lock <your-target-flake> && git add flake.lock
          '';

      # Nix completes an outdated lock in memory, so the ISO would still build.
      # The ISO carries the committed lock, though, and the installer would then
      # try to download the inputs that it lacks, after it erased the disk.
      lockedInputs = committedLock.nodes.${committedLock.root}.inputs or { };
      isOutdated =
        name: input:
        let
          nodeName = lockedInputs.${name} or null;
          node = committedLock.nodes.${nodeName};
        in
        nodeName == null
        # A list names an input that follows another one, which has its own entry.
        || (
          builtins.isString nodeName
          && !isRelativePath node
          && node ? locked.narHash
          && input ? narHash
          && node.locked.narHash != input.narHash
        );
      outdatedInputs = builtins.attrNames (nixpkgs.lib.filterAttrs isOutdated targetFlake.inputs);
      rawLock =
        if outdatedInputs == [ ] then
          committedLock
        else
          throw ''
            nix-offline-iso (${variantName}): the target flake's flake.lock is
            missing or outdated for: ${builtins.concatStringsSep ", " outdatedInputs}
            The offline installer would try to download these inputs and fail.
            Run `nix flake lock` in the target flake's directory, then build
            again. If the target is this repository's configs/flake, also run
            `nix flake update target-${variantName}` at the top of the repository.
          '';

      # Fetch each input's source (online, at ISO-build time) and repin its
      # `locked` ref to that store path. `lastModified` is stripped from the
      # fetch args (it is an output of fetchTree, not an accepted input) but
      # kept in the rewritten node.
      # A relative path input (`path:../../lib`) locks as a path relative to
      # its parent flake, not as a store path, and resolves inside the source
      # tree, which the ISO carries whole (see flakeSubdir). There is nothing
      # to fetch or repin, so it is kept exactly as locked.
      isRelativePath =
        node: (node.locked.type or "") == "path" && !(nixpkgs.lib.hasPrefix "/" (node.locked.path or "/"));

      pinNode =
        _name: node:
        if node ? locked && !isRelativePath node then
          let
            fetched = fetchTree (removeAttrs node.locked [ "lastModified" ]);
          in
          {
            value = node // {
              locked = {
                type = "path";
                path = fetched.outPath;
                inherit (fetched) narHash;
              }
              // (if node.locked ? lastModified then { inherit (node.locked) lastModified; } else { })
              # Carry rev/revCount through the repin (path refs accept them).
              // (if node.locked ? rev then { inherit (node.locked) rev; } else { })
              // (if node.locked ? revCount then { inherit (node.locked) revCount; } else { });
            };
            source = fetched.outPath;
          }
        else
          {
            value = node;
            source = null;
          };

      pinned = builtins.mapAttrs pinNode rawLock.nodes;
      offlineLock = builtins.toJSON (
        rawLock // { nodes = builtins.mapAttrs (_name: entry: entry.value) pinned; }
      );
      # Every input source, to seed into the ISO store for the offline build.
      inputSources = builtins.filter (path: path != null) (
        map (entry: entry.source) (builtins.attrValues pinned)
      );

      # A default target's outPath points into this whole repo. Copying just the
      # flake into its own store path keeps unrelated edits, such as to a README,
      # from changing the ISO.
      flakeOnly = builtins.path {
        name = "target-flake";
        path = targetFlake.outPath;
      };

      # The config the ISO carries to /iso/nix-cfg: the target's whole
      # source tree when it lives in a subdirectory (with that subdirectory
      # named in .flake-dir for offline-install), else just the flake.
      flakeCfgDir = pkgs.runCommand "offline-flake-cfg" { } (
        if flakeSubdir == "" then
          ''
            cp -r ${flakeOnly} $out
            chmod -R u+w $out
            cp ${pkgs.writeText "flake.lock" offlineLock} $out/flake.lock
            # Keep it writable in case nix ever wants to touch it on the target.
            chmod u+w $out/flake.lock
          ''
        else
          ''
            cp -r ${sourceRoot} $out
            chmod -R u+w $out
            cp ${pkgs.writeText "flake.lock" offlineLock} $out/${flakeSubdir}/flake.lock
            chmod u+w $out/${flakeSubdir}/flake.lock
            printf '%s\n' ${nixpkgs.lib.escapeShellArg flakeSubdir} > $out/.flake-dir
          ''
      );
    in
    {
      inherit flakeCfgDir targetToplevel;
      extraStoreContents = [
        # Built target system (runtime closure).
        targetToplevel
      ]
      ++ diskoStoreContents;
      # Every flake input's source, so the baked path-pinned lock resolves
      # entirely from the store offline, plus the inputs of a rebuild.
      buildInputs = inputSources ++ mkHardwareChangeInputs targetConfig;
    };
}
