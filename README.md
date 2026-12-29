# nix-offline-iso

[![checks](https://github.com/pete3n/nix-offline-iso/actions/workflows/checks.yml/badge.svg)](https://github.com/pete3n/nix-offline-iso/actions/workflows/checks.yml)
[![unstable](https://github.com/pete3n/nix-offline-iso/actions/workflows/unstable.yml/badge.svg)](https://github.com/pete3n/nix-offline-iso/actions/workflows/unstable.yml)

This repo provides [NixOS](https://nixos.org) ISO builders for offline and proxied networks.
The offline installation ISOs save every dependency in the ISO's store, and 
proxied installs source flake inputs through a reverse-proxy / Nix binary cache 
server. Each installer variant comes with a NixOS community version and a
[Determinate Nix](https://determinate.systems) version.

## Installers


| Variant | Nix | Installer Interface | Network |
|---|---|---|---|
| nixos-cli-offline | Nixos.org | CLI + script | Completely offline |
| nixos-graphical-offline | Nixos.org | Gnome + Calamares | Completely offline |
| nixos-graphical-proxied | Nixos.org | Gnome + Calamares | Reverse-proxy |
| determinate-cli-offline | Determinate | CLI + script | Completely offline |
| determinate-cli-proxied | Determinate | CLI + script | Reverse-proxy |

## Status

The `checks` badge above shows GitHub's checks: style, evaluation of every ISO,
and the logic harnesses. GitHub's runners are too small to build the offline
ISOs, so the table shows x86_64 results that `checks/run build`,
`checks/run boot` and `checks/run install` record on a maintainer's machine. A
result turns **stale** when the ISO's sources change after the test. The files in `checks/status/`
give each result's date and nixpkgs commit.

| ISO | Build | Boot | Install | Offline rebuild |
|---|---|---|---|---|
| nixos-cli-offline | ![build](checks/status/nixos-cli-offline-build.svg) | ![boot](checks/status/nixos-cli-offline-boot.svg) | ![install](checks/status/nixos-cli-offline-install.svg) | ![rebuild](checks/status/nixos-cli-offline-rebuild.svg) |
| nixos-cli-offline-channels | ![build](checks/status/nixos-cli-offline-channels-build.svg) | ![boot](checks/status/nixos-cli-offline-channels-boot.svg) | ![install](checks/status/nixos-cli-offline-channels-install.svg) | ![rebuild](checks/status/nixos-cli-offline-channels-rebuild.svg) |
| nixos-graphical-offline | ![build](checks/status/nixos-graphical-offline-build.svg) | ![boot](checks/status/nixos-graphical-offline-boot.svg) | ![install](checks/status/nixos-graphical-offline-install.svg) | ![rebuild](checks/status/nixos-graphical-offline-rebuild.svg) |
| nixos-graphical-offline-channels | ![build](checks/status/nixos-graphical-offline-channels-build.svg) | ![boot](checks/status/nixos-graphical-offline-channels-boot.svg) | ![install](checks/status/nixos-graphical-offline-channels-install.svg) | ![rebuild](checks/status/nixos-graphical-offline-channels-rebuild.svg) |
| nixos-graphical-proxied | ![build](checks/status/nixos-graphical-proxied-build.svg) | ![boot](checks/status/nixos-graphical-proxied-boot.svg) | ![install](checks/status/nixos-graphical-proxied-install.svg) | n/a |
| determinate-cli-offline | ![build](checks/status/determinate-cli-offline-build.svg) | ![boot](checks/status/determinate-cli-offline-boot.svg) | ![install](checks/status/determinate-cli-offline-install.svg) | ![rebuild](checks/status/determinate-cli-offline-rebuild.svg) |
| determinate-cli-proxied | ![build](checks/status/determinate-cli-proxied-build.svg) | ![boot](checks/status/determinate-cli-proxied-boot.svg) | ![install](checks/status/determinate-cli-proxied-install.svg) | n/a |

## Intent

Pick an installer by what the network can reach at install time:

- **`determinate-cli-offline`**: for the infrastructure the rest of a
  network depends on, such as its cache proxy, its forge or its identity
  server. These hosts must install and reinstall while the network is down,
  so the ISO carries everything the install needs. Build it on any machine
  that can fetch the target's inputs: an internet-connected builder outside
  the network if the network is gone, or a builder inside it through its
  proxy. It cannot rebuild for other hardware, so its targets commit
  their hardware configuration and carry their own rebuild tools (see its
  README).
- **`determinate-cli-proxied`**: for every other host, once a cache proxy
  exists. The ISO bakes nothing; the install fetches through the proxy, so
  the ISO stays small and can be built from inside the network.
- **`nixos-*`**: general-purpose installers on community NixOS, offline and
  proxied, CLI and graphical. They are maintained alongside the Determinate
  products for anyone who wants the stock ecosystem or a graphical
  installer.


## Usage
Either run the provide builder script from `./tools/build-iso.sh` or use nix build
directly to build an ISO: 

```
nix build .#installer-iso-<variant>          # e.g. installer-iso-determinate-cli-offline
nix build .#installer-iso-nixos-cli-offline-channels    # channels-target shape (nixos-*-offline only)
```


Each `nixos-*-offline` ISO also has a much smaller `-slim` form, such as
`installer-iso-nixos-cli-offline-slim`. It cannot compile a changed package
during an offline install, so use the full ISO for real systems.

Per-variant usage is located in `variants/<variant>/README.md`.
To cross-build for aarch64/x86_64 specify the output arch in the build command:

```
nix build .#packages.aarch64-linux.installer-iso-determinate-cli-proxied
```

We evaluate the aarch64 ISOs but do not test installs with them. The example
targets are x86_64-linux, so an aarch64 offline ISO needs your own aarch64
target configuration. The build stops with an error if the two architectures
differ.

## Offline vs. Proxy Installers

- **Offline**: the offline installer ISOs bake the target system, the
  packages that a rebuild for other hardware needs, and every flake input's
  source, with the lock repinned to store paths so the install
  (and later rebuilds for configuration edits on the installed system) 
  can be performed on an air-gapped system. (`determinate-cli-offline` is the
  exception: it cannot rebuild for other hardware, so its targets must commit their
  hardware config and carry their own rebuild tools; see its README.)
  The offline variants provide an 
  example target configuration under `variants/<variant>/configs/`; 
  replace it with your own configuration, or build with
  `--override-input target-<variant> path:/your/flake` for example:

  ```
  nix build .#installer-iso-determinate-cli-offline \
  --override-input target-determinate-cli-offline path:/path/to/your/flake
  ```

  The target configuration path can be either relative or absolute.

  A target can also be a flake in a subdirectory of a larger repository,
  for example one that reaches shared modules through a relative path input
  (`path:../../lib`). Point the override at the repository with `?dir=`:

  ```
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
  to utilized a [private cache proxy](https://nixos.wiki/wiki/FAQ/Private_Cache_Proxy). 
  The URL to this proxy can be configured in the installer.

  - **Environment**: The proxied ISOs support reading from a .env file in the
    project root that can pass env vars to the installer. This file currently
    supports setting the default proxy URL with:
    ```
    ISO_CACHE_URL=http://nix-cache.url.lan
    ```
    and re-pinning inputs in the target flake with the proxy URL:
    ```
    ISO_INPUT_OVERRIDES="determinate=tarball+http://my-nix-cache.lan/flakehub-api/f/pinned/DeterminateSystems/determinate/3.22.0/019fdd2b-320e-7cf1-8321-a350e90231d9/source.tar.gz?narHash=sha256-KV12%2BFdIAecrnrS97IYhDUUotvnwYMrB%2BbXirUMPOdA%3D&rev=c5a93225f633faee482cbd0670e5d6dca0edf9de&revCount=431&lastModified=1786121778"
    ```

    Each override replaces the input's lock entry, so carry its whole
    identity from your `flake.lock`: `narHash`, plus `rev`, `revCount` and
    `lastModified` (see `.env.example` for why). Overriding a top-level input
    does not reroute its own inputs; a build that must fetch nothing upstream
    needs one override per input path (`determinate/nix`, …).

    The .env file is automatically ingested by the `./tools/build-iso.sh` script
    and passes them to the ISO build process by building with the --impure flag.

    A plain `nix build` ignores `.env` and builds with default values.

## Layout

```
flake.nix               # provides five installer-iso-* outputs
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
  keyboard. It installs the ISO, boots the result and rebuilds it. An offline ISO's VM reaches nothing. The proxied ISO's VM reaches
  only a stand-in cache proxy, which passes requests on to `cache.nixos.org`,
  logs them, and keeps its downloads in `~/.cache/nix-offline-iso`.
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
`test-graphical-install.sh` (the VM test's mouse and keyboard steps).
`test-drv-identity.sh` (needs
network) dry-runs the `determinate-cli-offline` build and fails if it would
compile Determinate Nix from source; run it before building that ISO. 

## Versioning

| Branch | Follows | Support |
|---|---|---|
| `main` | `nixos-unstable` | New features and fixes land here first. |
| `nixos-26.11` | NixOS 26.11 (stable) | Receives fixes and tested lock updates. |
| `nixos-26.05` | NixOS 26.05 | Frozen: it receives no more changes. |

A plain clone builds unstable installers. For a stable installer, check out the
release branch:

```
git clone --branch nixos-26.11 https://github.com/pete3n/nix-offline-iso
```

The locks on `main` hold the last unstable commit that passed every local test,
so they can trail the channel. Each week, the `unstable` workflow evaluates
`main` against the newest unstable and runs the harnesses. It commits nothing.
[ADR 0011](docs/adr/0011-main-tracks-unstable.md) explains the branches.

## License

See [LICENSE](./LICENSE).
