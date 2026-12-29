#!/usr/bin/env bash
# test-keep-build-inputs.sh: test cli/keep-build-inputs.sh against a small store.
# It must copy the inputs and protect them from garbage collection. On a disk
# without room for everything it must copy the inputs of a rebuild, and on a
# full disk nothing.
set -euo pipefail

script=$(cd "$(dirname "$0")/.." && pwd)/cli/keep-build-inputs.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/keep-build-inputs.XXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
export NIX_CONFIG="extra-experimental-features = nix-command"

fail() {
	echo "FAIL: $*"
	exit 1
}

# A small list in the shape that closureInfo writes: a store file that names, and
# so refers to, its inputs.
echo "a rebuild input" >"$work/rebuild-input"
head -c 10000000 /dev/zero >"$work/compiler"
rebuild_input=$(nix store add --name offline-iso-test-input "$work/rebuild-input")
compiler=$(nix store add --name offline-iso-test-compiler "$work/compiler")
write_list() {
	local store_path lines=""
	for store_path in "$@"; do
		lines+="\${builtins.storePath \"$store_path\"}\\n"
	done
	nix eval --offline --impure --raw --expr "builtins.toFile \"store-paths\" \"$lines\""
}
rebuild_inputs=$(write_list "$rebuild_input")
all_inputs=$(write_list "$rebuild_input" "$compiler")

if [ ! -e "$all_inputs" ]; then
	echo "SKIP: this machine's Nix store is not at /nix/store"
	exit 0
fi

# This df reports the free space that a case asks for.
mkdir "$work/bin"
cat >"$work/bin/df" <<'STUB'
#!/bin/sh
printf 'Avail\n%s\n' "$FREE_BYTES"
STUB
chmod +x "$work/bin/df"

root_link=nix/var/nix/gcroots/offline-build-inputs
# Runs the script for a target with this many free bytes.
run_script() {
	mkdir -p "$1/nix/store"
	FREE_BYTES="$2" PATH="$work/bin:$PATH" \
		OFFLINE_BUILD_INPUTS="$all_inputs" OFFLINE_REBUILD_INPUTS="${3:-$rebuild_inputs}" \
		bash -e -u -o pipefail "$script" "$1" 2>&1
}

output=$(run_script "$work/target" 6000000000) || fail "the script failed: $output"
if [ ! -e "$work/target$rebuild_input" ] || [ ! -e "$work/target$compiler" ] \
	|| [ "$(readlink "$work/target/$root_link")" != "$all_inputs" ]; then
	fail "the inputs or their root are missing: $output"
fi
echo "ok: copies the inputs and links a root"

nix-store --store "$work/target" --gc >/dev/null 2>&1
[ -e "$work/target$compiler" ] || fail "garbage collection deleted a protected input"
rm "$work/target/$root_link"
nix-store --store "$work/target" --gc >/dev/null 2>&1
[ ! -e "$work/target$compiler" ] \
	|| fail "the input stays after its root is gone, so the check above proves nothing"
echo "ok: only the root protects the inputs from garbage collection"

# The script reserves 5 GB, so this leaves room for the small input only.
output=$(run_script "$work/small" 5001000000) || fail "the script failed: $output"
if [ ! -e "$work/small$rebuild_input" ] || [ -e "$work/small$compiler" ] \
	|| [ "$(readlink "$work/small/$root_link")" != "$rebuild_inputs" ] \
	|| ! grep -q "cannot compile a changed package" <<<"$output"; then
	fail "a small disk must get the rebuild inputs and a warning: $output"
fi
echo "ok: copies only the rebuild inputs to a small disk"

# A slim ISO has one list under both names.
for smaller_list in "$rebuild_inputs" "$all_inputs"; do
	output=$(run_script "$work/full" 1000 "$smaller_list") || fail "the script failed: $output"
	if [ -e "$work/full$rebuild_input" ] || [ -L "$work/full/$root_link" ] \
		|| ! grep -q "copied no build inputs" <<<"$output"; then
		fail "a full disk must get a warning and no copy: $output"
	fi
done
echo "ok: leaves a full disk alone"

# A failed copy must stop the install, not pass as a disk that is too small.
cat >"$work/bin/nix" <<STUB
#!/bin/sh
[ "\$1" != copy ] || exit 1
exec "$(command -v nix)" "\$@"
STUB
chmod +x "$work/bin/nix"
if output=$(run_script "$work/broken" 6000000000); then
	fail "a failed copy must fail the script: $output"
fi
[ ! -L "$work/broken/$root_link" ] || fail "a failed copy must not link a root"
echo "ok: a failed copy fails the install"
echo "PASS: keep-build-inputs"
