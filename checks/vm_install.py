#!/usr/bin/env python3
"""Install an offline ISO in an isolated VM, then test the installed system.

The test boots the ISO exactly as built and drives it over SSH, as a user
would. The whole test runs in a private network namespace without any outside
link, so the VM sees a normal gateway and DNS server but cannot reach the LAN
or the internet. QEMU records every packet, so the test fails when the live
installer even tries to reach the internet.

Run it through `checks/run install`, which supplies the tools.
"""

import argparse
import fcntl
import ipaddress
import json
import os
import pathlib
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

GUEST_MAC = "52:54:00:12:34:56"
# The network that QEMU's user-mode stack gives the guest.
GUEST_NETWORK = ipaddress.ip_network("10.0.2.0/24")
LIVE_PASSWORD = "nixos"
TARGET_PASSWORD = "test"

# The test makes these two attempts itself. If the capture lacks them, the
# check cannot see outside traffic and a clean result would mean nothing. The
# address belongs to a block reserved for documentation.
CANARY_NAME = "vm-canary.example"
CANARY_ADDRESS = "192.0.2.1"
CANARY_ATTEMPTS = {
    "name lookup": f"DNS lookup of {CANARY_NAME}",
    "connection": f"IP protocol 6 to {CANARY_ADDRESS} port 443",
}

# These example targets declare a disko layout, which rejects --disk.
DISKO_VARIANTS = {"determinate-cli-offline"}

# These ISOs carry the target's compilers and sources, unless they are slim.
COMPILING_VARIANTS = {
    "determinate-cli-offline",
    "nixos-cli-offline",
    "nixos-cli-offline-channels",
    "nixos-graphical-offline",
    "nixos-graphical-offline-channels",
}

BOOT_TIMEOUT = 300
COMPILE_TIMEOUT = 1800
INSTALL_TIMEOUT = 5400
REBUILD_TIMEOUT = 1200
SHUTDOWN_TIMEOUT = 180


class TestFailure(Exception):
    """The ISO or the installed system did not behave as required."""


def log(message):
    print(f">> {message}", flush=True)


# ── Isolation ──


def isolate_network():
    """Move this process into a network namespace with only a loopback link.

    QEMU's own isolation (restrict=on) also hides the gateway and the DNS
    server from the guest. Without them the guest never sends an outside
    request, so the capture would look clean whatever the installer tried.
    """
    user_id, group_id = os.getuid(), os.getgid()
    try:
        os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNET)
    except OSError as error:
        raise TestFailure(f"cannot create a private network namespace: {error}") from None
    pathlib.Path("/proc/self/setgroups").write_text("deny")
    pathlib.Path("/proc/self/uid_map").write_text(f"{user_id} {user_id} 1")
    pathlib.Path("/proc/self/gid_map").write_text(f"{group_id} {group_id} 1")
    set_interface_flags = 0x8914  # SIOCSIFFLAGS
    up_and_running = 0x1 | 0x40  # IFF_UP | IFF_RUNNING
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as control:
        fcntl.ioctl(control, set_interface_flags, struct.pack("16sH14x", b"lo", up_and_running))


# ── Traffic check ──


def dns_name(payload):
    """Return the first question name of a DNS message."""
    labels = []
    offset = 12
    while offset < len(payload) and payload[offset] != 0:
        length = payload[offset]
        labels.append(payload[offset + 1 : offset + 1 + length].decode("ascii", "replace"))
        offset += 1 + length
    return ".".join(labels) or "(unreadable DNS query)"


def is_local(address):
    return (
        address.is_multicast
        or address.is_link_local
        or address.is_unspecified
        or address == ipaddress.ip_address("255.255.255.255")
        or (address.version == 4 and address in GUEST_NETWORK)
        or (address.version == 6 and address.is_site_local)
    )


def read_frames(capture_path):
    """Yield each Ethernet frame of a pcap file."""
    data = pathlib.Path(capture_path).read_bytes()
    if len(data) < 24:
        raise TestFailure(f"the traffic capture is empty: {capture_path}")
    byte_order = "<" if data[:4] in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1") else ">"
    offset = 24
    while offset + 16 <= len(data):
        captured_length = struct.unpack_from(byte_order + "I", data, offset + 8)[0]
        offset += 16
        yield data[offset : offset + captured_length]
        offset += captured_length


def outside_attempts(capture_path):
    """Describe each attempt by the guest to reach beyond its local link."""
    guest_mac = bytes.fromhex(GUEST_MAC.replace(":", ""))
    guest_frames = 0
    attempts = {}
    for frame in read_frames(capture_path):
        if len(frame) < 14 or frame[6:12] != guest_mac:
            continue
        guest_frames += 1
        ether_type = struct.unpack_from("!H", frame, 12)[0]
        packet = frame[14:]
        if ether_type == 0x0800 and len(packet) >= 20:
            header_length = (packet[0] & 0x0F) * 4
            protocol = packet[9]
            destination = ipaddress.ip_address(packet[16:20])
        elif ether_type == 0x86DD and len(packet) >= 40:
            header_length = 40
            protocol = packet[6]
            destination = ipaddress.ip_address(packet[24:40])
        else:
            continue
        segment = packet[header_length:]
        port = None
        if protocol in (6, 17) and len(segment) >= 8:
            port = struct.unpack_from("!H", segment, 2)[0]

        if protocol == 17 and port == 53:
            attempt = f"DNS lookup of {dns_name(segment[8:])}"
        elif protocol == 6 and port == 53:
            attempt = f"DNS over TCP to {destination}"
        elif not is_local(destination):
            attempt = f"IP protocol {protocol} to {destination} port {port}"
        else:
            continue
        attempts[attempt] = attempts.get(attempt, 0) + 1
    # DHCP alone sends frames. None at all means that the check saw nothing.
    if guest_frames == 0:
        raise TestFailure(f"the traffic capture holds no guest frames: {capture_path}")
    return attempts


def report_traffic(capture_path, phase, enforce):
    attempts = outside_attempts(capture_path)
    if enforce:
        for kind, canary in CANARY_ATTEMPTS.items():
            if attempts.pop(canary, 0) == 0:
                raise TestFailure(f"the traffic check is blind: it missed the test's own {kind}")
    for attempt, count in sorted(attempts.items()):
        log(f"{phase} traffic, outside attempt: {attempt} ({count}x)")
    if not attempts:
        log(f"{phase} traffic: no attempt to reach the outside")
    if enforce and attempts:
        raise TestFailure(f"the {phase} tried to reach the outside network (above)")


# ── Virtual machine ──


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class Machine:
    """One QEMU run. Use it as a context manager so QEMU always stops."""

    def __init__(self, name, options, runtime_dir, password, iso=None):
        self.name = name
        self.output = options.output
        self.password = password
        self.port = free_port()
        self.capture = self.output / f"{name}.pcap"
        # A Unix socket path must stay under 108 bytes, so it cannot live in
        # the output directory.
        self.monitor_path = f"{runtime_dir}/{name}.sock"
        self.runtime_dir = runtime_dir
        self.command = [
            "qemu-system-x86_64",
            "-machine", f"q35,accel={options.accel}",
            "-cpu", "host" if options.accel == "kvm" else "max",
            "-smp", str(options.cpus),
            "-m", str(options.memory),
            "-display", "none",
            "-vga", "std",
            "-drive", f"if=pflash,format=raw,readonly=on,file={options.firmware}/OVMF_CODE.fd",
            "-drive", f"if=pflash,format=raw,file={self.output}/efi-vars.fd",
            "-drive", f"if=none,id=disk,format=qcow2,file={self.output}/disk.qcow2",
            "-device", "virtio-blk-pci,drive=disk,bootindex=2",
            "-netdev", f"user,id=net,hostfwd=tcp:127.0.0.1:{self.port}-:22",
            "-device", f"virtio-net-pci,netdev=net,mac={GUEST_MAC}",
            "-object", f"filter-dump,id=capture,netdev=net,file={self.capture}",
            "-qmp", f"unix:{self.monitor_path},server=on,wait=off",
        ]  # fmt: skip
        if iso:
            self.command += [
                "-drive", f"if=none,id=iso,media=cdrom,readonly=on,format=raw,file={iso}",
                "-device", "ide-cd,drive=iso,bootindex=1",
            ]  # fmt: skip

    def __enter__(self):
        with open(self.output / f"{self.name}-qemu.log", "wb") as qemu_log:
            self.process = subprocess.Popen(self.command, stdout=qemu_log, stderr=qemu_log)
        return self

    def __exit__(self, error_type, _error, _traceback):
        if self.process.poll() is None:
            if error_type:
                self.screenshot("failure")
            self.process.terminate()
            try:
                self.process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()

    def screenshot(self, label):
        """Save the VM's screen. A failure here must not hide the real one."""
        image = self.output / f"{self.name}-{label}.png"
        try:
            with socket.socket(socket.AF_UNIX) as monitor:
                monitor.settimeout(10)
                monitor.connect(self.monitor_path)
                stream = monitor.makefile("rw")
                stream.readline()
                for request in (
                    {"execute": "qmp_capabilities"},
                    {
                        "execute": "screendump",
                        "arguments": {"filename": str(image), "format": "png"},
                    },
                ):
                    stream.write(json.dumps(request) + "\n")
                    stream.flush()
                    # Events can arrive between a request and its reply.
                    while True:
                        reply = json.loads(stream.readline())
                        if "error" in reply:
                            raise OSError(reply["error"]["desc"])
                        if "return" in reply:
                            break
            log(f"saved the VM's screen: {image}")
        except (OSError, ValueError) as error:
            log(f"could not save the VM's screen: {error}")

    def require_running(self):
        if self.process.poll() is not None:
            raise TestFailure(f"QEMU stopped unexpectedly; see {self.output / (self.name + '-qemu.log')}")

    def ssh(self, command, timeout, input_text=None, log_name=None):
        """Run a command as root. Return its exit status and output."""
        environment = dict(
            os.environ,
            SSH_ASKPASS=f"{self.runtime_dir}/askpass",
            SSH_ASKPASS_REQUIRE="force",
            VM_PASSWORD=self.password,
        )
        arguments = [
            "ssh", "-F", "/dev/null", "-p", str(self.port),
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "PubkeyAuthentication=no",
            "-o", "PreferredAuthentications=password",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "LogLevel=ERROR",
            "root@127.0.0.1", command,
        ]  # fmt: skip
        log_path = self.output / (log_name or f"{self.name}-last-command.log")
        with open(log_path, "wb") as command_log:
            try:
                status = subprocess.run(
                    arguments,
                    env=environment,
                    input=(input_text or "").encode(),
                    stdout=command_log,
                    stderr=subprocess.STDOUT,
                    timeout=timeout,
                    check=False,
                ).returncode
            except subprocess.TimeoutExpired:
                raise TestFailure(f"timed out after {timeout}s: {command}") from None
        return status, log_path.read_text(errors="replace").strip()

    def must(self, command, timeout=60, **options):
        status, output = self.ssh(command, timeout, **options)
        if status != 0:
            tail = "\n".join(output.splitlines()[-40:])
            raise TestFailure(f"exit {status} from: {command}\n{tail}")
        return output

    def wait_for_ssh(self):
        deadline = time.monotonic() + BOOT_TIMEOUT
        while time.monotonic() < deadline:
            self.require_running()
            try:
                if self.ssh("true", 20)[0] == 0:
                    return
            except TestFailure:
                pass
            time.sleep(3)
        raise TestFailure(f"no SSH login within {BOOT_TIMEOUT}s of boot")

    def power_off(self):
        # The connection drops during shutdown, so the exit status means nothing.
        self.ssh("systemctl poweroff", 60)
        try:
            self.process.wait(timeout=SHUTDOWN_TIMEOUT)
        except subprocess.TimeoutExpired:
            raise TestFailure("the VM did not power off") from None


# ── Test phases ──


def finish_phase(options, phase, next_phase=None):
    """Mark a phase as passed. The next one counts as failed until it passes."""
    options.phases[phase] = "pass"
    if next_phase:
        options.phases[next_phase] = "fail"


def send_canaries(machine):
    """Make the outside attempts that the traffic check must detect."""
    # Both commands must fail, so their exit status means nothing.
    machine.ssh(
        f"getent hosts {CANARY_NAME}; timeout 5 bash -c 'exec 3<>/dev/tcp/{CANARY_ADDRESS}/443'",
        120,
    )


def compile_offline(machine, options, config_dir):
    """Compile a changed package from source, as an operator might."""
    if options.slim or options.variant not in COMPILING_VARIANTS:
        return
    log("compiling a changed package offline")
    # The new variable gives the package a new store path, so Nix cannot reuse
    # the copy on the ISO.
    changed = 'vim.overrideAttrs { offlineIsoTest = "changed"; }'
    if options.variant.endswith("-channels"):
        packages = f"(import <nixpkgs/nixos> {{ configuration = {config_dir}/configuration.nix; }}).pkgs"
        command = f"nix-build --no-out-link --expr '{packages}.{changed}'"
    else:
        packages = f'(builtins.getFlake "path:{config_dir}").nixosConfigurations.nixos.pkgs'
        command = (
            f"nix build --offline --impure --no-link --print-out-paths --print-build-logs --expr '{packages}.{changed}'"
        )
    machine.must(f"NIX_CONFIG='substituters =' {command}", COMPILE_TIMEOUT, log_name="compile.log")
    log("compiled it from source")


def install_from_iso(options, runtime_dir):
    log(f"booting the ISO: {options.iso.name}")
    with Machine("live-installer", options, runtime_dir, LIVE_PASSWORD, options.iso) as machine:
        machine.wait_for_ssh()
        # This also waits for the service that seeds /tmp/nix-cfg. The live
        # system may report "degraded", so ignore the result.
        machine.ssh("systemctl is-system-running --wait", BOOT_TIMEOUT)
        finish_phase(options, "boot", "install")
        send_canaries(machine)
        compile_offline(machine, options, "/tmp/nix-cfg")
        command = "offline-install"
        if options.variant not in DISKO_VARIANTS:
            command += " --disk /dev/vda"
        log(f"running: {command} (takes several minutes)")
        started = time.monotonic()
        machine.must(
            command,
            INSTALL_TIMEOUT,
            input_text="YES\n",
            log_name="install.log",
        )
        log(f"installed in {time.monotonic() - started:.0f}s")
        machine.power_off()
    report_traffic(machine.capture, "live installer", enforce=True)


def require_healthy(machine, moment):
    status, state = machine.ssh("systemctl is-system-running --wait", BOOT_TIMEOUT)
    if status != 0:
        units = machine.ssh("systemctl --failed --no-legend --plain", 60)[1]
        raise TestFailure(f"the installed system is {state!r} {moment}:\n{units}")


def check_installed_system(options, runtime_dir):
    log("booting the installed system from its disk")
    with Machine("installed-system", options, runtime_dir, TARGET_PASSWORD) as machine:
        machine.wait_for_ssh()
        machine.must('test ! -e /iso && readlink -f "$(findmnt --noheadings --output SOURCE /)" | grep -q ^/dev/vda')
        require_healthy(machine, "after its first boot")
        finish_phase(options, "install")
        log("logged in to the installed system; no unit failed")

        options.phases["rebuild"] = "fail"
        # An offline machine cannot fetch again what a cleanup deletes.
        log("collecting garbage before the rebuild")
        machine.must("nix-collect-garbage", REBUILD_TIMEOUT, log_name="collect-garbage.log")
        rebuild_offline(machine, options.variant.endswith("-channels"))
        compile_offline(machine, options, "/etc/nixos")
        finish_phase(options, "rebuild")
        machine.power_off()
    # The installed system may sync time or use a binary cache, so only report.
    report_traffic(machine.capture, "installed system", enforce=False)


def rebuild_offline(machine, from_channel):
    log("changing the time zone and rebuilding offline")
    machine.must(
        "sed -i 's|America/New_York|America/Chicago|' /etc/nixos/configuration.nix"
        " && grep -q America/Chicago /etc/nixos/configuration.nix"
    )
    # Without a substituter, the rebuild can use only what the install left on
    # disk, and it does not wait for an unreachable cache to time out.
    source = "" if from_channel else " --flake /etc/nixos#nixos"
    machine.must(
        f"NIX_CONFIG='substituters =' nixos-rebuild switch{source}",
        REBUILD_TIMEOUT,
        log_name="rebuild.log",
    )
    zone = machine.must("readlink -f /etc/localtime")
    if not zone.endswith("America/Chicago"):
        raise TestFailure(f"the rebuild did not change the time zone: {zone}")
    require_healthy(machine, "after the rebuild")
    log("the offline rebuild took effect")


def parse_options():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--variant", required=True)
    parser.add_argument("--iso", required=True, type=pathlib.Path)
    parser.add_argument("--firmware", required=True, type=pathlib.Path)
    parser.add_argument("--output", required=True, type=pathlib.Path)
    parser.add_argument("--accel", choices=["kvm", "tcg"], default="kvm")
    parser.add_argument("--memory", type=int, default=8192, help="MiB")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--disk-size", default="120G")
    parser.add_argument("--slim", action="store_true", help="the ISO cannot compile packages")
    options = parser.parse_args()
    options.output = options.output.resolve()
    options.iso = options.iso.resolve()
    options.phases = {"boot": "fail"}
    return options


def prepare(options, runtime_dir):
    options.output.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(options.firmware / "OVMF_VARS.fd", options.output / "efi-vars.fd")
    subprocess.run(
        ["qemu-img", "create", "-q", "-f", "qcow2",
         str(options.output / "disk.qcow2"), options.disk_size],
        check=True,
    )  # fmt: skip
    askpass = pathlib.Path(runtime_dir, "askpass")
    askpass.write_text(f'#!{shutil.which("sh")}\nprintf "%s\\n" "$VM_PASSWORD"\n')
    askpass.chmod(0o700)


def main():
    options = parse_options()
    if options.accel == "kvm" and not os.access("/dev/kvm", os.R_OK | os.W_OK):
        print("FAIL: this user cannot open /dev/kvm", file=sys.stderr)
        return 1
    with tempfile.TemporaryDirectory(prefix="vm-", dir="/tmp") as runtime_dir:
        try:
            isolate_network()
            prepare(options, runtime_dir)
            try:
                install_from_iso(options, runtime_dir)
                check_installed_system(options, runtime_dir)
            finally:
                (options.output / "phases.json").write_text(json.dumps(options.phases))
        except TestFailure as failure:
            print(f"FAIL {options.variant}: {failure}\nLogs: {options.output}", file=sys.stderr)
            return 1
    # Keep the disk only after a failure, when someone may want to inspect it.
    (options.output / "disk.qcow2").unlink()
    log(f"PASS {options.variant}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
