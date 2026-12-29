#!/usr/bin/env bash
# test-keep-build-inputs.sh: test cli/keep-build-inputs.sh against a small store.
# It must copy the inputs and protect them from garbage collection, and it must
# leave a disk alone that is too small.
set -euo pipefail

script=$(cd "$(dirname "$0")/.." && pwd)/cli/keep-build-inputs.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/keep-build-inputs.XXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
export NIX_CONFIG="extra-experimental-features = nix-command"

# A small list in the shape that closureInfo writes: a store file that names, and
# so refers to, its inputs.
echo "a build input" >"$work/input"
input=$(nix store add --name offline-iso-test-input "$work/input")
inputs=$(nix eval --offline --impure --raw --expr "
  builtins.toFile \"store-paths\" \"\${builtins.storePath \"$input\"}\n\"")

if [ ! -e "$inputs" ]; then
	echo "SKIP: this machine's Nix store is not at /nix/store"
	exit 0
fi
root_link=nix/var/nix/gcroots/offline-build-inputs
run_script() {
	mkdir -p "$1/nix/store"
	OFFLINE_BUILD_INPUTS="$inputs" OFFLINE_RESERVE_BYTES="$2" \
		bash -e -u -o pipefail "$script" "$1" 2>&1
}

output=$(run_script "$work/target" 0)
[ -e "$work/target$input" ] && [ "$(readlink "$work/target/$root_link")" = "$inputs" ] || {
	echo "FAIL: the inputs or their root are missing: $output"
	exit 1
}
echo "ok: copies the inputs and links a root"

nix-store --store "$work/target" --gc >/dev/null 2>&1
[ -e "$work/target$input" ] || {
	echo "FAIL: garbage collection deleted a protected input"
	exit 1
}
rm "$work/target/$root_link"
nix-store --store "$work/target" --gc >/dev/null 2>&1
[ ! -e "$work/target$input" ] || {
	echo "FAIL: the input stays after its root is gone, so the check above proves nothing"
	exit 1
}
echo "ok: only the root protects the inputs from garbage collection"

output=$(run_script "$work/small" 1000000000000000)
if [ -e "$work/small$input" ] || ! grep -q "WARNING: not copying" <<<"$output"; then
	echo "FAIL: a target that is too small must get a warning and no copy: $output"
	exit 1
fi
echo "ok: leaves a target alone that is too small"
echo "PASS: keep-build-inputs"
