# NixOS Offline ISO Builder - Graphical Calamares Variant

This variant builds offline ISO images of the NixOS Calamares installer with
a customizable system configuration that can be installed with **no network
connection**, by including all of its dependencies in the ISO's Nix store.

Two install types are supported:

- **channels** - a plain `configuration.nix` (tracks a NixOS channel, no flake)
- **flake** - a `flake.nix` (installed offline; see [Flake offline support](#flake-offline-support))

Both installers require Nix to be installed with flakes enabled (even if you are
creating a channels installer).

## Channels Installer ISO Build

The configuration for this installation is located in:
  `configs/channels/configuration.nix`
Relative to this readme file.

By default the installer only configures some basic system settings, and provides
the build dependencies that the system will need to rebuild itself offline.

This can be customized to your needs by editing the configuration.nix. For example,
to install the xfce desktop environment you could add:

```nix
    services.xserver.enable = true;
    services.xserver.desktopManager.xfce.enable = true;
    services.xserver.displayManager.lightdm.enable = true;
```

At a minimum you will want to modify the user configuration from its default:
```nix
  # TODO: Change user credentials
  users.users.root.initialPassword = "test";
  users.users.tester = {
    isNormalUser = true;
    initialPassword = "test";
    extraGroups = [
      "wheel"
      "networkmanager"
    ];
  };
```

Create a password hash with:
```sh
  nix --extra-experimental-features 'nix-command flakes' run nixpkgs#mkpasswd -- -m yescrypt
```

Then modify the user config with your user and password hash, groups, etc:

```nix

    users.users.alice = {
      isNormalUser = true;
      hashedPassword = "$y$j9T$KtHgbmSKcwCUiRvSKP9ga1$FcpbbdO8BH2M7y7KJfJIcTS6NoZ8kyUMYt/0bNLuEh2";
      extraGroups = [
        "wheel"
        "networkmanager"
      ];
    };
```

  Then build as before, with no commit needed:
  nix --extra-experimental-features 'nix-command flakes' \
    build .#installer-iso-nixos-graphical-offline-channels

2. Put your system config in either `configs/channels/` or `configs/flake/`.
   Keep the provided `hardware-configuration.nix` template. It is needed to build 
   the ISO closure and is overwritten by the real hardware scan at install time. 
   The ISO carries what common hardware needs (see
   [Supported hardware](#supported-hardware)). For anything else, replace the
   template with the configuration generated on the target machine.
3. For a flake target, the installer selects the `nixosConfigurations.<name>`
   attribute automatically: it uses the sole attribute if your flake defines
   exactly one, otherwise it expects one named `nixos` (the example uses `nixos`).
4. Build:

```
# channels target
nix build .#installer-iso-nixos-graphical-offline-channels

# flake target
nix build .#installer-iso-nixos-graphical-offline
```

5. Write the ISO to disk with `dd` or equivalent tool.
6. Boot the target and run the installer. Partition the target disk in the
   Calamares installer. The disk configuration will be used. The desktop, software, 
   and user-configuration (user/password/hostname) pages are removed since the 
   provided `configuration.nix` owns those; the remaining GUI choices (locale, 
   keyboard) are also overwritten by it, so just click through them. For a **flake** 
   target the installer picks your `nixosConfigurations.<name>` automatically (the 
   sole attribute, or one named `nixos`), so there is no hostname to enter. The 
   install may appear to sit for a long time while it copies and rebuilds from the 
   store. Toggle the log to see activity.

## How it works

The installer is the stock NixOS graphical Calamares (GNOME) image, with the
`calamares-nixos-extensions` package overlayed by the (`flake.nix`).

The overlay:

1. Ships a modified `calamares/welcome-offline.conf` that drops the `internet`
   requirement check.
2. Injects a config-copy step into the installer's `nixos` module
   (`calamares/inject/config-copy.py.in`) that copies your files from
   `/tmp/nix-cfg` or `/iso/nix-cfg` into `/etc/nixos`, preserving the
   freshly generated `hardware-configuration.nix`.
3. Removes the Calamares pages whose choices your configuration overrides:
   the user-configuration page (your config owns users, passwords, and the
   hostname, see [Users and passwords](#users-and-passwords)), the
   desktop-environment selection page, and the free/unfree software page.
   Whatever these would have generated is replaced by the copied config in step 2. 
   For a flake, the target `nixosConfigurations` attribute is auto-selected 
   (sole attribute, or one named `nixos`) instead of coming from the removed 
   hostname field.
4. For a flake config, builds the system in the live installer store and
   installs the result with `nixos-install --system` (see
   [Flake offline support](#flake-offline-support)).

The installer is also configured to run nix **fully offline** during install
(`nix.settings.substituters = [ ]` and `flake-registry = ""`). Without this,
`nixos-install` reaches out to `cache.nixos.org` (binary-cache probe) and
`channels.nixos.org` (global flake registry) and fails with no network.
Because `nixos-generate-config` regenerates `hardware-configuration.nix` for 
the target machine at install time, the installed system differs slightly 
from what was pre-built, so a small rebuild must be performed. The ISO
carries the tools and packages for that rebuild, so it runs offline.

## Supported hardware

The install rebuilds the system for the hardware that it finds, with no network.
The ISO carries the packages for:

- Intel and AMD CPU microcode, and the redistributable firmware
- ext4, btrfs, xfs, f2fs and vfat filesystems, swap, LUKS and LVM
- QEMU/KVM, Hyper-V and VirtualBox guests

If your target needs other drivers, such as `broadcom_sta`, add them to its
configuration before you build the ISO. `tools/test-hardware-change.sh` rebuilds
the example targets for this hardware without an ISO or a VM.

## Full and slim ISOs

- `installer-iso-nixos-graphical-offline` also carries the compilers, sources and
  build tools behind every package in the target. You can change such a package,
  for example with an overlay or a patch, and compile it with no network, both
  during the install and later on the installed system. **Use this ISO for real
  systems.**
- `installer-iso-nixos-graphical-offline-slim` leaves those out and is much smaller.
  It installs the same system on the same hardware, but it cannot compile a
  changed package. It suits tests, and targets that you will not change.

The channels ISOs come in the same two forms (`-channels` and `-channels-slim`).

### What stays on the installed system

The installer copies the ISO's build inputs to the target, because an offline
machine cannot fetch them later. From a full ISO this takes tens of gigabytes of
disk space. If they do not fit, the installer warns you and copies only what a
configuration change needs (about 1 GB). That system cannot compile packages.
To copy only that much, use the slim ISO.

The link `/nix/var/nix/gcroots/offline-build-inputs` protects them from garbage
collection. To free the space, delete that link and run `nix-collect-garbage`.

An offline machine still cannot install software that the ISO never carried. Put
everything that you may want later into the target configuration.

## Layout

```
flake.nix                     ISO builder + overlay
calamares/
  welcome-offline.conf        replaces upstream's (internet requirement removed)
  inject/config-copy.py.in    block injected into the installer's nixos module
configs/
  channels/                   example channels target (configuration.nix)
  flake/                      example flake target (flake.nix + configuration.nix)
```

### Users and passwords

The provided `configuration.nix` sets users and their passwords. 
**Set a password in your config** ( e.g. `users.users.<name>.initialPassword`,
`hashedPassword`, or `hashedPasswordFile`), and for `root` if you want
root login). The example configs use `initialPassword = "test"` for `root` and
`tester`. You can log in as `tester` / `test`.

### Dynamic configuration

You can customize a configuration at install time by placing it in `/tmp/nix-cfg`.
The installer will ignore the baked-in `/iso/nix-cfg` configuration, so you
can edit the config after booting the live environment. Remember though, you can 
safely remove items from a configuration, but if your edits add dependencies 
that aren't in the ISO store, the offline install will fail.

## Flake offline support

Offline `nixos-install --flake` requires several workarounds (see
[nix#8953](https://github.com/NixOS/nix/issues/8953)):

1. **Evaluate offline** by pinning *every* input to a store path. At ISO-build
   time the builder bakes a *copy* of your flake with a rewritten `flake.lock`:
   for each input it reads your committed lock, fetches that input's source, and
   repoints the input's `locked` ref to the resulting `/nix/store/…` path. Your
   `flake.nix` is copied verbatim — `inputs` and `outputs` are untouched — so
   `follows` edges (e.g. an input following your `nixpkgs`) keep working. A `github`
   `original` with a `path` `locked` needs no registry and no network. This
   works for any real multi-input flake, not just a lone `nixpkgs`.

2. **Build offline** in the live install environment store, passing the finished
   path to `nixos-install --system`, which just copies the closure to the
   target. The ISO bakes exactly one config's closure: the entry named `nixos`,
   or the sole entry if there is only one (the Calamares flake install
   auto-selects the same attribute).

3. **Bake the inputs** into the closure. The ISO store carries the target
   system's built closure, the inputs of the hardware-config rebuild, and the
   source tree of every flake input.

You **must** commit a git-tracked `configs/flake/flake.lock` (generate it with
`nix flake lock ./configs/flake`); the builder reads it to learn which input
revisions to pin. An untracked lock is invisible to the flake and the build will
tell you it is missing.

**After install**, the target's `/etc/nixos/flake.nix` is unchanged. It still
carries your original `github:` input refs, but its `flake.lock` points every
input at a store path. For online rebuilds later, run `nix flake update` to
re-lock against the network.

### Free disk space

The ISO is large (20+ GB depending on the config). Keep ~3× the ISO size free
(100+ GB recommended) on the build host's Nix store partition.
