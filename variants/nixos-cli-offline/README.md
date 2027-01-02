# NixOS Offline ISO Builder - CLI Variant

## Status

| Build                                                     | Boot                                                          | Install                                                             | Offline rebuild                                                     |
| --------------------------------------------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------- | ------------------------------------------------------------------- |
| ![build](../../checks/status/nixos-cli-offline-build.svg) | ![boot](../../checks/status/nixos-graphical-offline-boot.svg) | ![install](../../checks/status/nixos-graphical-offline-install.svg) | ![rebuild](../../checks/status/nixos-graphical-offline-rebuild.svg) |

This variant builds offline ISO images of a **minimal, console-based** NixOS
installer a customizable system configuration that can be installed with
**no network connection** by including all of its dependencies in the ISO's Nix
store.

- **channels** - a plain `configuration.nix` that tracks a NixOS channel. See:
  [Channels ISO](#channels-iso)

- **flake** - a `flake.nix` with custom inputs. See: [Flake ISO](#flake-iso)

Both installers require Nix to be installed with flakes enabled (even if you are
creating a channels installer).

## Free disk space

**NOTE**: Depending on how many packages your system uses, the ISO can be quite
large. I recommned keeping ~3× the ISO size free on the host's Nix store partition.

## Channels ISO

### Channels ISO Customization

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
  nix run nixpkgs#mkpasswd -- -m yescrypt
```

Then modify the user config with your user and password hash, groups, etc:

```nix
    users.users.bob = {
      isNormalUser = true;
      hashedPassword = "$y$j9T$KtHgbmSKcwCUiRvSKP9ga1$FcpbbdO8BH2M7y7KJfJIcTS6NoZ8kyUMYt/0bNLuEh2";
      extraGroups = [
        "wheel"
        "networkmanager"
      ];
    };
```

You will also likely want to remove the SSH config which is used for testing with
VMs:

```nix
  # TODO: Remove or change ssh configuration
  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "yes";
    settings.PasswordAuthentication = true;
  };
```

Keep the provided `hardware-configuration.nix` template. It is needed to build
the ISO closure and is overwritten by the installer's real hardware scan. The
ISO provides what common hardware needs (see [Supported hardware](#supported-hardware)).

### Channels ISO Build

Once you are satisfied with your configuration changes, you can build the ISO
from the repo root directory with:

```sh
  nix build .#installer-iso-nixos-cli-offline-channels
```

After building, a symlink to the ISO should be located in `./result/iso`

### Channels ISO Installation

When you boot the installer, it will auto-login with the nixos user
and display a getting started MOTD:

![Offline CLI installer](./assets/installer1.png)

The first step to installing NixOS is partitioning and formatting drives (assuming
you haven't done this already). The CLI installer for NixOS channels supports two
forms of of partitioning:

- Simple partitioning with the offline-install --disk flag
  (requires a UEFI system).

- Manual partitioning and configuration. For this, the installer provides some
  practical examples that can be displayed with `partition-help`.

### Channels ISO Simple Partitioning

Running `sudo offline-install --disk /dev/<disk-device>` where disk-device is
the block device you want to install NixOS on (use `lsblk` to view devices) will
create a 1 Gb EFI partition and use the remaining space for the root partition
and then launch the offline installation script. This will also run
nixos-generate-config which will write the correct UUIDs into the
hardware-configuration.nix file for the installation.

### Channels ISO Manual Partitioning

The `partition-help` shows an example of partitioning an a LUKS2 encrypted root
filesystem with swap in an LVM. Replace /dev/sdX with your device identifier.

Partition a 1 Gb EFI partition and the remainder for a LUKS container:

```sh
sudo wipefs -a /dev/sdX
sudo parted -s /dev/sdX -- mklable gpt mkpart ESP fat32 1MiB 1025MiB set 1 esp on mkpart cryptroot ext4 1025MiB 100%
```

Format the EFI filesystem as FAT32:

```sh
sudo mkfs.fat -F 32 -n boot /dev/sdX1
```

Create and open the LUKS2 container (it should prompt for a passphrase)

```sh
sudo cryptsetup luksFormat --type luks2 /dev/sdX2
sudo cryptsetup open /dev/sdX2 cryptroot
```

Create the LVM inside the container with 8Gb swap + root:

```sh
sudo pvcreate /dev/mapper/cryptroot
sudo vgcreate vg /dev/mapper/cryptroot
sudo lvcreate -L 8G -n swap vg
sudo lvcreate -l 100%FREE -n root vg
```

Format root and swap filesystems:

```sh
sudo mkfs.ext4 -L nixos /dev/vg/root
sudo mkswap -L swap /dev/vg/swap
```

Mount the root partition at /mnt and turn on the swap:

```sh
sudo mount /dev/vg/root /mnt
sudo mkdir -p /mnt/boot
sudo mount -o umask=0077 /dev/sdX1 /mnt/boot
sudo swapon /dev/vg/swap
```

The `offline-install` script runs the `nixos-generate-config` utility, which
inspects the disk layout and fills out hardware-configuration.nix for you. However,
if you have a LUKS container with a LVM layout like this example, it won't be
able to detect the LUKS container and will fail to boot.

To workaround this issue, you can edit the `/tmp/nix-cfg/configuration.nix` file.
Get the UUID of the LUKS partition with:

```sh
sudo blkid -s UUID -o value /dev/sdX2
```

Add a boot entry in `/tmp/nix-cfg/configuration.nix` with:

```nix
boot.initrd.luks.devices."cryptroot".device = "/dev/disk/by-uuid/<UUID-FROM-BLKID>";
```

The run:

```sh
sudo offline-install
```

### Channels ISO Offline Rebuild

Examining `/etc/nixos` will show the user's configuration.nix, the
hardware-configuration.nix generated by the installer, and a symlink to
offline-rebuild-deps that was copied into the nix store by the installer:

![Configuration files](./assets/configuration1.png)

This allows you to make changes (that don't add additional dependencies) to your
configuration and rebuild it offline.

To rebuild, run the command:

```sh
sudo env NIX_CONFIG='substituters =' nixos-rebuild switch
```

Passing `NIX_CONFIG='substituters ='` just allows bypassing the online NixOS cache
which would timeout otherwise.

### Channels Slim ISO

The `installer-iso-nixos-cli-offline-channels` build target builds a closure
that contains the toolchains needed to patch and recompile packages. Another ISO
target is `installer-iso-nixos-cli-offline-channels-slim`. This version still
allows rebuilding for changes to a configuration's users, services, and options
that don't add additional dependencies and don't require building with toolchains.

The slim ISO is significantly smaller, in the example configuration from above
it is 4.2Gb vs. 34Gb. To build the slim ISO run:

```sh
  nix build .#installer-iso-nixos-cli-offline-channels-slim
```

A full ISO also leaves its build inputs on the installed system. See
[What stays on the installed system](#what-stays-on-the-installed-system).

## Flake ISO

The configuration files for the flake installer ISO are in `configs/flake/`. A
basic example is provided, but it is intended to be modified with your
configuration.

The flake configuration has these limitations:

- Only one nixosConfigurations output can be written to the ISO.

- If the flake defines multiple systems, then the configuration named "nixos"
  will be used. The build stops if none has that name. A flake with only one system
  can use any name.

- The ISO only includes the system closure, so Home-manager must be used as a
  system module and not a separate output so it will be included.

### Flake ISO Customization

This example shows customizing the flake configuration with a home-manager module
and home configuration:

```nix
# flake.nix
{
  description = "Hyprland workstation that installs from an offline ISO";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager";
      # Use one nixpkgs for the system and the home, so the ISO carries one set
      # of packages.
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { nixpkgs, home-manager, ... }:
    {
      nixosConfigurations.workstation = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          ./configuration.nix
          # Home Manager must be part of the system. The ISO copies only the
          # system closure.
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
              backupFileExtension = "before-home-manager";
              users.bob = import ./home.nix;
            };
          }
        ];
      };
    };
}
```

```nix
# configuration.nix
{ lib, pkgs, ... }:

{
  imports = [ ./hardware-configuration.nix ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  networking.hostName = "workstation";
  networking.networkmanager.enable = true;

  time.timeZone = "America/New_York";
  i18n.defaultLocale = "en_US.UTF-8";

  users.users.bob = {
    isNormalUser = true;
    initialPassword = "example";
    extraGroups = [
      "wheel"
      "networkmanager"
    ];
  };

  programs.hyprland.enable = true;
  services.greetd = {
    enable = true;
    settings.default_session.command = "${lib.getExe pkgs.tuigreet} --time --remember --cmd start-hyprland";
  };

  services.pipewire = {
    enable = true;
    pulse.enable = true;
  };
  fonts.packages = [ pkgs.nerd-fonts.jetbrains-mono ];

  environment.systemPackages = with pkgs; [
    git
    vim
  ];

  # Offline-rebuild dependencies.
  environment.etc."nixos/offline-rebuild-deps".text =
    lib.concatMapStringsSep "\n" toString (
      with pkgs;
      [
        stdenv
        stdenvNoCC
        perl
        python3
        bash
        binutils
        bison
        bzip2
        gnu-config
        mypy
        texinfo
        shared-mime-info
        desktop-file-utils
        libcap-text-verifier
        (lib.getBin libxslt)
        (lib.getBin jq)
        jq.dev
        (pkgs.lndir or pkgs.xorg.lndir)
      ]
    )
    + "\n";

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # Affects only `system.build.vm`.
  # Hyprland needs a virtual GPU with OpenGL.
  virtualisation.vmVariant.virtualisation = {
    memorySize = 4096;
    cores = 4;
    qemu.options = [
      "-vga none"
      "-device virtio-vga-gl"
      "-display gtk,gl=on"
    ];
  };

  system.stateVersion = "27.05";
}
```

```nix
# home.nix
{ pkgs, ... }:

{
  home.stateVersion = "26.11";

  home.packages = with pkgs; [
    fuzzel
    htop
    wl-clipboard
  ];

  programs.bash = {
    enable = true;
    shellAliases = {
      rebuild = "sudo nixos-rebuild switch --flake /etc/nixos";
      # Skips the online caches, so Nix does not wait for them to time out.
      rebuild-offline = "sudo env NIX_CONFIG='substituters =' nixos-rebuild switch --flake /etc/nixos";
    };
  };

  programs.git = {
    enable = true;
    settings.user = {
      name = "Bob Example";
      email = "bob@example.com";
    };
  };

  programs.foot = {
    enable = true;
    settings.main.font = "JetBrainsMono Nerd Font:size=11";
  };

  programs.waybar = {
    enable = true;
    systemd.enable = true;
    settings.main = {
      layer = "top";
      modules-left = [ "hyprland/workspaces" ];
      modules-center = [ "clock" ];
      modules-right = [
        "network"
        "tray"
      ];
      clock.format = "{:%a %d %b %H:%M}";
      network = {
        format = "online";
        format-disconnected = "offline";
      };
    };
  };

  wayland.windowManager.hyprland = {
    enable = true;
    # The system already installs both packages.
    package = null;
    portalPackage = null;
    configType = "lua";
    extraConfig = builtins.readFile ./hyprland.lua;
  };
}
```

```lua
-- hyprland.lua
local mod = "SUPER"

hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 1 })

hl.config({
  input = { kb_layout = "us" },
  general = { gaps_in = 5, gaps_out = 10, border_size = 2 },
  decoration = { rounding = 6 },
})

hl.bind(mod .. " + RETURN", hl.dsp.exec_cmd("foot"))
hl.bind(mod .. " + D", hl.dsp.exec_cmd("fuzzel"))
hl.bind(mod .. " + Q", hl.dsp.window.close())
hl.bind(mod .. " + V", hl.dsp.window.float({ action = "toggle" }))
hl.bind(mod .. " + SHIFT + E", hl.dsp.exec_cmd("loginctl terminate-session $XDG_SESSION_ID"))

for number = 1, 5 do
  local workspace = tostring(number)
  hl.bind(mod .. " + " .. number, hl.dsp.focus({ workspace = workspace }))
  hl.bind(mod .. " + SHIFT + " .. number, hl.dsp.window.move({ workspace = workspace }))
end

hl.bind(mod .. " + mouse:272", hl.dsp.window.drag(), { mouse = true })
```

Add and replace the files in the `configs/flake` with your changes. Keep the
provided `hardware-configuration.nix` template. It is needed to build the ISO
closure and is overwritten by the installer's real hardware scan. The ISO provides
what common hardware needs (see [Supported hardware](#supported-hardware)).

Ensure any new files are tracked in git:

```sh
git add variants/nixos-cli-offline/configs/flake/
```

Lock the flake or update the lock with:

```sh
nix flake lock ./variants/nixos-cli-offline/configs/flake
```

```sh
nix flake update --flake ./variants/nixos-cli-offline/configs/flake
```

Also update the build flake's record of your configuration:

```sh
nix flake update target-nixos-cli-offline
```

Name the input as shown. A plain `nix flake update` also moves nixpkgs and
Determinate Nix to versions that have not been tested.

You can also point the build command at an external directory to build a flake
outside of the repo.

### Flake ISO Build

To build the flake in the default `variants/nixos-graphical-offline/configs/flake`
directory from the repo root run:

```sh
nix build .#installer-iso-nixos-cli-offline
```

To build a flake from an external directory run:

```sh
nix build .#installer-iso-nixos-cli-offline --override-input target-nixos-cli-offline path:$HOME/my-nixos-flake
```

Replacing the path with your flake's path.

The external flake needs its own complete `flake.lock`, because the ISO carries
only the inputs that it lists. Update it before you build, and again after you add
or change an input:

```sh
nix flake lock $HOME/my-nixos-flake
```

The build stops if the lock is missing or outdated for an input, because the
offline installer could not download it.

### Flake ISO Installation

When you boot the installer, it will auto-login with the nixos user
and display a getting started MOTD:

![Offline CLI installer](./assets/installer1.png)

The first step to installing NixOS is partitioning and formatting drives (assuming
you haven't done this already). The CLI installer for NixOS flakes supports three
forms of of partitioning:

- Simple partitioning with the offline-install --disk flag
  (requires a UEFI system).

- With [disko](https://github.com/nix-community/disko) declarative partitioning.

- Manual partitioning and configuration. For this, the installer provides some
  practical examples that can be displayed with `partition-help`.

### Flake ISO Simple Partitioning

Running `sudo offline-install --disk /dev/<disk-device>` where disk-device is
the block device you want to install NixOS on (use `lsblk` to view devices) will
create a 1 Gb EFI partition and use the remaining space for the root partition
and then launch the offline installation script. This will also run
nixos-generate-config which will write the correct UUIDs into the
hardware-configuration.nix file for the installation.

### Flake ISO Disko Partitioning

Disko can be used to declaratively partition the disk for the installation. As
an example configuration:

```nix
# disko.nix
  {
    disko.devices = {
      disk.main = {
        device = "/dev/vda"; # TODO: Change do your disk
        type = "disk";
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = "1G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            luks = {
              size = "100%";
              content = {
                type = "luks";
                name = "cryptroot";
                content = {
                  type = "lvm_pv";
                  vg = "vg";
                };
              };
            };
          };
        };
      };

      lvm_vg.vg = {
        type = "lvm_vg";
        lvs = {
          swap = {
            size = "8G"; # TODO: Change to desired swap size
            content.type = "swap";
          };
          root = {
            size = "100%FREE";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/";
            };
          };
        };
      };
    };
  }
```

Add disko as a flake input:

```nix
# flake.nix
  {
    description = "NixOS system with a disko disk layout";

    inputs = {
      nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

      home-manager = {
        url = "github:nix-community/home-manager";
        # Use one nixpkgs for the system and the home, so the ISO carries one set
        # of packages.
        inputs.nixpkgs.follows = "nixpkgs";
      };

      disko = {
        url = "github:nix-community/disko";
        inputs.nixpkgs.follows = "nixpkgs";
      };
    };

    outputs =
      { nixpkgs, home-manager, disko, ... }:
      {
        nixosConfigurations.nixos = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            disko.nixosModules.disko
            ./disko.nix
            ./configuration.nix
            home-manager.nixosModules.home-manager {
              home-manager = {
                useGlobalPkgs = true;
                useUserPackages = true;
                backupFileExtension = "before-home-manager";

                users.bob = import ./home.nix;
              };
            }
          ];
        };
      };
  }
```

If you are modifying the config flake in the nix-offline-iso repo, ensure that
you track any added files in git with:

```sh
git add variants/nixos-cli-offline/configs/flake/
```

And update the lock file for the config flake with:

```sh
nix flake lock variants/nixos-cli-offline/configs/flake
```

and the builder flake with:

```sh
nix flake update target-nixos-cli-offline
```

When using disko, the installer doesn't use nixos-generate-config to scan the
hardware, so you should remove the fileSystems entries from the
`hardware-configuration.nix`:

```nix
  fileSystems."/" = {
    device = "/dev/disk/by-uuid/12345678-90ab-cdef-0123-4567890abcde";
    fsType = "ext4";
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/A1B2-C345";
    fsType = "vfat";
  };
```

You will also need to list the kernel modules your machine needs. After booting
the installer you can scan the host system with:

```sh
nixos-generate-config --no-filesystems --show-hardware-config
```

And then make the changes to: `/tmp/nix-cfg/hardware-configuration.nix`
After making these changes, run `sudo offline-install` to launch the install
script.

### Flake ISO Manual Partitioning

The `partition-help` shows an example of partitioning an a LUKS2 encrypted root
filesystem with swap in an LVM. Replace /dev/sdX with your device identifier.

Partition a 1 Gb EFI partition and the remainder for a LUKS container:

```sh
sudo wipefs -a /dev/sdX
sudo parted -s /dev/sdX -- mklable gpt mkpart ESP fat32 1MiB 1025MiB set 1 esp on mkpart cryptroot ext4 1025MiB 100%
```

Format the EFI filesystem as FAT32:

```sh
sudo mkfs.fat -F 32 -n boot /dev/sdX1
```

Create and open the LUKS2 container (it should prompt for a passphrase)

```sh
sudo cryptsetup luksFormat --type luks2 /dev/sdX2
sudo cryptsetup open /dev/sdX2 cryptroot
```

Create the LVM inside the container with 8Gb swap + root:

```sh
sudo pvcreate /dev/mapper/cryptroot
sudo vgcreate vg /dev/mapper/cryptroot
sudo lvcreate -L 8G -n swap vg
sudo lvcreate -l 100%FREE -n root vg
```

Format root and swap filesystems:

```sh
sudo mkfs.ext4 -L nixos /dev/vg/root
sudo mkswap -L swap /dev/vg/swap
```

Mount the root partition at /mnt and turn on the swap:

```sh
sudo mount /dev/vg/root /mnt
sudo mkdir -p /mnt/boot
sudo mount -o umask=0077 /dev/sdX1 /mnt/boot
sudo swapon /dev/vg/swap
```

The `offline-install` script runs the `nixos-generate-config` utility, which
inspects the disk layout and fills out hardware-configuration.nix for you. However,
if you have a LUKS container with a LVM layout like this example, it won't be
able to detect the LUKS container and will fail to boot.

To workaround this issue, you can edit the `/tmp/nix-cfg/configuration.nix` file.
Get the UUID of the LUKS partition with:

```sh
sudo blkid -s UUID -o value /dev/sdX2
```

Add a boot entry in `/tmp/nix-cfg/configuration.nix` with:

```nix
boot.initrd.luks.devices."cryptroot".device = "/dev/disk/by-uuid/<UUID-FROM-BLKID>";
```

The run:

```sh
sudo offline-install
```

### Flake ISO Offline Rebuild

Examining `/etc/nixos` will show the user's flake.nix, flake.lock, configuration.nix,
and the hardware-configuration.nix generated by the installer, and a symlink to
offline-rebuild-deps that was copied into the nix store by the installer. This
allows you to make changes (that don't add additional dependencies) to your
configuration and rebuild it offline. In our example we also have a home.nix and
hyprland.lua:

![Configuration files](./assets/configuration2.png)

To rebuild, run the command:

```sh
sudo env NIX_CONFIG='substituters =' nixos-rebuild switch --flake /etc/nixos

```

Passing `NIX_CONFIG='substituters ='` just allows bypassing the online NixOS cache
which would timeout otherwise.

### Flake Slim ISO

The `installer-iso-nixos-cli-offline` build target builds a closure
that contains the toolchains needed to patch and recompile packages. Another ISO
target is `installer-iso-nixos-cli-offline-slim`. This version still
allows rebuilding for changes to a configuration's users, services, and options
that don't add additional dependencies and don't require building with toolchains.

The slim ISO is significantly smaller, in the example configuration from above
it is 3.3Gb vs. 32Gb. To build the slim ISO run:

```sh
  nix build .#installer-iso-nixos-cli-offline-slim
```

A full ISO also leaves its build inputs on the installed system. See
[What stays on the installed system](#what-stays-on-the-installed-system).

## Supported hardware

The install rebuilds the system for the hardware that it finds, with no network.
The ISO carries the packages for:

- Intel and AMD CPU microcode, and the redistributable firmware
- ext4, btrfs, xfs, f2fs and vfat filesystems, swap, LUKS and LVM
- QEMU/KVM, Hyper-V and VirtualBox guests

If your target needs other drivers, such as `broadcom_sta`, add them to its
configuration before you build the ISO. `tools/test-hardware-change.sh` rebuilds
the example targets for this hardware without an ISO or a VM.

## What stays on the installed system

The installer copies the ISO's build inputs to the target, because an offline
machine cannot fetch them later. From a full ISO this takes tens of gigabytes of
disk space. If they do not fit, the installer warns you and copies only what a
configuration change needs (about 1 GB). That system cannot compile packages.
To copy only that much, use the slim ISO.

The link `/nix/var/nix/gcroots/offline-build-inputs` protects them from garbage
collection. To free the space, delete that link and run `nix-collect-garbage`.

## Dynamic configuration

You can customize the configuration after booting the ISO into the live installer
by placing it in `/tmp/nix-cfg`. The installer will ignore the baked-in
`/iso/nix-cfg` configuration. You can edit the config, but if you add any dependencies
that aren't in the ISO store the offline install will fail.
