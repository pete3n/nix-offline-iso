#!/usr/bin/env python3
"""Install a graphical ISO as a user would, by mouse and keyboard.

An offline ISO's VM reaches nothing. The test goes through each page of the
installer, then tests the result as vm_install.py does.

The proxied ISO's VM reaches only a cache proxy, which cache_proxy.py stands in
for. The test enters the proxy's URL in the Proxy screen, goes through each page
of the installer, and boots the result. It then logs in at the console, turns on
SSH and rebuilds, and adds a package with a second rebuild. It chooses "No
desktop", which keeps the download small. The proxied parts of the installer do
not depend on that choice.

The test reads the VM's screen to find what to click, and saves an image of
each page. Run it through `checks/run install`, which supplies the tools.
"""

import argparse
import csv
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time

import vm_install
from vm_boot import (
    CHECKS_FINISHED,
    LOCATION_PAGE,
    PROXY_SCREEN,
    WELCOME_PAGE,
    GraphicalMachine,
    send_canaries,
)
from vm_install import (
    BOOT_TIMEOUT,
    INSTALL_TIMEOUT,
    REBUILD_TIMEOUT,
    SHUTDOWN_TIMEOUT,
    TestFailure,
    finish_phase,
    isolate_network,
    log,
    outside_attempts,
    prepare,
    report_traffic,
    require_healthy,
)
from vm_proxied import PROXY_URL, check_traffic, report_requests, running_proxy

USER = "tester"
# The installer refuses weak passwords.
PASSWORD = "quartz7lantern4meadow"
MONITOR_TIMEOUT = 60
PAGE_TIMEOUT = 120
DESKTOP_TIMEOUT = 600
IMAGE_SCALE = 3
# Distances on the users page, as fractions of the screen's height and width.
FIELD_BELOW_LABEL = 0.031
REPEAT_FIELD_RIGHT = 0.16

PROXY_ANSWERED = re.compile(r"binary cache answered", re.IGNORECASE)
KEYBOARD_PAGE = re.compile(r"type here to test|keyboard model", re.IGNORECASE)
USERS_PAGE = re.compile(r"what is your name", re.IGNORECASE)
DESKTOP_PAGE = re.compile(r"\bplasma\b|\bpantheon\b", re.IGNORECASE)
NO_DESKTOP_CHOSEN = re.compile(r"minimal system|graphical user interface|great for servers", re.IGNORECASE)
UNFREE_PAGE = re.compile(r"allow unfree software", re.IGNORECASE)
PARTITION_PAGE = re.compile(r"erase disk|manual partitioning", re.IGNORECASE)
SUMMARY_PAGE = re.compile(r"overview of what will happen", re.IGNORECASE)
FINISHED_PAGE = re.compile(r"all done", re.IGNORECASE)
INSTALL_FAILED = re.compile(r"installation failed|installation has failed", re.IGNORECASE)
LOGIN_PROMPT = re.compile(r"\blogin:", re.IGNORECASE)

SHIFTED = dict(zip('~!@#$%^&*()_+{}|:"<>?', "`1234567890-=[]\\;',./", strict=True))
KEY_NAMES = {
    " ": "spc", "\n": "ret", "\t": "tab", "`": "grave_accent", "-": "minus", "=": "equal",
    "[": "bracket_left", "]": "bracket_right", "\\": "backslash", ";": "semicolon",
    "'": "apostrophe", ",": "comma", ".": "dot", "/": "slash",
}  # fmt: skip


def keys_for(character):
    """Return the keys that type a character on a US keyboard."""
    if character in SHIFTED:
        return ["shift", *keys_for(SHIFTED[character])]
    if character.isupper():
        return ["shift", character.lower()]
    return [KEY_NAMES.get(character, character)]


def plain(word):
    return re.sub(r"[^a-z0-9]", "", word.lower())


def find_phrase(table, phrase):
    """Find a phrase in Tesseract's word table. Return the centers of all matches."""
    wanted = [plain(word) for word in phrase.split()]
    lines = {}
    for row in csv.DictReader(table.splitlines(), delimiter="\t", quoting=csv.QUOTE_NONE):
        if row["level"] == "5" and plain(row["text"]):
            line = (row["block_num"], row["par_num"], row["line_num"])
            lines.setdefault(line, []).append(row)
    centers = []
    for words in lines.values():
        for start in range(len(words) - len(wanted) + 1):
            match = words[start : start + len(wanted)]
            if [plain(row["text"]) for row in match] != wanted:
                continue
            left = int(match[0]["left"])
            right = int(match[-1]["left"]) + int(match[-1]["width"])
            top = min(int(row["top"]) for row in match)
            bottom = max(int(row["top"]) + int(row["height"]) for row in match)
            centers.append(((left + right) / 2, (top + bottom) / 2))
    # Reading order, so that the caller can name the first or the last match.
    return sorted(centers, key=lambda center: (center[1], center[0]))


class InstallerMachine(GraphicalMachine):
    """A VM whose screen the test can search, click and type on."""

    def wait_for_monitor(self):
        """Wait until QEMU accepts requests. It creates its socket after it starts."""
        deadline = time.monotonic() + MONITOR_TIMEOUT
        while time.monotonic() < deadline:
            self.require_running()
            try:
                self.ask_monitor("query-status", {})
                return
            except OSError:
                time.sleep(0.5)
        raise TestFailure(f"QEMU did not accept requests within {MONITOR_TIMEOUT}s")

    def type_text(self, text):
        for character in text:
            keys = [{"type": "qcode", "data": key} for key in keys_for(character)]
            # QEMU holds each key for 100 ms by default and queues the rest.
            # The text would then arrive long after this function returns.
            self.ask_monitor("send-key", {"keys": keys, "hold-time": 10})
            time.sleep(0.05)

    def locate(self, phrase, choice=0):
        """Return a phrase's position as fractions of the screen, or None."""
        image = self.output / f"{self.name}-locate.png"
        enlarged = self.output / "enlarged.png"
        self.ask_monitor("screendump", {"filename": str(image), "format": "png"})
        subprocess.run(
            ["magick", str(image), "-colorspace", "Gray", "-resize", f"{IMAGE_SCALE * 100}%", str(enlarged)],
            check=True,
        )
        size = subprocess.run(
            ["magick", "identify", "-format", "%w %h", str(enlarged)], check=True, capture_output=True, text=True
        ).stdout
        table = subprocess.run(
            ["tesseract", str(enlarged), "-", "--psm", "11", "tsv"], check=True, capture_output=True, text=True
        ).stdout
        enlarged.unlink()
        # When a phrase is missing, this shows what Tesseract read instead.
        (self.output / f"{self.name}-locate.tsv").write_text(table)
        centers = find_phrase(table, phrase)
        if not centers:
            return None
        width, height = (int(number) for number in size.split())
        across, down = centers[choice]
        return across / width, down / height

    def click_text(self, phrase, choice=0, shift_right=0.0, shift_down=0.0, timeout=PAGE_TIMEOUT):
        """Click a phrase on the screen, or a point to the right of it or below it."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.require_running()
            if position := self.locate(phrase, choice):
                self.click(position[0] + shift_right, position[1] + shift_down)
                time.sleep(1)
                return
            time.sleep(2)
        raise TestFailure(f'the test found no "{phrase}" to click; see {self.name}-locate.png')

    def expect(self, pattern, label, timeout=PAGE_TIMEOUT):
        self.wait_for_text(pattern, label, time.monotonic() + timeout)

    def next_page(self, current, following, label):
        """Leave a page. Repeat the step while the screen still shows that page."""
        deadline = time.monotonic() + PAGE_TIMEOUT
        use_mouse = False
        while time.monotonic() < deadline:
            if use_mouse and (position := self.locate("Next", -1)):
                self.click(*position)
            else:
                self.press("alt", "n")
            # Some page elements may keep the shortcut to themselves.
            use_mouse = not use_mouse
            time.sleep(3)
            text = self.read_screen(label)
            if following.search(text):
                log(f"reached the {label}")
                return
            if not current.search(text):
                break
        self.expect(following, label)
        log(f"reached the {label}")


# ── Test phases ──


def pass_proxy_screen(machine):
    # The entry field lies right of its label.
    machine.click_text("Cache URL", shift_right=0.18)
    machine.press("ctrl", "a")
    machine.type_text(PROXY_URL)
    # Enter starts the connection test. The screen ignores it while it still
    # tests the default URL.
    deadline = time.monotonic() + PAGE_TIMEOUT
    while not PROXY_ANSWERED.search(text := machine.read_screen("proxy-answered")):
        if time.monotonic() > deadline:
            raise TestFailure(f"the Proxy screen did not accept the proxy: {text}")
        machine.press("ret")
        time.sleep(3)
    machine.click_text("Continue", -1)
    log("the Proxy screen accepted the proxy")


def fill_users_page(machine):
    # One password then serves both accounts, and the page hides the second pair.
    machine.click_text("Use the same password")
    # Tesseract misses the pale hints inside the empty fields, so find each field
    # from the label above it. The full name also fills in the login name.
    machine.click_text("What is your name", shift_down=FIELD_BELOW_LABEL)
    machine.type_text(USER)
    password_label = "Choose a password to keep"
    machine.click_text(password_label, shift_down=FIELD_BELOW_LABEL)
    machine.type_text(PASSWORD)
    machine.click_text(password_label, shift_right=REPEAT_FIELD_RIGHT, shift_down=FIELD_BELOW_LABEL)
    machine.type_text(PASSWORD)
    time.sleep(2)
    machine.read_screen("users-page-filled")


def choose_no_desktop(machine):
    # The list is longer than the window, and this choice comes last.
    machine.click_text("Plasma")
    machine.press("end")
    machine.expect(NO_DESKTOP_CHOSEN, "no-desktop")


def go_through_pages(machine, offline):
    deadline = time.monotonic() + 2 * PAGE_TIMEOUT
    machine.wait_for_text(WELCOME_PAGE, "welcome-page", deadline)
    machine.wait_for_text(LOCATION_PAGE, "location-page", deadline, ("alt", "n"), CHECKS_FINISHED)
    log("reached the location-page")
    machine.next_page(LOCATION_PAGE, KEYBOARD_PAGE, "keyboard-page")
    if offline:
        # The baked configuration replaces the pages in between.
        machine.next_page(KEYBOARD_PAGE, PARTITION_PAGE, "partition-page")
    else:
        machine.next_page(KEYBOARD_PAGE, USERS_PAGE, "users-page")
        fill_users_page(machine)
        machine.next_page(USERS_PAGE, DESKTOP_PAGE, "desktop-page")
        choose_no_desktop(machine)
        machine.next_page(NO_DESKTOP_CHOSEN, UNFREE_PAGE, "unfree-page")
        machine.next_page(UNFREE_PAGE, PARTITION_PAGE, "partition-page")
    machine.click_text("Erase disk")
    machine.next_page(PARTITION_PAGE, SUMMARY_PAGE, "summary-page")


def wait_for_install(machine):
    """Press Install, then wait for the installer to finish or fail."""
    started = time.monotonic()
    while time.monotonic() < started + INSTALL_TIMEOUT:
        machine.require_running()
        text = machine.read_screen("install-page")
        if INSTALL_FAILED.search(text):
            raise TestFailure(f"the installer failed: {text}")
        if FINISHED_PAGE.search(text):
            log(f"installed in {time.monotonic() - started:.0f}s")
            return
        if SUMMARY_PAGE.search(text):
            machine.press("alt", "i")
        time.sleep(5)
    raise TestFailure(f"the installer did not finish within {INSTALL_TIMEOUT}s")


def save_installer_log(machine):
    """Save the installer's own log. A failure here must not hide the real one."""
    try:
        _status, text = machine.run("find /home /root -name session.log -exec cat {} +", 60)
        (machine.output / "calamares.log").write_text(text)
    except (TestFailure, OSError) as failure:
        log(f"could not save the installer's log: {failure}")


def install_from_desktop(options, runtime_dir, offline):
    log(f"booting the ISO: {options.iso.name}")
    options.phases["install"] = "fail"
    with InstallerMachine(options, runtime_dir) as machine:
        deadline = time.monotonic() + DESKTOP_TIMEOUT
        machine.wait_for_agent(deadline)
        if offline:
            send_canaries(machine)
            machine.wait_for_text(WELCOME_PAGE, "welcome-page", deadline)
        else:
            machine.wait_for_text(PROXY_SCREEN, "proxy-screen", deadline)
        try:
            if not offline:
                pass_proxy_screen(machine)
            go_through_pages(machine, offline)
            log("installing (takes several minutes)")
            wait_for_install(machine)
        finally:
            save_installer_log(machine)
        # The agent stops during shutdown, so a missing reply means nothing.
        try:
            machine.ask_agent("guest-shutdown")
        except OSError:
            pass
        try:
            machine.process.wait(timeout=SHUTDOWN_TIMEOUT)
        except subprocess.TimeoutExpired:
            raise TestFailure("the live system did not power off") from None
    if offline:
        report_traffic(machine.capture, "live desktop", enforce=True)
        return
    # The proxied ISO's live desktop is the stock one, which looks for the internet by itself.
    for attempt, count in sorted(outside_attempts(machine.capture).items()):
        log(f"live desktop traffic, outside attempt: {attempt} ({count}x)")


def log_in_at_console(machine):
    """Log in, turn on SSH for later steps, and rebuild."""
    deadline = time.monotonic() + BOOT_TIMEOUT
    while not LOGIN_PROMPT.search(machine.read_screen("login-prompt")):
        machine.require_running()
        if time.monotonic() > deadline:
            raise TestFailure("the installed system showed no login prompt; see installed-system-login-prompt.png")
        time.sleep(3)
    ssh_settings = 'services.openssh = { enable = true; settings.PermitRootLogin = "yes"; };'
    for line in (
        USER,
        PASSWORD,
        f"sudo sed -i 's|# services.openssh.enable = true;|{ssh_settings}|' /etc/nixos/configuration.nix",
        PASSWORD,
        "sudo nixos-rebuild switch",
    ):
        machine.type_text(f"{line}\n")
        time.sleep(5)
        machine.read_screen("console")


def wait_for_rebuilt_ssh(machine):
    started = time.monotonic()
    while time.monotonic() < started + REBUILD_TIMEOUT:
        machine.require_running()
        machine.read_screen("console")
        try:
            if machine.ssh("true", 20)[0] == 0:
                log(f"the first rebuild turned on SSH after {time.monotonic() - started:.0f}s")
                return
        except TestFailure:
            pass
        time.sleep(5)
    raise TestFailure("the first rebuild did not turn on SSH; see installed-system-console.png")


def check_proxied_system(options, runtime_dir):
    log("booting the installed system from its disk")
    with InstallerMachine(options, runtime_dir, "installed-system", PASSWORD, from_iso=False) as machine:
        machine.wait_for_monitor()
        log_in_at_console(machine)
        wait_for_rebuilt_ssh(machine)
        # SSH starts before the first rebuild has finished.
        machine.must("while pgrep -f '[n]ixos-rebuild|[s]witch-to-configuration'; do sleep 1; done", 180)
        machine.must('test ! -e /iso && readlink -f "$(findmnt --noheadings --output SOURCE /)" | grep -q ^/dev/vda')
        machine.ssh(
            "grep . /etc/nix/nix.conf; cat /etc/nixos/configuration.nix",
            60,
            log_name="nix-settings.log",
        )
        machine.must(f"grep '^substituters = ' /etc/nix/nix.conf | grep -qF '{PROXY_URL}'")
        require_healthy(machine, "after the first rebuild")

        log("adding a package and rebuilding through the proxy")
        machine.must(
            "sed -i 's|^  # List services that you want to enable:|  environment.systemPackages = [ pkgs.hello ];|'"
            " /etc/nixos/configuration.nix && grep -q pkgs.hello /etc/nixos/configuration.nix"
            " && ! ls -d /nix/store/*-hello-[0-9]*"
        )
        machine.must("nixos-rebuild switch", REBUILD_TIMEOUT, log_name="rebuild.log")
        machine.must("/run/current-system/sw/bin/hello")
        require_healthy(machine, "after the second rebuild")
        log("the rebuild took effect")
        machine.power_off()
    check_traffic(machine.capture, "installed system")


def test_offline(options, runtime_dir):
    isolate_network()
    prepare(options, runtime_dir)
    install_from_desktop(options, runtime_dir, offline=True)
    vm_install.check_installed_system(options, runtime_dir)


def test_proxied(options, runtime_dir):
    inputs_dir = options.proxy_store / "inputs"
    inputs_dir.mkdir(parents=True, exist_ok=True)
    with running_proxy(options, inputs_dir):
        prepare(options, runtime_dir)
        install_from_desktop(options, runtime_dir, offline=False)
        check_proxied_system(options, runtime_dir)
        report_requests(options.output / "proxy-requests.log")
        finish_phase(options, "install")


def parse_options():
    cache_home = pathlib.Path(os.environ.get("XDG_CACHE_HOME") or pathlib.Path.home() / ".cache")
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
    # Stays empty until a VM starts. vm_boot.py records whether the ISO boots.
    options.phases = {}
    return options


def main():
    options = parse_options()
    if options.accel == "kvm" and not os.access("/dev/kvm", os.R_OK | os.W_OK):
        print("FAIL: this user cannot open /dev/kvm", file=sys.stderr)
        return 1
    options.output.mkdir(parents=True, exist_ok=True)
    # Results from an earlier run would pass for ones from this run.
    for pattern in ("*.log", "*.png", "*.tsv"):
        for old_result in options.output.glob(pattern):
            old_result.unlink()
    with tempfile.TemporaryDirectory(prefix="vm-", dir="/tmp") as runtime_dir:
        try:
            try:
                if "-offline" in options.variant:
                    test_offline(options, runtime_dir)
                else:
                    test_proxied(options, runtime_dir)
            finally:
                if options.phases:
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
