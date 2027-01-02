# Checks

`checks/run` is the entry point for every check in this repo, both locally and in
GitHub's CI. Run it from anywhere in the repo. Without arguments, it lists its
commands.

## Quick checks

GitHub runs these on every push. They build no ISO:

| Command | What it does |
| --- | --- |
| `checks/run format` | Formats the repo. It fails if it changed a file, so commit the change. |
| `checks/run lint` | Lints the repo. |
| `checks/run eval [variant...]` | Checks that all locks agree, then evaluates the ISOs. |
| `checks/run badges` | Redraws the status badges. It fails if one changed, so commit the change. |
| `checks/run harness` | Runs the quick tests in `tools/`. Run `eval` first. |

## ISO tests

GitHub's free runners are too small to build the offline ISOs, so run these on your
own system. You need:

- an x86_64-linux system with Nix

- KVM for `install` and `boot`

- plenty of free disk space. A full offline ISO is about 20 to 30 GB, and each
install test uses a virtual disk of up to 120 GB.

| Command | What it does |
| --- | --- |
| `checks/run build [variant...]` | Builds the ISOs and links them as `result-iso-<variant>`. |
| `checks/run boot [variant...]` | Boots the graphical ISOs in a VM and waits for the installer window. |
| `checks/run install [variant...]` | Installs each ISO in a VM and boots the installed system. It then rebuilds an offline ISO's system with no network. |
| `checks/run rebuild` | Tests offline rebuilds and other hardware without building an ISO. It records no badge. |

Without a variant, `build`, `boot` and `install` test every variant that they
support. `checks/run variants` lists the names.

`boot` and `install` use the ISO that `build` made, so always build first.

The VMs are isolated. An offline ISO's VM reaches no network, and its test fails if
the live system tries to reach the internet. A proxied ISO's VM reaches only a test
cache proxy, which keeps its downloads in `~/.cache/nix-offline-iso`.

### Test one variant

For a CLI variant:

```sh
checks/run build nixos-cli-offline
checks/run install nixos-cli-offline
```

For a graphical variant, also run `boot`:

```sh
checks/run build nixos-graphical-offline
checks/run boot nixos-graphical-offline
checks/run install nixos-graphical-offline
```

The `-channels` ISOs are separate variants, such as `nixos-cli-offline-channels`.

### Test the slim ISOs

`build` and `install` accept `--slim`. The slim ISOs build and install much faster,
but they record no badge:

```sh
checks/run build --slim nixos-cli-offline
checks/run install --slim nixos-cli-offline
```

### Test everything

```sh
checks/run format
checks/run lint
checks/run eval
checks/run harness
checks/run rebuild
checks/run build
checks/run boot
checks/run install
```

This takes several hours.

## Status badges

`build`, `boot` and `install` record their results in `checks/status/`, and redraw
the badges in the main readme. `install` also records the offline rebuild badge, and
the boot badge of the CLI ISOs.

Commit the results after a test:

```sh
git add checks/status
git commit -m "test: badge results"
```

### Stale badges

Each result stores a fingerprint of the files that were tested. When one of those
files changes, the badge turns **stale** until you test that variant again. A stale
badge does not mean that a test failed.

| Change | Badges that turn stale |
| --- | --- |
| `flake.nix`, `flake.lock`, `nix/`, `cli/` or `calamares/` | All |
| A file in `variants/<variant>/` | That variant and its `-channels` form |
| `variants/determinate-cli-offline/configs/flake/` | Also boot and install of `determinate-cli-proxied` |
| A VM test script in `checks/` | The results that the script produces |
| An `.md` file | None |

Any other edit counts, even a comment or a new image. Finish your edits before you
test, and do not edit the files while a test runs.

`checks/run badges` redraws the badges without running a test. Run it before you push
an edit to these files, and commit what it changed. Otherwise the check on GitHub
fails.

## Updating the locks

`checks/run update` moves every lock to the newest nixpkgs commit of this branch and
to one Determinate Nix version. This makes every badge stale, so test everything
before you commit the new locks.
