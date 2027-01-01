# NixOS Offline ISO Build Tools

[![checks](https://github.com/pete3n/nix-offline-iso/actions/workflows/checks.yml/badge.svg)](https://github.com/pete3n/nix-offline-iso/actions/workflows/checks.yml)
[![unstable](https://github.com/pete3n/nix-offline-iso/actions/workflows/unstable.yml/badge.svg)](https://github.com/pete3n/nix-offline-iso/actions/workflows/unstable.yml)

This repo provides tools to build [NixOS](https://nixos.org) ISOs for offline
and proxied networks that have restricted internet access.

I created this project because I had systems that could not be connected to the
internet or could only connect through a restrictive proxy server that I wanted
to install and use NixOS on. I could not find tooling that made this process easy,
so I created my own.

## Versioning

This repo currently has three branches:

- [main](https://github.com/pete3n/nix-offline-iso/tree/main): tracks NixOS unstable
- [nixos-26.11](https://github.com/pete3n/nix-offline-iso/tree/nixos-26.11):
tracks NixOS stable (26.11)
- nixos-26.05: deprecated - no longer supported

## Status

GitHub's free runners are too small to build the offline ISOs for CI/CD workflows,
so I run all tests on my own dev systems. Currently I am only testing on x86_64-Linux.

| ISO | Build | Boot | Install | Offline rebuild |
| --- | --- | --- | --- | --- |
| nixos-cli-offline | ![build](checks/status/nixos-cli-offline-build.svg) | ![boot](checks/status/nixos-cli-offline-boot.svg) | ![install](checks/status/nixos-cli-offline-install.svg) | ![rebuild](checks/status/nixos-cli-offline-rebuild.svg) |
| nixos-cli-offline-channels | ![build](checks/status/nixos-cli-offline-channels-build.svg) | ![boot](checks/status/nixos-cli-offline-channels-boot.svg) | ![install](checks/status/nixos-cli-offline-channels-install.svg) | ![rebuild](checks/status/nixos-cli-offline-channels-rebuild.svg) |
| nixos-graphical-offline | ![build](checks/status/nixos-graphical-offline-build.svg) | ![boot](checks/status/nixos-graphical-offline-boot.svg) | ![install](checks/status/nixos-graphical-offline-install.svg) | ![rebuild](checks/status/nixos-graphical-offline-rebuild.svg) |
| nixos-graphical-offline-channels | ![build](checks/status/nixos-graphical-offline-channels-build.svg) | ![boot](checks/status/nixos-graphical-offline-channels-boot.svg) | ![install](checks/status/nixos-graphical-offline-channels-install.svg) | ![rebuild](checks/status/nixos-graphical-offline-channels-rebuild.svg) |
| nixos-graphical-proxied | ![build](checks/status/nixos-graphical-proxied-build.svg) | ![boot](checks/status/nixos-graphical-proxied-boot.svg) | ![install](checks/status/nixos-graphical-proxied-install.svg) | n/a |
| determinate-cli-offline | ![build](checks/status/determinate-cli-offline-build.svg) | ![boot](checks/status/determinate-cli-offline-boot.svg) | ![install](checks/status/determinate-cli-offline-install.svg) | ![rebuild](checks/status/determinate-cli-offline-rebuild.svg) |
| determinate-cli-proxied | ![build](checks/status/determinate-cli-proxied-build.svg) | ![boot](checks/status/determinate-cli-proxied-boot.svg) | ![install](checks/status/determinate-cli-proxied-install.svg) | n/a |

## Installers

There are several installer variants for different use cases:

| Variant | Nix | Installer Interface | Network |
| --- | --- | --- | --- |
| nixos-cli-offline | Nixos.org | CLI + script | Completely offline |
| nixos-graphical-offline | Nixos.org | Gnome + Calamares | Completely offline |
| nixos-graphical-proxied | Nixos.org | Gnome + Calamares | Reverse-proxy |
| determinate-cli-offline | Determinate | CLI + script | Completely offline |
| determinate-cli-proxied | Determinate | CLI + script | Reverse-proxy |

- The offline installation ISOs save every dependency in the ISO's Nix store.

- The proxied installation ISOs source inputs through a reverse-proxy server.

- The graphical installers provide a modified Calamares installation interface.

- The CLI installers can use either the official
[Nix daemon](https://nix.dev/manual/nix/2.26/command-ref/new-cli/nix3-daemon) or
[Determinate Nix](https://determinate.systems) with some helper scripts to provide
an easier installation experience.

## Usage

Each installer variant is individually documented:

- [nixos-cli-offline](variants/nixos-cli-offline/README.md)
- [nixos-graphical-offline](variants/nixos-graphical-offline/README.md)
- [nixos-graphical-proxied](variants/nixos-graphical-proxied/README.md)
- [determinate-cli-offline](variants/determinate-cli-offline/README.md)
- [determinate-cli-proxied](variants/determinate-cli-proxied/README.md)

Please reference the appropriate readme for the installation type you want to
perform.
