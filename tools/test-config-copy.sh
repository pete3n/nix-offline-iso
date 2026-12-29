#!/usr/bin/env bash
# test-config-copy: runs the block that the graphical offline installer injects
# into Calamares (calamares/inject/config-copy.py.in) on a small flake.
#
# The flake has a relative path input, which the installer must not copy as a
# store path, and a configuration name with a dot. Nix writes the flake's lock
# and evaluates it, so the test sees the real shapes. Only the build and the
# copy to the target are stubs. Needs: nix, python3.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
block="${1:-$repo/calamares/inject/config-copy.py.in}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/config/modules" "$work/target/etc/nixos"
cat >"$work/config/flake.nix" <<'FLAKE'
{
  inputs.modules.url = "path:./modules";
  outputs = { modules, ... }: {
    nixosConfigurations."web.lan".config.system.build.toplevel = modules.answer;
  };
}
FLAKE
echo '{ outputs = _: { answer = "from-the-relative-input"; }; }' >"$work/config/modules/flake.nix"
echo "template" >"$work/config/hardware-configuration.nix"
echo "scanned" >"$work/target/etc/nixos/hardware-configuration.nix"
nix --extra-experimental-features 'nix-command flakes' flake lock --offline "path:$work/config"

python3 -B - "$block" "$work" <<'PYEOF'
import json
import os
import pathlib
import subprocess
import sys
import types

block_path, work = sys.argv[1], pathlib.Path(sys.argv[2])
config, target = work / "config", work / "target"
lock_path = config / "flake.lock"

lock = json.loads(lock_path.read_text())
relative = lock["nodes"]["modules"]["locked"]
assert relative["type"] == "path" and not relative["path"].startswith("/"), relative
# The ISO pins every other input to a store path. Nothing refers to this node,
# so Nix ignores it, but the installer must still copy its source.
pinned_source = "/nix/store/00000000000000000000000000000000-source"
lock["nodes"]["pinned"] = {"locked": {"type": "path", "path": pinned_source}}

source = pathlib.Path(block_path).read_text().replace("/tmp/nix-cfg", str(config))
assert str(config) in source
code = "def install(root_mount_point):\n" + source + "\n    return offline_system_path\n"

built, copied = [], []


def fake_run(command, **options):
    assert command[:2] == ["pkexec", "nix"], command
    if command[2] == "copy":
        copied.extend(command[command.index("--to") + 2 :])
        return types.SimpleNamespace(returncode=0, stdout="", stderr="")
    arguments = command[1:]
    if command[2] == "build":
        # The fixture's toplevel is a string, so evaluate it instead.
        built.append(command[-1])
        arguments = ["nix", "eval", "--offline", "--raw", command[-1]]
    return subprocess.run(
        [arguments[0], "--extra-experimental-features", "nix-command flakes", *arguments[1:]], **options
    )


def host_env_process_output(command, _callback):
    subprocess.run(command, check=True)


scope = {
    "os": os,
    "json": json,
    "subprocess": types.SimpleNamespace(run=fake_run, PIPE=subprocess.PIPE),
    "libcalamares": types.SimpleNamespace(
        utils=types.SimpleNamespace(host_env_process_output=host_env_process_output)
    ),
}
exec(compile(code, block_path, "exec"), scope)

result = scope["install"](str(target))
assert result == "from-the-relative-input", f"the flake did not build: {result}"
print("ok: builds a configuration whose name has a dot, through a relative input")
assert (target / "etc/nixos/hardware-configuration.nix").read_text() == "scanned\n"
print("ok: keeps the scanned hardware configuration")
assert copied == [], f"copied a relative path as a store path: {copied}"
print("ok: does not copy the relative input as a store path")

lock_path.write_text(json.dumps(lock))
result = scope["install"](str(target))
assert result == "from-the-relative-input", f"the flake did not build: {result}"
assert copied == [pinned_source], copied
print("ok: still copies inputs that are pinned to the store")
PYEOF
echo "PASS: graphical config copy"
