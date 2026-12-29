#!/usr/bin/env bash
# Tests how checks/vm_graphical_install.py drives the installer. A simulated
# installer replaces the VM, so this finds mistakes that would otherwise need
# a long VM run. It cannot tell whether the real pages still look the same.
# Needs python3 only.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)

PYTHONDONTWRITEBYTECODE=1 python3 - "$repo_root/checks" <<'PYEOF'
import pathlib
import subprocess
import sys
import tempfile
import types
import unittest.mock

sys.path.insert(0, sys.argv[1])
import vm_graphical_install as install
from vm_install import TestFailure

# Nothing here needs to wait. Time passes only while the code sleeps.
clock = types.SimpleNamespace(now=0.0)
clock.monotonic = lambda: clock.now
clock.monotonic_ns = lambda: int(clock.now * 1e9)
clock.sleep = lambda seconds: setattr(clock, "now", clock.now + seconds)
install.time = clock
sys.modules["vm_boot"].time = clock


def check(description, actual, expected):
    if actual != expected:
        sys.exit(f"FAIL: {description}: got {actual!r}, expected {expected!r}")
    print(f"ok: {description}")


# ── Keyboard and screen helpers ──
check("types a small letter", install.keys_for("a"), ["a"])
check("types a capital letter", install.keys_for("A"), ["shift", "a"])
check("types a colon", install.keys_for(":"), ["shift", "semicolon"])
check("types a quote", install.keys_for('"'), ["shift", "apostrophe"])
check("types Enter", install.keys_for("\n"), ["ret"])

HEADER = "level page_num block_num par_num line_num word_num left top width height conf text".split()


def table(*words):
    rows = ["\t".join(HEADER)]
    for line, left, top, text in words:
        rows.append("\t".join(map(str, (5, 1, 1, 1, line, 1, left, top, 100, 20, 90, text))))
    return "\n".join(rows)


words = table((1, 0, 0, "Erase"), (2, 0, 100, "Erase"), (2, 200, 100, "disk"), (3, 0, 300, '"Erase'), (3, 200, 300, "DISK."))
check("finds a phrase within one line", install.find_phrase(words, "Erase disk"), [(150.0, 110.0), (150.0, 310.0)])
check("reports a missing phrase", install.find_phrase(words, "Manual"), [])


# ── The simulated installer ──
# The users page on a 1280x800 screen, measured from a real one: the center of
# each text, and the left, top, right and bottom edges of each field.
USERS_TEXTS = {
    "What is your name": (361, 215),
    # The test looks for only the start of this label.
    "Choose a password to keep": (389, 333),
    "Use the same password": (398, 417),
}
USERS_FIELDS = {
    "name": (305, 229, 505, 251),
    "password": (305, 347, 505, 369),
    "repeat": (511, 347, 711, 369),
}


class Installer(install.InstallerMachine):
    """Shows one page at a time and reacts to the test's keys and clicks."""

    pages = [
        ("proxy", "How should this install reach its packages? Cache URL: Continue"),
        ("welcome", "Welcome to the NixOS installer. This program will ask you some questions"),
        ("location", "Region: America Zone: New York"),
        ("keyboard", "Keyboard Model: Type here to test your keyboard"),
        ("users", "What is your name? Use the same password for the administrator account."),
        ("desktop", "GNOME Plasma Xfce Pantheon"),
        ("unfree", "Allow unfree software"),
        ("partition", "Erase disk Manual partitioning"),
        ("summary", "This is an overview of what will happen once you start"),
        ("installing", "Declarative Reliable Reproducible"),
        ("finished", "All done. NixOS has been installed on your computer."),
    ]

    def __init__(self, output, ignored_shortcut=None, outcome=None, offline=False):
        if offline:
            removed = ("proxy", "users", "desktop", "unfree")
            self.pages = [page for page in self.pages if page[0] not in removed]
        self.output = output
        self.name = "simulated"
        self.page = 0
        self.typed = ""
        self.fields = dict.fromkeys(USERS_FIELDS, "")
        self.focus = None
        self.same_password = False
        self.clicked = []
        self.found = None
        self.extra = ""
        self.ignored_shortcut = ignored_shortcut
        self.outcome = outcome
        # The Proxy screen ignores Enter while it tests the default URL.
        self.busy_until = clock.now + 5

    def current(self):
        return self.pages[self.page][0]

    def require_running(self):
        pass

    def leave_overview(self):
        return True

    def read_screen(self, label):
        if self.current() == "installing":
            if self.outcome:
                return self.outcome
            self.page += 1
        return f"{self.pages[self.page][1]} {self.extra}"

    def locate(self, phrase, choice=0):
        if self.current() == "users" and phrase in USERS_TEXTS:
            self.found = phrase
            across, down = USERS_TEXTS[phrase]
            return across / 1280, down / 800
        visible = f"{self.pages[self.page][1]} Next Back".lower()
        if phrase.lower() not in visible:
            return None
        self.found = phrase
        return 0.5, 0.5

    def click(self, across, down):
        self.clicked.append((self.current(), self.found))
        if self.current() == "users":
            self.focus = None
            for field, (left, top, right, bottom) in USERS_FIELDS.items():
                if left < across * 1280 < right and top < down * 800 < bottom:
                    self.focus = field
            if self.found == "Use the same password" and self.focus is None:
                self.same_password = not self.same_password
        if self.found == "Next":
            self.advance()
        elif self.found == "Continue" and self.extra:
            self.advance()

    def advance(self):
        self.page += 1
        self.extra = ""

    def ready_to_leave(self):
        page = self.current()
        if page == "users":
            filled = {"name": install.USER, "password": install.PASSWORD, "repeat": install.PASSWORD}
            return self.same_password and self.fields == filled
        if page == "desktop":
            return "minimal system" in self.extra
        if page == "partition":
            return ("partition", "Erase disk") in self.clicked
        return page not in ("proxy", "summary", "installing", "finished")

    def ask_monitor(self, request, arguments):
        keys = [key["data"] for key in arguments.get("keys", [])]
        page = self.current()
        if "hold-time" in arguments:
            names = {tuple(install.keys_for(character)): character for character in map(chr, range(32, 127))}
            self.typed += names[tuple(keys)]
            if page == "users" and self.focus:
                self.fields[self.focus] += names[tuple(keys)]
        elif keys == ["ret"] and page == "proxy" and clock.now > self.busy_until:
            if self.typed.endswith(install.PROXY_URL):
                self.extra = "Nix binary cache answered"
        elif keys == ["alt", "n"] and page != self.ignored_shortcut and self.ready_to_leave():
            self.advance()
        elif keys == ["alt", "i"] and page == "summary":
            self.advance()
        elif keys == ["end"] and page == "desktop":
            self.extra = "A minimal system without a graphical user interface"


def walk(offline=False, **behaviour):
    with tempfile.TemporaryDirectory() as folder:
        machine = Installer(pathlib.Path(folder), offline=offline, **behaviour)
        if not offline:
            install.pass_proxy_screen(machine)
        install.go_through_pages(machine, offline)
        install.wait_for_install(machine)
        return machine


check("reaches the end of the installer", walk().current(), "finished")
check("reaches the end of an offline installer", walk(offline=True).current(), "finished")
machine = walk(ignored_shortcut="unfree")
check("uses the mouse when a page ignores the shortcut", ("unfree", "Next") in machine.clicked, True)
for description, behaviour in {
    "reports a failed install": {"outcome": "Installation Failed: nixos-install failed"},
    "gives up on an install that never ends": {"outcome": "Reliable"},
}.items():
    try:
        walk(**behaviour)
    except TestFailure:
        print(f"ok: {description}")
    else:
        sys.exit(f"FAIL: did not notice: {description}")

# ── The installed system ──
# The stand-in rejects calls that the real machine would reject.
machine_class = unittest.mock.create_autospec(install.InstallerMachine)
machine = machine_class.return_value
machine.__enter__.return_value = machine
machine.read_screen.return_value = "nixos login:"
machine.ssh.return_value = (0, "")
machine.capture = "unused"
with (
    unittest.mock.patch.object(install, "InstallerMachine", machine_class),
    unittest.mock.patch.object(install, "check_traffic", autospec=True),
    unittest.mock.patch.object(install, "require_healthy", autospec=True),
):
    install.check_proxied_system(types.SimpleNamespace(), "unused")
print("ok: the installed-system steps call the machine correctly")

vm_install = install.vm_install
for variant, expected in {
    "nixos-graphical-offline": "nixos-rebuild switch --flake /etc/nixos#nixos",
    "nixos-graphical-offline-channels": "nixos-rebuild switch",
}.items():
    offline_class = unittest.mock.create_autospec(vm_install.Machine)
    offline_machine = offline_class.return_value
    offline_machine.__enter__.return_value = offline_machine
    offline_machine.ssh.return_value = (0, "")
    offline_machine.must.return_value = "/etc/zoneinfo/America/Chicago"
    offline_machine.capture = "unused"
    options = types.SimpleNamespace(variant=variant, slim=False, phases={"install": "fail"})
    with (
        unittest.mock.patch.object(vm_install, "Machine", offline_class),
        unittest.mock.patch.object(vm_install, "report_traffic", autospec=True),
    ):
        vm_install.check_installed_system(options, "unused")
    commands = [call.args[0] for call in offline_machine.must.call_args_list]
    rebuild = next(command for command in commands if "nixos-rebuild" in command)
    collect = commands.index("nix-collect-garbage")
    check(f"collects garbage before {variant} rebuilds", collect < commands.index(rebuild), True)
    check(f"compiles on {variant}", any("offlineIsoTest" in command for command in commands), True)
    check(f"rebuilds {variant} offline", rebuild, f"NIX_CONFIG='substituters =' {expected}")
    check(f"records both results for {variant}", options.phases, {"install": "pass", "rebuild": "pass"})

first_calls = [call[0] for call in machine.method_calls]
check("waits for QEMU before it reads the screen", first_calls[0], "wait_for_monitor")


class SlowMonitor(install.InstallerMachine):
    """QEMU creates its socket only after a while."""

    def __init__(self, ready_after):
        self.ready_at = clock.now + ready_after

    def require_running(self):
        pass

    def ask_monitor(self, request, arguments):
        if clock.now < self.ready_at:
            raise FileNotFoundError(2, "No such file or directory")


SlowMonitor(ready_after=5).wait_for_monitor()
print("ok: waits for QEMU's socket")
try:
    SlowMonitor(ready_after=1e6).wait_for_monitor()
except TestFailure:
    print("ok: gives up on a socket that never appears")
else:
    sys.exit("FAIL: did not notice a socket that never appears")

# Both edits must match the text that the installer generates.
template = """{ config, pkgs, ... }:
{
  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;
}
"""
typed = [call.args[0] for call in machine.type_text.call_args_list]
edits = [
    next(line for line in typed if "openssh" in line).removeprefix("sudo "),
    next(call.args[0] for call in machine.must.call_args_list if "pkgs.hello" in call.args[0]).split(" && ")[0],
]
with tempfile.TemporaryDirectory() as folder:
    configuration = pathlib.Path(folder, "configuration.nix")
    configuration.write_text(template)
    for edit in edits:
        subprocess.run(["bash", "-c", edit.replace("/etc/nixos/configuration.nix", str(configuration))], check=True)
    result = configuration.read_text()
check("turns on SSH", '\n  services.openssh = { enable = true; settings.PermitRootLogin = "yes"; };\n' in result, True)
check("adds a package", "\n  environment.systemPackages = [ pkgs.hello ];\n" in result, True)
PYEOF
echo "PASS: the graphical install steps"
