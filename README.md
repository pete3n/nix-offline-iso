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

- main: tracks NixOS unstable
- nixos-26.11: tracks NixOS stable (26.11)
- nixos-26.05: deprecated - no longer supported

A plain clone builds unstable installers. For a stable installer, clone the
release branch:

```sh
git clone --branch nixos-26.11 https://github.com/pete3n/nix-offline-iso
```

## Installers

There are several installer variants for different use cases:

| Variant | Nix | Installer Interface | Network |
| --- | --- | --- | --- |
| nixos-cli-offline | Nixos.org | CLI + script | Completely offline |
| nixos-graphical-offline | Nixos.org | Gnome + Calamares | Completely offline |
| nixos-graphical-proxied | Nixos.org | Gnome + Calamares | Reverse-proxy |
| determinate-cli-offline | Determinate | CLI + script | Completely offline |
| determinate-cli-proxied | Determinate | CLI + script | Reverse-proxy |

The offline installation ISOs save every dependency in the ISO's Nix store, while
the proxied installation ISOs source inputs through a reverse-proxy server. The
graphical installers provide a modified Calamares installation interface, while
the CLI installers can use either the official
[Nix daemon](https://nix.dev/manual/nix/2.26/command-ref/new-cli/nix3-daemon) or
[Determinate Nix](https://determinate.systems) with some helper scripts to provide
an easier installation experience.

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

## Usage

You can build an offline ISO with:

```sh
nix build .#installer-iso-<variant>          # e.g. installer-iso-determinate-cli-offline
nix build .#installer-iso-nixos-cli-offline-channels    # channels-target shape (nixos-*-offline only)
```

Each `*-offline` ISO also has a much smaller `-slim` form, such as
`installer-iso-nixos-cli-offline-slim`. A system installed from a slim ISO can
still rebuild offline for configuration changes, such as a new user or service.
However, the slim ISOs do not provide the build dependencies of packages, so they
are not suitable if you need to patch or compile packages offline.

Per-variant usage is located in `variants/<variant>/README.md`.
To cross-build for aarch64/x86_64 specify the output arch in the build command:

```sh
nix build .#packages.aarch64-linux.installer-iso-determinate-cli-proxied
```

I evaluate the aarch64 ISOs but I have not tested installs with them. The example
targets are x86_64-linux, so an aarch64 offline ISO needs your own aarch64
target configuration.

## Offline vs. Proxy Installers

- **Offline**: the offline installer ISOs bake the target system, the
  packages that a rebuild for other hardware needs, and every flake input's
  source, with the lock repinned to store paths so the install
  (and later rebuilds for configuration edits on the installed system)
  can be performed on an air-gapped system.
  The offline variants provide an
  example target configuration under `variants/<variant>/configs/`;
  replace it with your own configuration, or build with
  `--override-input target-<variant> path:/your/flake` for example:

  ```sh
  nix build .#installer-iso-determinate-cli-offline \
  --override-input target-determinate-cli-offline path:/path/to/your/flake
  ```

  The target configuration path can be either relative or absolute.

  A target can also be a flake in a subdirectory of a larger repository,
  for example one that reaches shared modules through a relative path input
  (`path:../../lib`). Point the override at the repository with `?dir=`:

  ```sh
  nix build .#installer-iso-determinate-cli-offline \
  --override-input target-determinate-cli-offline 'path:/path/to/repo?dir=hosts/myhost'
  ```

  The ISO then carries the whole repository, and `offline-install` builds
  from that subdirectory (recorded in the baked config's `.flake-dir`, or
  given with `--flake-dir`). Relative inputs stay as they are in the lock;
  they resolve inside the copied repository. Overriding with
  `path:/path/to/repo/hosts/myhost` instead copies only that directory, and
  a relative input pointing outside it fails.

  Subdirectory targets are supported by the CLI installer (`offline-install`)
  only; the graphical installer still expects `flake.nix` at the top of the
  baked config.

- **Proxied**: the ISO bakes nothing and owns no URLs. The target configuration
  is intended to be provided at install time. This method was specifically designed
  to use a [private cache proxy](https://nixos.wiki/wiki/FAQ/Private_Cache_Proxy).
  The URL to this proxy can be configured in the installer.

  - **Environment**: The proxied ISOs support reading from a .env file in the
    project root that can pass env vars to the installer. This file currently
    supports setting the default proxy URL with:

    ```ini
    ISO_CACHE_URL=http://nix-cache.url.lan
    ```

    and re-pinning inputs in the target flake with the proxy URL:

    ```ini
    ISO_INPUT_OVERRIDES="determinate=tarball+http://my-nix-cache.lan/flakehub-api/f/pinned/DeterminateSystems/determinate/3.22.0/019fdd2b-320e-7cf1-8321-a350e90231d9/source.tar.gz?narHash=sha256-KV12%2BFdIAecrnrS97IYhDUUotvnwYMrB%2BbXirUMPOdA%3D&rev=c5a93225f633faee482cbd0670e5d6dca0edf9de&revCount=431&lastModified=1786121778"
    ```

    Each override replaces the input's lock entry, so carry its whole
    identity from your `flake.lock`: `narHash`, plus `rev`, `revCount` and
    `lastModified` (see `.env.example` for why). Overriding a top-level input
    does not reroute its own inputs; a build that must fetch nothing upstream
    needs one override per input path (`determinate/nix`, …).

    The .env file is automatically ingested by the `./tools/build-with-env.sh` script
    and passes them to the ISO build process by building with the --impure flag.

    A plain `nix build` ignores `.env` and builds with default values.

## Layout

```sh
flake.nix               # provides the installer-iso-* outputs
nix/lib.nix             # shared build library (bake logic, modules)
cli/                    # console installers (offline-install, proxied-install, proxy-setup)
calamares/              # calamares mods (overlay config files, proxy screen, injects)
variants/<variant>/     # per-variant config (iso.nix), README, example configs (offline only)
tools/                  # test harnesses to validate before building an ISO
checks/                 # entry point for CI and local checks, VM tests
```

## Testing

`checks/run` is the entry point for every check, both locally and in CI. Run it
without arguments to list the commands. GitHub runs `format`, `lint`, `eval` and
`harness` on every push. Its runners are too small for the offline ISOs, so run
`checks/run build`, `checks/run install` and `checks/run boot` locally before a
release. The last two need KVM and test each ISO in an isolated VM:

- `install` covers every ISO. It drives the graphical installers by mouse and
  keyboard. It installs the ISO, boots the result and rebuilds it. An offline
  ISO's VM reaches nothing. A proxied ISO's VM reaches only a stand-in cache
  proxy, which passes requests on to `cache.nixos.org`, logs them, and keeps its
  downloads in `~/.cache/nix-offline-iso`.
- `boot` covers the graphical ISOs. It reads the VM's screen and waits for the
  installer window, which is the Proxy screen on the proxied ISO. On the offline
  ISOs it also moves past the welcome page and searches from GNOME's overview.

Both fail if an offline ISO's live system tries to reach the internet.

Every harness in `tools/` runs quickly without building an ISO:
`test-offline-install-args.sh` (installer arg safety for disk partitioning),
`test-keep-build-inputs.sh` (what the offline installers leave on the target),
`test-offline-rebuild.sh <variant-configs>` (target config offline rebuild test),
`test-hardware-change.sh` (offline install on other hardware; copies each ISO's
store contents, so it needs time and about 20 GB in `$TMPDIR`),
`test-overlay.sh` / `test-proxy-screen.sh` (proxy URL config test),
`test-proxied-install.sh`, `test-flake-subdir.sh` (what the bake copies to
`/iso/nix-cfg` for default and `?dir=` targets), `test-vm-traffic.sh` (the VM
test's network check), `test-cache-proxy.sh` (the VM test's stand-in proxy),
`test-graphical-install.sh` (the VM test's mouse and keyboard steps),
`test-config-copy.sh` (how the graphical offline installer copies your flake).
`test-drv-identity.sh` (needs
network) dry-runs the `determinate-cli-offline-slim` build and fails if it would
compile Determinate Nix from source. Only the full ISO should do that.

The locks on `main` hold the last unstable commit that passed every local test,
so they can trail the channel. Each week, the `unstable` workflow evaluates
`main` against the newest unstable and runs the harnesses. It commits nothing.

## License

See [LICENSE](./LICENSE).
