#!/usr/bin/env python3
"""Boot a graphical ISO in an isolated VM and wait for its installer window.

The test boots the ISO exactly as built and reads the VM's screen, so it passes
only when a user would see the installer. For the offline ISOs it also leaves
the welcome page, which Calamares allows only when its requirements are met,
and searches from GNOME's overview. It fails if the live system even tries to
reach the internet.

The graphical ISOs do not all accept an SSH login. They all run the QEMU guest
agent, so the test runs its commands through that.

Run it through `checks/run boot`, which supplies the tools.
"""

import argparse
import base64
import json
import os
import pathlib
import re
import socket
import subprocess
import sys
import tempfile
import time

from vm_install import (
    CANARY_ADDRESS,
    CANARY_NAME,
    LIVE_PASSWORD,
    Machine,
    TestFailure,
    isolate_network,
    log,
    prepare,
    report_traffic,
)

PROXY_SCREEN = re.compile(r"how should this install reach", re.IGNORECASE)
WELCOME_PAGE = re.compile(r"welcome to the .*installer", re.IGNORECASE)
# The welcome page shows this only after its requirement checks. Until then, the
# Next button is inactive and its shortcut changes the language instead.
CHECKS_FINISHED = re.compile(r"this program will ask you", re.IGNORECASE)
# Every page's sidebar names the location step, so look for the page's own text.
LOCATION_PAGE = re.compile(r"\bregion:|\bzone:|system language will be", re.IGNORECASE)
# The test searches for "n", which finds these applications on every ISO.
SEARCH_RESULT = re.compile(r"nixos manual|text editor|system monitor", re.IGNORECASE)

# Desktop services and searches can start late, so watch the traffic a little longer.
SETTLE_SECONDS = 30

# GDM covers a desktop with a login screen when GNOME needs over 10 seconds to
# finish starting. Leave GNOME alone until then, so the test cannot cause that.
DESKTOP_START_SECONDS = 15


class GraphicalMachine(Machine):
    """A VM with a guest agent, a keyboard and a readable screen."""

    def __init__(self, options, runtime_dir, name="live-desktop", password=LIVE_PASSWORD, from_iso=True):
        super().__init__(name, options, runtime_dir, password, options.iso if from_iso else None)
        self.agent_path = f"{runtime_dir}/agent.sock"
        self.desktop_ready_at = None
        self.command += [
            "-chardev", f"socket,id=agent,path={self.agent_path},server=on,wait=off",
            "-device", "virtio-serial-pci",
            "-device", "virtserialport,chardev=agent,name=org.qemu.guest_agent.0",
            # QEMU's default mouse only moves relative to an unknown position.
            "-device", "virtio-tablet-pci",
        ]  # fmt: skip

    def ask_agent(self, request, arguments=None, timeout=20):
        """Send one request to the guest agent. Raise OSError without a reply."""
        with socket.socket(socket.AF_UNIX) as agent:
            agent.settimeout(timeout)
            agent.connect(self.agent_path)
            stream = agent.makefile("rw")
            # The agent may still answer requests from an earlier connection,
            # so skip every reply before the one that repeats this number.
            marker = time.monotonic_ns()
            stream.write(json.dumps({"execute": "guest-sync", "arguments": {"id": marker}}) + "\n")
            stream.flush()
            while self.read_reply(stream).get("return") != marker:
                pass
            stream.write(json.dumps({"execute": request, "arguments": arguments or {}}) + "\n")
            stream.flush()
            reply = self.read_reply(stream)
        if "error" in reply:
            raise TestFailure(f"the guest agent refused {request}: {reply['error']['desc']}")
        return reply["return"]

    @staticmethod
    def read_reply(stream):
        line = stream.readline()
        if not line:
            raise OSError("the other side closed the connection")
        return json.loads(line)

    def run(self, command, timeout=60):
        """Run a command as root. Return its exit status and output."""
        started = self.ask_agent(
            "guest-exec",
            {
                "path": "/run/current-system/sw/bin/bash",
                "arg": ["-c", f"{{ {command}\n}} 2>&1"],
                "env": ["PATH=/run/wrappers/bin:/run/current-system/sw/bin"],
                "capture-output": True,
            },
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            result = self.ask_agent("guest-exec-status", {"pid": started["pid"]})
            if result["exited"]:
                output = base64.b64decode(result.get("out-data", ""))
                return result.get("exitcode", -1), output.decode(errors="replace").strip()
            time.sleep(1)
        raise TestFailure(f"timed out after {timeout}s: {command}")

    def wait_for_agent(self, deadline):
        while time.monotonic() < deadline:
            self.require_running()
            try:
                self.ask_agent("guest-ping")
                return
            except OSError:
                time.sleep(3)
        raise TestFailure("the guest agent never answered, so the live system did not finish booting")

    def ask_monitor(self, request, arguments):
        """Send one request to QEMU itself."""
        with socket.socket(socket.AF_UNIX) as monitor:
            # A busy host can hold up QEMU, for example while it builds an ISO.
            monitor.settimeout(60)
            monitor.connect(self.monitor_path)
            stream = monitor.makefile("rw")
            stream.readline()
            for message in ({"execute": "qmp_capabilities"}, {"execute": request, "arguments": arguments}):
                stream.write(json.dumps(message) + "\n")
                stream.flush()
                # Events can arrive between a request and its reply.
                while True:
                    reply = self.read_reply(stream)
                    if "error" in reply:
                        raise TestFailure(f"QEMU refused {request}: {reply['error']['desc']}")
                    if "return" in reply:
                        break

    def press(self, *keys):
        """Press a key combination on the VM's keyboard."""
        self.ask_monitor("send-key", {"keys": [{"type": "qcode", "data": key} for key in keys]})

    def click(self, across, down):
        """Click a point, given as fractions of the screen's width and height."""
        # QEMU maps the whole screen to 0-32767 on both axes.
        for axis, position in (("x", across), ("y", down)):
            event = {"type": "abs", "data": {"axis": axis, "value": int(32767 * position)}}
            self.ask_monitor("input-send-event", {"events": [event]})
        for pressed in (True, False):
            event = {"type": "btn", "data": {"button": "left", "down": pressed}}
            self.ask_monitor("input-send-event", {"events": [event]})
            time.sleep(0.2)

    def click_installer(self):
        """Click the installer's title text, which reacts to no click.

        On NixOS 26.11, GNOME opens the installer behind the login overview and then
        gives it no keyboard input until the user clicks inside its window.
        """
        # GNOME centers the window, so this point is right of its sidebar at any
        # resolution.
        self.click(0.55, 0.31)

    def read_screen(self, label):
        """Save the VM's screen as `label` and return the text on it."""
        image = self.output / f"{self.name}-{label}.png"
        enlarged = self.output / "enlarged.png"
        self.ask_monitor("screendump", {"filename": str(image), "format": "png"})
        # Tesseract expects print resolution and misreads text at screen size.
        subprocess.run(
            ["magick", str(image), "-colorspace", "Gray", "-resize", "300%", str(enlarged)],
            check=True,
        )
        text = subprocess.run(
            ["tesseract", str(enlarged), "-", "--psm", "11"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        enlarged.unlink()
        return " ".join(text.split())

    def ask_shell(self, verb, value=""):
        """Read or set whether GNOME shows the overview. Return the status and output."""
        return self.run(
            "runuser -u nixos -- env XDG_RUNTIME_DIR=/run/user/$(id -u nixos) busctl --user"
            f" {verb} org.gnome.Shell /org/gnome/Shell org.gnome.Shell OverviewActive {value}"
        )

    def leave_overview(self):
        """Close the overview, which GNOME opens at login and which shrinks windows.

        Return True when it is closed, so that keys reach the installer.
        """
        try:
            status, active = self.ask_shell("get-property")
            if status != 0:
                return False
            if active == "b false":
                return True
            if self.desktop_ready_at is None:
                self.desktop_ready_at = time.monotonic() + DESKTOP_START_SECONDS
            if time.monotonic() >= self.desktop_ready_at:
                self.ask_shell("set-property", "b false")
        except OSError:
            # A busy guest can answer late. The caller tries again.
            pass
        return False

    def search_overview(self):
        """Search from the overview, as a user might. This can start other programs."""
        # The Super key would close an overview that is already open.
        self.ask_shell("set-property", "b true")
        time.sleep(3)
        self.press("n")
        time.sleep(SETTLE_SECONDS)
        if not SEARCH_RESULT.search(self.read_screen("overview-search")):
            raise TestFailure("the overview search showed no results, so the test could not check its traffic")

    def wait_for_text(self, pattern, label, deadline, retry_keys=None, retry_page=None):
        """Wait until the screen shows `pattern`.

        While the screen shows `retry_page`, click the installer and press
        `retry_keys` again, because the installer may miss a key press.
        """
        text = ""
        while time.monotonic() < deadline:
            self.require_running()
            overview_closed = self.leave_overview()
            text = self.read_screen(label)
            if pattern.search(text):
                return
            # In the overview, the same keys would start a search instead.
            if overview_closed and retry_page and retry_page.search(text):
                self.click_installer()
                self.press(*retry_keys)
            time.sleep(3)
        raise TestFailure(f"the {label} never appeared. The screen last showed: {text or '(no text)'}")


def send_canaries(machine):
    """Make the outside attempts that the traffic check must detect."""
    # Both attempts must fail, so their exit status means nothing.
    machine.run(
        f"nm-online --quiet --timeout 60; getent hosts {CANARY_NAME};"
        f" timeout 5 bash -c 'exec 3<>/dev/tcp/{CANARY_ADDRESS}/443'",
        180,
    )


def boot_to_installer(options, runtime_dir):
    offline = "-offline" in options.variant
    log(f"booting the ISO: {options.iso.name}")
    started = time.monotonic()
    deadline = started + options.timeout
    with GraphicalMachine(options, runtime_dir) as machine:
        machine.wait_for_agent(deadline)
        log(f"the live system answers after {time.monotonic() - started:.0f}s")
        if offline:
            send_canaries(machine)
            machine.wait_for_text(WELCOME_PAGE, "welcome-page", deadline)
            log(f"the installer window appeared after {time.monotonic() - started:.0f}s")
            machine.wait_for_text(LOCATION_PAGE, "location-page", deadline, ("alt", "n"), CHECKS_FINISHED)
            log("the installer accepted this machine and moved to its next page")
            time.sleep(SETTLE_SECONDS)
            machine.search_overview()
        else:
            machine.wait_for_text(PROXY_SCREEN, "proxy-screen", deadline)
            log(f"the Proxy screen appeared after {time.monotonic() - started:.0f}s")
    # A proxied installer may look for its proxy, so only report its traffic.
    report_traffic(machine.capture, "live desktop", enforce=offline)


def parse_options():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--variant", required=True)
    parser.add_argument("--iso", required=True, type=pathlib.Path)
    parser.add_argument("--firmware", required=True, type=pathlib.Path)
    parser.add_argument("--output", required=True, type=pathlib.Path)
    parser.add_argument("--accel", choices=["kvm", "tcg"], default="kvm")
    parser.add_argument("--memory", type=int, default=8192, help="MiB")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--timeout", type=int, default=600, help="seconds until the installer must appear")
    options = parser.parse_args()
    options.output = options.output.resolve()
    options.iso = options.iso.resolve()
    # Calamares requires a disk of at least 10 GB. The test never writes to it.
    options.disk_size = "60G"
    return options


def main():
    options = parse_options()
    if options.accel == "kvm" and not os.access("/dev/kvm", os.R_OK | os.W_OK):
        print("FAIL: this user cannot open /dev/kvm", file=sys.stderr)
        return 1
    result = "fail"
    with tempfile.TemporaryDirectory(prefix="vm-", dir="/tmp") as runtime_dir:
        try:
            isolate_network()
            prepare(options, runtime_dir)
            try:
                boot_to_installer(options, runtime_dir)
                result = "pass"
            finally:
                (options.output / "phases.json").write_text(json.dumps({"boot": result}))
        except (TestFailure, OSError) as failure:
            print(f"FAIL {options.variant}: {failure}\nLogs: {options.output}", file=sys.stderr)
            return 1
    (options.output / "disk.qcow2").unlink()
    log(f"PASS {options.variant}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
