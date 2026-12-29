# writeShellApplication adds the shebang.
# shellcheck disable=SC2148
# offline-install - minimal CLI offline NixOS installer (nix-offline-iso).
#

ROOT=/mnt
DISK=""
HOST=""
NO_DISKO=0
NO_VERIFY=0
KEEP_BUILD_INPUTS=1
CFG_DIR=""
FLAKE_DIR=""

export NIX_CONFIG="${NIX_CONFIG:-}
extra-experimental-features = nix-command flakes
substituters =
trusted-substituters ="

usage() {
	cat <<EOF
Usage: offline-install [--disk /dev/DEVICE] [--host NAME] [--root DIR] [--no-disko] [--no-build-inputs] [--config DIR] [--flake-dir SUBDIR]

  --disk DEV   Wipe DEV and create a single-disk layout (GPT: 1024MiB ESP + ext4
               root), mount it at --root, then install. DESTROYS ALL DATA ON DEV.
               Omit to install into an already-mounted --root (default /mnt).
  --host NAME  Flake configs only: nixosConfigurations.<NAME> to install.
               Default: the sole nixosConfigurations entry, or one named
               "nixos" — matching the config the ISO baked. Falls back to the
               current hostname if neither applies.
  --root DIR   Target mount point (default /mnt).
  --no-disko   Flake configs only: do not let disko partition, even if the
               config declares a layout. You must partition and mount yourself
               (or use --disk); disko still owns the fileSystems config.
  --config DIR Configuration source directory. Default: /tmp/nix-cfg (the
               editable copy seeded at boot), else the baked /iso/nix-cfg.
  --flake-dir SUBDIR
               The flake lives in SUBDIR of the configuration source, which is
               a whole source tree (so the flake can reach siblings through
               relative path inputs). Default: what the ISO recorded in
               .flake-dir, else the source's top level.
  --no-build-inputs
               Do not leave the ISO's build inputs on the target. This saves
               disk space, but the installed system can then rebuild offline
               only for small changes.
  --no-verify  Skip the post-install read-back verification of the target's
               Nix store (it re-reads the copied closure from disk to catch
               storage that silently loses writes).

If the flake config declares a disko layout, disko partitions, formats and
mounts the disk(s) it DECLARES (at /mnt); nixos-generate-config is skipped
(disko owns fileSystems). Passing --disk to a disko target is an error —
disko cannot be redirected to another device from the command line; edit the
device in the config instead, or override disko entirely with --no-disko.
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--disk)
			DISK="$2"
			shift 2
			;;
		--host)
			HOST="$2"
			shift 2
			;;
		--root)
			ROOT="$2"
			shift 2
			;;
		--no-disko)
			NO_DISKO=1
			shift
			;;
		--no-build-inputs)
			KEEP_BUILD_INPUTS=0
			shift
			;;
		--no-verify)
			NO_VERIFY=1
			shift
			;;
		--config)
			CFG_DIR="$2"
			shift 2
			;;
		--flake-dir)
			FLAKE_DIR="$2"
			shift 2
			;;
		-h | --help)
			usage
			exit 0
			;;
		*)
			echo "unknown argument: $1" >&2
			usage
			exit 1
			;;
	esac
done

if [ "$(id -u)" -ne 0 ]; then
	echo "offline-install must run as root (try: sudo offline-install ...)" >&2
	exit 1
fi

# Partition names follow the kernel's device name, so resolve links such as
# /dev/disk/by-id/... first.
if [ -n "$DISK" ]; then
	DISK="$(readlink -f "$DISK")"
fi

# The flake's directory within a configuration source: the source itself,
# or SUBDIR of it when the ISO carries a whole source tree (.flake-dir).
# A .flake-dir whose SUBDIR has no flake.nix is ignored: it is a dotfile, so
# `rm -rf /tmp/nix-cfg/*` leaves it behind when the operator swaps in their
# own config, and it would hide that config's top-level flake.
flake_subdir() {
	local recorded
	if [ -n "$FLAKE_DIR" ]; then
		printf '%s' "$FLAKE_DIR"
	elif [ -s "$1/.flake-dir" ]; then
		recorded="$(head -n 1 "$1/.flake-dir")"
		if [ -e "$1/$recorded/flake.nix" ]; then
			printf '%s' "$recorded"
		fi
	fi
}
flake_path() {
	local subdir
	subdir="$(flake_subdir "$1")"
	printf '%s' "$1${subdir:+/$subdir}"
}
# A flake reference to the config in $1. A subdirectory flake is addressed
# with ?dir= so Nix copies the whole tree and relative inputs resolve.
flake_ref() {
	local subdir
	subdir="$(flake_subdir "$1")"
	if [ -n "$subdir" ]; then
		printf 'path:%s?dir=%s' "$1" "$subdir"
	else
		printf '%s' "$1"
	fi
}
has_config() {
	[ -e "$1/configuration.nix" ] || [ -e "$(flake_path "$1")/flake.nix" ]
}

# Locate the configuration source. --config wins; otherwise /tmp/nix-cfg (the
# editable copy seeded at boot) wins over the baked-in read-only /iso/nix-cfg.
# Found before partitioning because a disko target partitions the disk(s)
# declared in this config.
if [ -n "$CFG_DIR" ]; then
	src="$CFG_DIR"
else
	src=/tmp/nix-cfg
	if ! has_config "$src"; then
		src=/iso/nix-cfg
	fi
fi
if ! has_config "$src"; then
	echo "No configuration.nix or flake.nix in ${CFG_DIR:-/tmp/nix-cfg or /iso/nix-cfg}${FLAKE_DIR:+ (flake dir $FLAKE_DIR)}." >&2
	exit 1
fi
# Pin the subdirectory now, so the installed copy uses the same one.
FLAKE_DIR="$(flake_subdir "$src")"
# Warn here, once, rather than in flake_subdir, which runs many times.
if [ -z "$FLAKE_DIR" ] && [ -s "$src/.flake-dir" ]; then
	echo "WARNING: ignoring $src/.flake-dir: $(head -n 1 "$src/.flake-dir") has no flake.nix." >&2
	echo "         Using the top level of $src. Delete .flake-dir to silence this." >&2
fi
echo ">> Using configuration from $src${FLAKE_DIR:+ (flake in $FLAKE_DIR)}"

# Resolve the flake config to install when --host was not given. Mirror the
# builder's pick so we target the config whose closure is actually baked into
# the ISO: prefer one named "nixos", else the sole entry. Fall back to the
# hostname.
if [ -z "$HOST" ] && [ -e "$(flake_path "$src")/flake.nix" ]; then
	echo ">> Resolving the install target from the flake (offline evaluation)..."
	# Best-effort: pick the baked config's name.
	# Keep the failure from being fatal and silent.
	HOST="$(nix eval --offline --raw "$(flake_ref "$src")#nixosConfigurations" --apply '
    cfgs:
    let names = builtins.attrNames cfgs; in
    if cfgs ? nixos then "nixos"
    else if builtins.length names == 1 then builtins.head names
    else ""' 2>/dev/null || true)"
fi
if [ -z "$HOST" ]; then
	HOST="$(uname -n)"
fi
echo ">> Target config: nixosConfigurations.$HOST"

# Detect a disko target: a flake whose selected config exposes a disko layout
# (system.build.diskoScript). Such a config owns both the partition layout and
# the fileSystems config, so we let disko do the partitioning/mounting and skip
# the imperative parted + nixos-generate-config path entirely. The same
# evaluation extracts the device(s) the layout declares, so the operator gets
# told exactly what will be wiped and we can sanity-check they exist.
is_disko=0
disko_devices=""
if [ "$NO_DISKO" -eq 0 ] && [ -e "$(flake_path "$src")/flake.nix" ]; then
	echo ">> Evaluating nixosConfigurations.$HOST (full config evaluation --"
	echo "   this can take a few minutes on live media; no output is normal)..."
	eval_errors="$(mktemp)"
	if ! disko_probe="$(nix eval --offline --raw \
		"$(flake_ref "$src")#nixosConfigurations.\"$HOST\".config" \
		--apply 'config:
      if config.system.build ? diskoScript then
        builtins.concatStringsSep " "
          (map (disk: disk.device) (builtins.attrValues config.disko.devices.disk))
      else "@no-disko@"' \
		2>"$eval_errors")"; then
		# The build would fail on the same error, but only after the disk is erased.
		echo "ERROR: nixosConfigurations.$HOST in $src does not evaluate:" >&2
		sed 's/^/  /' "$eval_errors" >&2
		echo "No disk was changed. Fix the configuration, or name another one with" >&2
		echo "--host, then re-run." >&2
		rm -f "$eval_errors"
		exit 1
	fi
	rm -f "$eval_errors"
	if [ "$disko_probe" != "@no-disko@" ]; then
		is_disko=1
		disko_devices="$disko_probe"
	fi
fi

if [ "$is_disko" -eq 1 ]; then
	# disko owns the disk layout: it wipes the device(s) DECLARED IN THE CONFIG,
	# and --disk cannot redirect it. Silently proceeding on the declared disk
	# when the operator explicitly named a different one is how the wrong disk
	# gets erased — refuse instead.
	if [ -n "$DISK" ]; then
		echo "ERROR: --disk $DISK conflicts with this config's disko layout, which" >&2
		echo "partitions the device(s) it declares: ${disko_devices:-(unknown)}" >&2
		echo "Refusing to guess which disk you meant. Either:" >&2
		echo "  - re-run WITHOUT --disk to let disko wipe the declared device(s), or" >&2
		echo "  - edit the disko device in $src to $DISK and re-run, or" >&2
		echo "  - pass --no-disko (with --disk or manual partitioning); note the" >&2
		echo "    config's disko-declared fileSystems must still match what you make." >&2
		exit 1
	fi
	# A declared device that does not exist on this machine means the config was
	# written for different hardware (common in VMs: virtio disks appear as
	# /dev/vda, not /dev/sda). Catch it before disko tries to wipe anything.
	for device in $disko_devices; do
		if [ ! -e "$device" ]; then
			echo "ERROR: the config's disko layout declares $device, which does not" >&2
			echo "exist on this machine. Available disks:" >&2
			lsblk -dno NAME,SIZE,MODEL 2>/dev/null | sed 's/^/  /' >&2 || true
			echo "Edit the disko device in $src to match, then re-run." >&2
			exit 1
		fi
	done
	echo ">> disko target: this WIPES and partitions the disk(s) declared in your"
	echo "   config, then formats and mounts them at /mnt:"
	echo "     ${disko_devices:-(devices could not be determined from the config)}"
	printf 'Type YES to continue: '
	read -r confirm
	if [ "$confirm" != "YES" ]; then
		echo "aborted"
		exit 1
	fi
	# diskoScript's output is baked into the ISO store, so the build itself is
	# just a store lookup, but `nix build` still re-evaluates the config to
	# find that path.
	echo ">> Resolving the disko script (re-evaluates the config; takes a few"
	echo "   minutes, then partitioning starts)..."
	disko_script="$(nix build --offline --no-link --print-out-paths \
		"$(flake_ref "$src")#nixosConfigurations.\"$HOST\".config.system.build.diskoScript")"
	"$disko_script"
	# disko mounts at its declared rootMountPoint (default /mnt).
	ROOT=/mnt
elif [ -n "$DISK" ]; then
	echo ">> This will ERASE all data on $DISK and create:"
	echo "     GPT  ->  1024MiB ESP (FAT32, /boot)  +  ext4 root (rest)"
	printf 'Type YES to continue: '
	read -r confirm
	if [ "$confirm" != "YES" ]; then
		echo "aborted"
		exit 1
	fi

	wipefs -a "$DISK"
	parted -s "$DISK" -- \
		mklabel gpt \
		mkpart ESP fat32 1MiB 1023MiB \
		set 1 esp on \
		mkpart root ext4 1023MiB 100%
	partprobe "$DISK" || true
	udevadm settle || true

	# nvme/mmc devices name partitions p1/p2; sd*/vd* name them 1/2.
	case "$DISK" in
		*[0-9])
			part1="${DISK}p1"
			part2="${DISK}p2"
			;;
		*)
			part1="${DISK}1"
			part2="${DISK}2"
			;;
	esac

	# Wait for the partition device nodes to appear before touching them.
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		[ -b "$part1" ] && [ -b "$part2" ] && break
		udevadm settle || true
		sleep 1
	done

	# Scrub any leftover filesystem signatures inside the new partitions. Without
	# this, a residual FAT signature (e.g. from a previous ESP at this location)
	# makes `mount`'s blkid autodetection pick the wrong type and fail with
	# "FAT-fs: Can't find valid FAT filesystem" on the ext4 root.
	wipefs -a "$part1" "$part2"
	mkfs.fat -F 32 -n boot "$part1"
	mkfs.ext4 -F -L nixos "$part2"
	sync
	udevadm settle || true

	# Mount with explicit filesystem types so mount never guesses. Mount the ESP
	# with umask=0077 (owner-only) so the random seed isn't world-readable in the
	# window before nixos-install remounts it per the generated config.
	mount -t ext4 "$part2" "$ROOT"
	mkdir -p "$ROOT/boot"
	mount -t vfat -o umask=0077 "$part1" "$ROOT/boot"
fi

if ! mountpoint -q "$ROOT"; then
	echo "Nothing is mounted at $ROOT." >&2
	echo "Partition and mount your target there first, or pass --disk /dev/DEVICE." >&2
	exit 1
fi

if [ "$is_disko" -eq 1 ]; then
	# disko already declares every fileSystems entry, so nixos-generate-config
	# must not run a second fileSystems."/" definition is an eval conflict. The
	# committed hardware-configuration.nix supplies kernel modules only.
	mkdir -p "$ROOT/etc/nixos"
	cp -rT "$src" "$ROOT/etc/nixos"
	chmod -R u+w "$ROOT/etc/nixos"
else
	nixos-generate-config --root "$ROOT"
	hw="$ROOT/etc/nixos/hardware-configuration.nix"
	# Avoid the systemd-boot random-seed warning.
	sed -i 's/\(fmask\|dmask\|umask\)=0022/\1=0077/g' "$hw"
	hw_saved="$(mktemp)"
	cp "$hw" "$hw_saved"
	if [ -n "$FLAKE_DIR" ]; then
		# The generated files belong beside the flake, not at the top of the
		# source tree, where nothing imports them.
		rm -f "$ROOT/etc/nixos/configuration.nix" "$hw"
		hw="$ROOT/etc/nixos/$FLAKE_DIR/hardware-configuration.nix"
	fi
	cp -rT "$src" "$ROOT/etc/nixos"
	chmod -R u+w "$ROOT/etc/nixos"
	cp -f "$hw_saved" "$hw"
	rm -f "$hw_saved"
fi

# Building here (not via `nixos-install --flake`/chroot) keeps the build in the
# store that actually has the inputs; `--system` then just copies the closure.
install_flags=()
if [ -e "$(flake_path "$ROOT/etc/nixos")/flake.nix" ]; then
	# A flake-managed system has no use for a root channel.
	install_flags+=(--no-channel-copy)
	echo ">> Flake install: building nixosConfigurations.$HOST in the live store"
	# Build and install exactly the toplevel the committed config declares.
	top="$(nix build --offline --no-link --print-out-paths \
		"$(flake_ref "$ROOT/etc/nixos")#nixosConfigurations.\"$HOST\".config.system.build.toplevel")"
else
	echo ">> Channels install: building the system in the live store"
	top="$(nix-build --no-out-link \
		'<nixpkgs/nixos>' -A system \
		-I "nixos-config=$ROOT/etc/nixos/configuration.nix")"
fi

# For a channels install, this also copies the live system's channel. Without
# it, the installed system finds no <nixpkgs> and cannot rebuild.
nixos-install --system "$top" --root "$ROOT" --no-root-passwd "${install_flags[@]}"

# Seed the target store with the flake's input source trees so the installed
# system can re-evaluate its own flake offline.
if [ -e "$(flake_path "$ROOT/etc/nixos")/flake.nix" ]; then
	echo ">> Copying flake input sources into the target store (for offline rebuilds)"
	# Pull every path-pinned input out of the baked lock. Non-path nodes (and the
	# lockfile root node, which has no `locked`) fall through to null via `or` and
	# are filtered out, and so are relative paths (`../lib`), which live in the
	# copied tree rather than the store.
	mapfile -t src_paths < <(
		nix eval --offline --raw --impure --expr "
      let lock = builtins.fromJSON (builtins.readFile \"$(flake_path "$ROOT/etc/nixos")/flake.lock\");
      in builtins.concatStringsSep \"\n\" (
        builtins.filter (path: path != null && builtins.substring 0 1 path == \"/\")
          (map (node: node.locked.path or null) (builtins.attrValues lock.nodes)))
    "
	)
	if [ "${#src_paths[@]}" -gt 0 ]; then
		# `--to "$ROOT"`: a bare path is a chroot local store rooted there, so this
		# populates $ROOT/nix/store and registers the paths in the target's Nix DB.
		nix copy --offline --no-check-sigs --to "$ROOT" "${src_paths[@]}"
	fi
fi

if [ "$KEEP_BUILD_INPUTS" -eq 1 ]; then
	offline-keep-build-inputs "$ROOT"
fi

# Read the installed store back from disk before declaring success. A
# completed install only proves the closure existed in the page cache;
# storage that silently loses writeback (thin-provisioned pools out of real
# space, VM disk cache modes that drop flushes, failing media) surfaces
# after reboot as "invalid ELF header" in random binaries. Dropping the page
# cache forces the verification to read the platter, not the cache.
if [ "$NO_VERIFY" -eq 0 ]; then
	echo ">> Verifying the installed store (read-back from disk; takes a minute)..."
	sync
	echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
	if ! nix store verify --offline --store "$ROOT" --all --no-trust; then
		echo "ERROR: the installed Nix store failed read-back verification:" >&2
		echo "data written during this install did not survive on disk. Common" >&2
		echo "causes: a thin-provisioned/overcommitted disk that ran out of real" >&2
		echo "space mid-write, a VM disk cache mode that loses flushes, or" >&2
		echo "failing media. Do NOT boot this system; fix the storage and" >&2
		echo "re-run the install." >&2
		exit 1
	fi
	echo ">> Store verification passed."
fi

echo ">> Installation complete. Reboot into your new system."
echo "   Log in with the credentials from your configuration."
