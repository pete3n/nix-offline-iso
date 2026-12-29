#!/usr/bin/env python3
"""Install the proxied CLI ISO in a VM whose only way out is a cache proxy.

The test follows the steps that the ISO's login message gives: put a
configuration in /tmp/nix-cfg, run proxy-setup, then run proxied-install. It
boots the installed system, adds a package and rebuilds it through the proxy.
cache_proxy.py stands in for the LAN's proxy.

The configuration is the example target of determinate-cli-offline. Its lock
names GitHub and FlakeHub, which a filtered network blocks, so the test points
each locked input at the proxy instead.

Run it through `checks/run install`, which supplies the tools.
"""

import argparse
import base64
import collections
import contextlib
import io
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import time

from vm_install import (
    BOOT_TIMEOUT,
    INSTALL_TIMEOUT,
    LIVE_PASSWORD,
    REBUILD_TIMEOUT,
    TARGET_PASSWORD,
    Machine,
    TestFailure,
    finish_phase,
    isolate_network,
    log,
    outside_attempts,
    prepare,
    require_healthy,
)

CHECKS = pathlib.Path(__file__).resolve().parent
TARGET = CHECKS.parent / "variants" / "determinate-cli-offline" / "configs" / "flake"
# QEMU's user-mode network sends the guest's 10.0.2.2 to this loopback port.
PROXY_PORT = 8080
PROXY_URL = f"http://10.0.2.2:{PROXY_PORT}"

# The ISO's README asks for these settings in the target's configuration.
PROXY_MODULE = f"""{{ lib, ... }}:
{{
  nix.settings.substituters = lib.mkForce [ "{PROXY_URL}" ];
  systemd.services.nix-daemon.wantedBy = [ "multi-user.target" ];
  environment.variables.DETSYS_IDS_TELEMETRY = "disabled";
  systemd.services.nix-daemon.environment.DETSYS_IDS_TELEMETRY = "disabled";
}}
"""

# The test accepts these attempts to pass the proxy by. They do no harm on a
# filtered network. Any other attempt fails the test.
EXPECTED_ATTEMPTS = {f"DNS lookup of {number}.nixos.pool.ntp.org" for number in range(4)} | {
    # Determinate Nix looks this up on its own. The install does not need it.
    "DNS lookup of install.determinate.systems"
}


# ── The configuration that the VM installs ──


def pack_input(source, archive_path, modified):
    """Pack a flake input the way a forge serves it: inside one top folder."""

    def normalize(entry):
        # The store may link identical files together. Forget each file, so the
        # archive holds full copies rather than links.
        archive.inodes.clear()
        entry.uid = entry.gid = 0
        entry.uname = entry.gname = ""
        entry.mode = 0o755 if entry.isdir() or entry.mode & 0o100 else 0o644
        # Nix takes the input's date from the archive and compares it to the lock.
        entry.mtime = modified
        return entry

    with tarfile.open(archive_path, "w:gz", compresslevel=1) as archive:
        archive.add(source, arcname="source", filter=normalize)


def prepare_inputs(lock, sources, inputs_dir):
    """Publish every locked input on the proxy, and point the lock there."""
    inputs_dir.mkdir(parents=True, exist_ok=True)
    for name, source in sources.items():
        locked = lock["nodes"][name]["locked"]
        source = pathlib.Path(source)
        # The store path names the content, so a later run can reuse the file.
        served_name = source.name if source.is_file() else f"{source.name}-{locked.get('lastModified', 0)}.tar.gz"
        served = inputs_dir / served_name
        if not served.exists():
            partial = served.with_name(f".partial-{served.name}")
            if source.is_file():
                shutil.copyfile(source, partial)
            else:
                pack_input(source, partial, locked.get("lastModified", 0))
            partial.replace(served)
        # Keep "original": Nix locks an input again when that differs from
        # flake.nix.
        lock["nodes"][name]["locked"] = {
            "type": "file" if source.is_file() else "tarball",
            "url": f"{PROXY_URL}/inputs/{served_name}",
        } | {key: locked[key] for key in ("narHash", "lastModified", "rev", "revCount") if key in locked}


def fetch_sources(lock_file):
    command = [
        "nix", "--extra-experimental-features", "nix-command flakes",
        "eval", "--json", "--impure",
        "--expr", f'import {CHECKS / "lock_sources.nix"} {{ lockFile = "{lock_file}"; }}',
    ]  # fmt: skip
    return json.loads(subprocess.run(command, check=True, stdout=subprocess.PIPE).stdout)


def write_config(config_dir, inputs_dir):
    """Write the configuration that a user of a filtered network would commit."""
    shutil.copytree(TARGET, config_dir)
    lock = json.loads((config_dir / "flake.lock").read_text())
    prepare_inputs(lock, fetch_sources(TARGET / "flake.lock"), inputs_dir)
    (config_dir / "flake.lock").write_text(json.dumps(lock, indent=2) + "\n")
    (config_dir / "proxy.nix").write_text(PROXY_MODULE)
    flake = (config_dir / "flake.nix").read_text()
    if flake.count("./configuration.nix\n") != 1:
        raise TestFailure("the example flake changed: cannot add the proxy module")
    (config_dir / "flake.nix").write_text(flake.replace("./configuration.nix\n", "./configuration.nix ./proxy.nix\n"))


def config_archive(config_dir):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        archive.add(config_dir, arcname=".")
    return base64.encodebytes(buffer.getvalue()).decode()


# ── The proxy ──


@contextlib.contextmanager
def running_proxy(options, inputs_dir):
    """Start the proxy, then isolate this process with only the proxy in reach."""
    ours, theirs = socket.socketpair()
    command = [
        sys.executable, "-B", str(CHECKS / "cache_proxy.py"),
        "--control-fd", str(theirs.fileno()),
        "--inputs", str(inputs_dir),
        "--downloads", str(options.proxy_store / "downloads"),
        "--request-log", str(options.output / "proxy-requests.log"),
        "--upstream", options.upstream,
    ]  # fmt: skip
    with open(options.output / "proxy-errors.log", "wb") as errors:
        proxy = subprocess.Popen(command, pass_fds=[theirs.fileno()], stderr=errors)
    theirs.close()
    try:
        # The proxy keeps the network it started in. A socket keeps the network
        # it was made in, so this one accepts connections from the VM.
        isolate_network()
        with socket.create_server(("127.0.0.1", PROXY_PORT), backlog=128) as listener:
            socket.send_fds(ours, [b"x"], [listener.fileno()])
        yield
        if proxy.poll() is not None:
            raise TestFailure("the cache proxy stopped; see proxy-errors.log")
    finally:
        ours.close()
        try:
            proxy.wait(timeout=20)
        except subprocess.TimeoutExpired:
            proxy.kill()


def report_requests(request_log):
    """Summarize what the VM asked of its proxy."""
    counts = collections.Counter()
    sizes = collections.Counter()
    failures = []
    for line in request_log.read_text().splitlines():
        status, origin, size, method, path = line.split(" ", 4)
        kind = "narinfo" if path.endswith(".narinfo") else path.split("/")[1]
        counts[kind, status, origin] += 1
        sizes[kind, status, origin] += int(size)
        # A cache lacks many paths, and Nix then builds them. Nothing else may fail.
        if status != "200" and not (status == "404" and kind == "narinfo"):
            failures.append(f"{status} {method} {path}")
    for (kind, status, origin), count in sorted(counts.items()):
        log(f"proxy: {count} {kind} requests, {status} {origin}, {sizes[kind, status, origin] / 1e6:.0f} MB")
    for failure in failures[:20]:
        log(f"proxy: unexpected answer: {failure}")
    if failures:
        raise TestFailure(f"the proxy could not serve {len(failures)} requests (above)")


def check_traffic(capture_path, phase):
    """Fail when the guest tried to pass the proxy by."""
    attempts = outside_attempts(capture_path)
    for attempt, count in sorted(attempts.items()):
        log(f"{phase} traffic, outside attempt: {attempt} ({count}x)")
    if unexpected := sorted(attempts.keys() - EXPECTED_ATTEMPTS):
        raise TestFailure(f"the {phase} tried to pass the proxy by: {', '.join(unexpected)}")


# ── Test phases ──


def install_through_proxy(options, runtime_dir, config_dir):
    log(f"booting the ISO: {options.iso.name}")
    with Machine("live-installer", options, runtime_dir, LIVE_PASSWORD, options.iso) as machine:
        machine.wait_for_ssh()
        machine.ssh("systemctl is-system-running --wait", BOOT_TIMEOUT)
        finish_phase(options, "boot", "install")
        machine.must(
            "mkdir /tmp/nix-cfg && base64 -d | tar xz --no-same-owner -C /tmp/nix-cfg",
            input_text=config_archive(config_dir),
        )
        machine.must(f"proxy-setup {PROXY_URL}", 120, log_name="proxy-setup.log")
        log("running: proxied-install (takes several minutes)")
        started = time.monotonic()
        try:
            # One answer only. A pin mismatch asks an extra question, and the
            # install must then stop, because it would compile Nix.
            machine.must("proxied-install", INSTALL_TIMEOUT, input_text="YES\n", log_name="install.log")
        finally:
            # The live system keeps downloads in memory, which limits what a
            # machine can install.
            machine.ssh("df -h /nix/.rw-store; free -m; nix path-info --all | wc -l", 60, log_name="live-space.log")
        log(f"installed in {time.monotonic() - started:.0f}s")
        # The configuration follows the README, so the pre-flight checks must
        # accept it. They have to evaluate it first.
        install_log = (options.output / "install.log").read_text(errors="replace")
        for complaint in ("WARNING:", "could not evaluate the config"):
            if complaint in install_log:
                raise TestFailure(f"the pre-flight checks rejected a correct configuration: {complaint}")
        machine.power_off()
    check_traffic(machine.capture, "live installer")


def check_installed_system(options, runtime_dir):
    log("booting the installed system from its disk")
    with Machine("installed-system", options, runtime_dir, TARGET_PASSWORD) as machine:
        machine.wait_for_ssh()
        machine.must('test ! -e /iso && readlink -f "$(findmnt --noheadings --output SOURCE /)" | grep -q ^/dev/vda')
        require_healthy(machine, "after its first boot")
        log("logged in to the installed system; no unit failed")

        # These facts explain a rebuild that ignores the proxy.
        machine.ssh(
            "systemctl is-active nix-daemon.service; ls -l /etc/nix; grep . /etc/nix/*.conf;"
            " nix config show | grep substituters",
            60,
            log_name="nix-settings.log",
        )

        # The system does not hold the new package, so the rebuild must
        # download it. A changed setting alone would build without the proxy.
        log("adding a package, changing the time zone, and rebuilding through the proxy")
        machine.must(
            "sed -i 's|America/New_York|America/Chicago|; s|^    tmux$|    tmux hello|' /etc/nixos/configuration.nix"
            " && grep -q America/Chicago /etc/nixos/configuration.nix"
            " && grep -q 'tmux hello' /etc/nixos/configuration.nix"
            " && ! ls -d /nix/store/*-hello-[0-9]*"
        )
        machine.must("nixos-rebuild switch --flake /etc/nixos#nixos", REBUILD_TIMEOUT, log_name="rebuild.log")
        zone = machine.must("readlink -f /etc/localtime")
        if not zone.endswith("America/Chicago"):
            raise TestFailure(f"the rebuild did not change the time zone: {zone}")
        machine.must("/run/current-system/sw/bin/hello")
        require_healthy(machine, "after the rebuild")
        log("the rebuild took effect")
        machine.power_off()
    check_traffic(machine.capture, "installed system")


def parse_options():
    cache_home = pathlib.Path(os.environ.get("XDG_CACHE_HOME") or pathlib.Path.home() / ".cache")
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--variant", required=True)
    parser.add_argument("--iso", required=True, type=pathlib.Path)
    parser.add_argument("--firmware", required=True, type=pathlib.Path)
    parser.add_argument("--output", required=True, type=pathlib.Path)
    parser.add_argument("--accel", choices=["kvm", "tcg"], default="kvm")
    # The live system holds every download and build in memory.
    parser.add_argument("--memory", type=int, default=16384, help="MiB")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--disk-size", default="60G")
    parser.add_argument("--upstream", default="https://cache.nixos.org")
    parser.add_argument(
        "--proxy-store",
        type=pathlib.Path,
        default=cache_home / "nix-offline-iso" / "cache-proxy",
        help="where the proxy keeps its downloads between runs",
    )
    options = parser.parse_args()
    options.output = options.output.resolve()
    options.iso = options.iso.resolve()
    options.phases = {"boot": "fail"}
    return options


def main():
    options = parse_options()
    if options.accel == "kvm" and not os.access("/dev/kvm", os.R_OK | os.W_OK):
        print("FAIL: this user cannot open /dev/kvm", file=sys.stderr)
        return 1
    options.output.mkdir(parents=True, exist_ok=True)
    # A log from an earlier run would pass for one from this run.
    for old_log in options.output.glob("*.log"):
        old_log.unlink()
    inputs_dir = options.proxy_store / "inputs"
    with tempfile.TemporaryDirectory(prefix="vm-", dir="/tmp") as runtime_dir:
        config_dir = pathlib.Path(runtime_dir, "config")
        try:
            log("preparing the configuration and its flake inputs")
            write_config(config_dir, inputs_dir)
            with running_proxy(options, inputs_dir):
                prepare(options, runtime_dir)
                try:
                    install_through_proxy(options, runtime_dir, config_dir)
                    check_installed_system(options, runtime_dir)
                    report_requests(options.output / "proxy-requests.log")
                    finish_phase(options, "install")
                finally:
                    (options.output / "phases.json").write_text(json.dumps(options.phases))
        except (TestFailure, OSError, subprocess.CalledProcessError) as failure:
            print(f"FAIL {options.variant}: {failure}\nLogs: {options.output}", file=sys.stderr)
            return 1
    # Keep the disk only after a failure, when someone may want to inspect it.
    (options.output / "disk.qcow2").unlink()
    log(f"PASS {options.variant}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
