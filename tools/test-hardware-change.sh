#!/usr/bin/env bash
# test-hardware-change.sh: prove that an offline ISO can install on hardware
# other than the example configuration's.
#
# An install replaces hardware-configuration.nix with a scan of the machine, then
# rebuilds the target from the ISO's store. This test copies exactly what the ISO
# carries into an empty store and repeats that rebuild there, with no network,
# for each kind of hardware below. It uses the slim ISO's contents, which the full
# ISO also carries, so a pass covers both. The VM tests cannot do this: a VM never gets
# CPU microcode, and it only has virtio disks.
#
# Usage: tools/test-hardware-change.sh [variant...]
#
# It needs about 20 GB of free space in $TMPDIR (default /tmp).
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
variants=("$@")
if [ "${#variants[@]}" -eq 0 ]; then
	variants=(
		nixos-cli-offline nixos-cli-offline-channels
		nixos-graphical-offline nixos-graphical-offline-channels
		determinate-cli-offline
	)
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/hardware-change.XXXXXX")
keep_logs=0
# shellcheck disable=SC2329
cleanup() {
	# Store paths are read-only, so make them writable before removing them.
	chmod -R u+w "$work" 2>/dev/null || true
	if [ "$keep_logs" -eq 1 ]; then
		rm -rf "$work/store" "$work/config"
		echo ">> Logs kept for inspection: $work"
	else
		rm -rf "$work"
	fi
}
trap cleanup EXIT

nix_() {
	nix --extra-experimental-features 'nix-command flakes' "$@"
}

# Prints a scan result: a root filesystem type, plus lines for one machine.
hardware_configuration() {
	cat <<NIX
{ config, lib, pkgs, modulesPath, ... }:
{
  boot.initrd.availableKernelModules = [ "ahci" "nvme" "xhci_pci" "usb_storage" "sd_mod" ];
  fileSystems."/" = { device = "/dev/disk/by-uuid/01234567-aaaa-bbbb-cccc-0123456789ab"; fsType = "$1"; };
  fileSystems."/boot" = { device = "/dev/disk/by-uuid/ABCD-0123"; fsType = "vfat"; options = [ "fmask=0077" "dmask=0077" ]; };
  networking.useDHCP = lib.mkDefault true;
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  $2
}
NIX
}

not_detected='imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];'
luks='boot.initrd.luks.devices.cryptroot.device = "/dev/disk/by-uuid/89abcdef-0000-1111-2222-0123456789ab";'
# Each case: a name, the root filesystem, and the lines that the scan adds.
cases=(
	"intel|ext4|$not_detected boot.kernelModules = [ \"kvm-intel\" ]; hardware.cpu.intel.updateMicrocode = true;"
	"amd|ext4|$not_detected boot.kernelModules = [ \"kvm-amd\" ]; hardware.cpu.amd.updateMicrocode = true;"
	"swap|ext4|$not_detected swapDevices = [ { device = \"/dev/disk/by-uuid/feedbeef-0000-1111-2222-0123456789ab\"; } ];"
	"btrfs|btrfs|$not_detected"
	"xfs|xfs|$not_detected"
	"f2fs|f2fs|$not_detected"
	"luks-lvm|ext4|$not_detected boot.initrd.kernelModules = [ \"dm-snapshot\" ]; $luks"
	"qemu|ext4|imports = [ (modulesPath + \"/profiles/qemu-guest.nix\") ];"
	"hyperv|ext4|virtualisation.hypervGuest.enable = true;"
	"virtualbox|ext4|virtualisation.virtualbox.guest.enable = true;"
)

failed=()
for variant in "${variants[@]}"; do
	case "$variant" in
		*-channels) config_name="${variant%-channels}-channels-slim-x86_64-linux" ;;
		*) config_name="$variant-flake-slim-x86_64-linux" ;;
	esac
	echo ">> [$variant] building what the ISO carries"
	probe=$(nix_ build --no-link --print-out-paths \
		"$repo_root#nixosConfigurations.$config_name.config.system.build.installProbe")

	store="$work/store"
	chmod -R u+w "$store" 2>/dev/null || true
	rm -rf "$store"
	mapfile -t store_contents <"$probe/store-contents"
	nix_ copy --no-check-sigs --to "local?root=$store" "${store_contents[@]}"
	echo "   store contents: $(du -sh "$store/nix/store" | cut -f1) before compression"

	for hardware_case in "${cases[@]}"; do
		IFS='|' read -r case_name filesystem extra_lines <<<"$hardware_case"
		config="$work/config"
		rm -rf "$config"
		cp -rL "$probe/config" "$config"
		chmod -R u+w "$config"
		hardware_configuration "$filesystem" "$extra_lines" >"$config/hardware-configuration.nix"
		# disko owns the disk layout, and an install that uses it scans no
		# hardware. Remove it, as an operator who partitions by hand would.
		if [ -e "$config/disko.nix" ]; then
			sed -i -e '/^ *disko\.nixosModules\.disko$/d' -e '/^ *\.\/disko\.nix$/d' "$config/flake.nix"
			if grep -qE 'nixosModules\.disko|\./disko\.nix' "$config/flake.nix"; then
				echo "FAIL: could not remove disko from $variant's flake.nix" >&2
				exit 1
			fi
		fi
		log="$work/$variant-$case_name.log"
		# No remote builder and no substituter: either could supply a path that
		# the ISO lacks.
		build_options=(--store "local?root=$store" --builders '' --option substituters '')
		if [ -e "$config/flake.nix" ]; then
			build=(nix_ build --offline --no-link "${build_options[@]}"
				"path:$config#nixosConfigurations.nixos.config.system.build.toplevel")
		else
			channel=$(dirname "$(find "$store/nix/store" -mindepth 3 -maxdepth 3 \
				-path '*/nixos/.version-suffix' -print -quit)")
			build=(nix-build --no-out-link "${build_options[@]}" '<nixpkgs/nixos>' -A system
				-I "nixpkgs=${channel#"$store"}" -I "nixos-config=$config/configuration.nix")
		fi
		if "${build[@]}" >"$log" 2>&1; then
			echo "   PASS $case_name"
		else
			echo "   FAIL $case_name: this machine could not install offline"
			grep -E 'error|cannot|unable to|required' "$log" | head -n 8 | sed 's/^/   | /'
			failed+=("$variant/$case_name")
			keep_logs=1
		fi
	done
done

if [ "${#failed[@]}" -gt 0 ]; then
	echo ">> FAIL: ${failed[*]}" >&2
	exit 1
fi
echo ">> Every ISO can install on every kind of hardware above."
