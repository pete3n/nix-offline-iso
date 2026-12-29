# writeShellApplication adds the shebang.
# shellcheck disable=SC2148
# offline-keep-build-inputs - copy what offline rebuilds need to the target.
#
# Usage: offline-keep-build-inputs [ROOT]      (default /mnt)
#
# An offline machine cannot fetch anything later, so the installers leave what
# the ISO carries on it: the inputs of a rebuild and, from a full ISO, the
# compilers and sources of every package in the target. A disk without room for
# all of that gets only the inputs of a rebuild. A garbage collector root
# protects them on the installed system.

root="${1:-/mnt}"
# Each file lists its inputs, so the store path that holds it refers to all of
# them: copying or protecting that one path covers the rest.
all_inputs="$(readlink -f "${OFFLINE_BUILD_INPUTS:-/etc/offline-build-inputs}")"
rebuild_inputs="$(readlink -f "${OFFLINE_REBUILD_INPUTS:-/etc/offline-rebuild-inputs}")"
root_link=/nix/var/nix/gcroots/offline-build-inputs
# Leave the new system room to work.
reserve_bytes=5000000000

export NIX_CONFIG="${NIX_CONFIG:-}
extra-experimental-features = nix-command
substituters ="

gigabytes() {
	awk -v bytes="$1" 'BEGIN { printf "%.1f GB", bytes / 1e9 }'
}

# Copies one list of inputs. Returns 1, and copies nothing, if they do not fit.
keep_inputs() {
	local inputs="$1" needed_bytes free_bytes
	needed_bytes="$(
		while read -r store_path; do
			[ -e "$root$store_path" ] || printf '%s\n' "$store_path"
		done <"$inputs" \
			| nix path-info --offline --size --stdin \
			| awk '{ total += $2 } END { printf "%.0f", total }'
	)" || exit 1
	free_bytes="$(df --output=avail -B1 "$root/nix" | tail -n 1 | tr -d ' ')" || exit 1
	# Files take somewhat more space on disk than in Nix's own count.
	if [ "$free_bytes" -lt "$((needed_bytes + needed_bytes / 10 + reserve_bytes))" ]; then
		echo "WARNING: no room for $(gigabytes "$needed_bytes") of build inputs: the target has $(gigabytes "$free_bytes") free." >&2
		return 1
	fi

	echo ">> Copying $(gigabytes "$needed_bytes") of build inputs for offline rebuilds (this can take a while)"
	# The caller's `if` turns off errexit in here.
	nix copy --offline --no-check-sigs --to "$root" "$inputs" || exit 1
	mkdir -p "$root$(dirname "$root_link")" || exit 1
	ln -sfn "$inputs" "$root$root_link" || exit 1
	echo ">> To free that space later, delete $root_link and run nix-collect-garbage."
}

if keep_inputs "$all_inputs"; then
	exit 0
fi
if [ "$rebuild_inputs" != "$all_inputs" ] && keep_inputs "$rebuild_inputs"; then
	echo "WARNING: left out the compilers and sources. The installed system can change its" >&2
	echo "         configuration offline, but it cannot compile a changed package." >&2
	exit 0
fi
echo "WARNING: copied no build inputs. The system is complete, but it can rebuild offline" >&2
echo "         only for small changes." >&2
