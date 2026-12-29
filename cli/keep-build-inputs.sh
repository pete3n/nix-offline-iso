# writeShellApplication adds the shebang.
# shellcheck disable=SC2148
# offline-keep-build-inputs - copy what offline rebuilds need to the target.
#
# Usage: offline-keep-build-inputs [ROOT]      (default /mnt)
#
# An offline machine cannot fetch anything later, so the installers leave what
# the ISO carries on it: the inputs of a rebuild and, from a full ISO, the
# compilers and sources of every package in the target. A garbage collector root
# protects them on the installed system.

root="${1:-/mnt}"
# This file lists every input, so the store path that holds it refers to all of
# them: copying or protecting that one path covers the rest.
inputs="$(readlink -f "${OFFLINE_BUILD_INPUTS:-/etc/offline-build-inputs}")"
root_link=/nix/var/nix/gcroots/offline-build-inputs
# Leave the new system room to work.
reserve_bytes="${OFFLINE_RESERVE_BYTES:-5000000000}"

export NIX_CONFIG="${NIX_CONFIG:-}
extra-experimental-features = nix-command
substituters ="

needed_bytes="$(
	while read -r store_path; do
		[ -e "$root$store_path" ] || printf '%s\n' "$store_path"
	done <"$inputs" \
		| nix path-info --offline --size --stdin \
		| awk '{ total += $2 } END { printf "%.0f", total }'
)"
free_bytes="$(df --output=avail -B1 "$root/nix" | tail -n 1 | tr -d ' ')"
gigabytes() {
	awk -v bytes="$1" 'BEGIN { printf "%.1f GB", bytes / 1e9 }'
}

# Files take somewhat more space on disk than in Nix's own count.
if [ "$free_bytes" -lt "$((needed_bytes + needed_bytes / 10 + reserve_bytes))" ]; then
	echo "WARNING: not copying the build inputs for offline rebuilds." >&2
	echo "         They need $(gigabytes "$needed_bytes") and the target has $(gigabytes "$free_bytes") free." >&2
	echo "         The system is complete, but it can rebuild offline only for small changes." >&2
	exit 0
fi

echo ">> Copying $(gigabytes "$needed_bytes") of build inputs for offline rebuilds (this can take a while)"
nix copy --offline --no-check-sigs --to "$root" "$inputs"
mkdir -p "$root$(dirname "$root_link")"
ln -sfn "$inputs" "$root$root_link"
echo ">> To free that space later, delete $root_link and run nix-collect-garbage."
