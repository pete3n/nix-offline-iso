#!/usr/bin/env python3
"""Record local test results and draw the README's status badges.

GitHub's runners cannot build the offline ISOs, so `checks/run build`, `boot`
and `install` record their results in checks/status/. Each result stores a
fingerprint of the sources it tested. When those sources change, the badge
turns to "stale" until someone repeats the test, so an old pass cannot vouch
for new code.

    status.py record VARIANT CHECK=RESULT...
    status.py record VARIANT --phases FILE
    status.py badges      redraw every badge; exit 1 if any badge changed
"""

import datetime
import hashlib
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
STATUS = ROOT / "checks" / "status"
CHECKS = ("build", "boot", "install", "rebuild")
VARIANTS = (
    "nixos-cli-offline",
    "nixos-cli-offline-channels",
    "nixos-graphical-offline",
    "nixos-graphical-offline-channels",
    "nixos-graphical-proxied",
    "determinate-cli-offline",
    "determinate-cli-proxied",
)
COLORS = {
    "passing": "#2ea043",
    "failing": "#cf222e",
    "stale": "#9a6700",
    "not tested": "#6e7781",
}


def fingerprint(variant, check):
    """Hash the sources that can change this result."""
    folder = f"variants/{variant.removesuffix('-channels')}"
    paths = ["flake.nix", "flake.lock", "nix", "cli", "calamares", folder]
    if check != "build":
        # A repaired test must run again before its result counts.
        paths.append("checks/vm_install.py")
    if check == "boot" and "-graphical-" in variant:
        paths.append("checks/vm_boot.py")
    if check in ("boot", "install") and variant == "determinate-cli-proxied":
        # Its test installs the offline ISO's example target through a proxy.
        paths += ["checks/vm_proxied.py", "checks/cache_proxy.py", "checks/lock_sources.nix"]
        paths.append("variants/determinate-cli-offline/configs/flake")
    if check in ("install", "rebuild") and "-graphical-" in variant:
        paths += ["checks/vm_graphical_install.py", "checks/vm_boot.py", "checks/vm_proxied.py"]
        paths.append("checks/cache_proxy.py")
    listing = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *paths],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    digest = hashlib.sha256()
    for name in sorted(set(listing.split("\0")) - {""}):
        source = ROOT / name
        if name.endswith(".md") or not source.is_file():
            continue
        digest.update(name.encode() + b"\0" + hashlib.sha256(source.read_bytes()).digest())
    return digest.hexdigest()[:16]


def read_record(variant):
    path = STATUS / f"{variant}.json"
    return json.loads(path.read_text()) if path.exists() else {}


def nixpkgs_commit():
    lock = json.loads((ROOT / "flake.lock").read_text())
    node = lock["nodes"][lock["root"]]["inputs"]["nixpkgs"]
    return lock["nodes"][node]["locked"]["rev"]


def record(variant, results):
    entries = read_record(variant)
    for check, result in results.items():
        if check not in CHECKS or result not in ("pass", "fail"):
            sys.exit(f"status: not a check result: {check}={result}")
        entries[check] = {
            "result": result,
            "date": datetime.datetime.now(datetime.UTC).date().isoformat(),
            "nixpkgs": nixpkgs_commit(),
            "sources": fingerprint(variant, check),
        }
    STATUS.mkdir(exist_ok=True)
    (STATUS / f"{variant}.json").write_text(json.dumps(entries, indent=2, sort_keys=True) + "\n")
    draw(variant)


def state(variant, check, entries):
    entry = entries.get(check)
    if entry is None:
        return "not tested"
    if entry["sources"] != fingerprint(variant, check):
        return "stale"
    return "passing" if entry["result"] == "pass" else "failing"


def badge(label, message):
    """Return an SVG in the style of GitHub's own workflow badges."""
    label_width = 7 * len(label) + 12
    message_width = 7 * len(message) + 12
    width = label_width + message_width
    return f"""<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="20"
     role="img" aria-label="{label}: {message}">
  <title>{label}: {message}</title>
  <clipPath id="corners"><rect width="{width}" height="20" rx="3"/></clipPath>
  <g clip-path="url(#corners)">
    <rect width="{label_width}" height="20" fill="#444d56"/>
    <rect x="{label_width}" width="{message_width}" height="20" fill="{COLORS[message]}"/>
  </g>
  <g fill="#fff" text-anchor="middle" font-family="Verdana,DejaVu Sans,sans-serif" font-size="11">
    <text x="{label_width / 2}" y="14">{label}</text>
    <text x="{label_width + message_width / 2}" y="14">{message}</text>
  </g>
</svg>
"""


def draw(variant):
    """Write the variant's badges. Return the names of those that changed."""
    entries = read_record(variant)
    changed = []
    for check in CHECKS:
        # The proxied contract promises no offline rebuild.
        if check == "rebuild" and variant.endswith("-proxied"):
            continue
        path = STATUS / f"{variant}-{check}.svg"
        message = state(variant, check, entries)
        image = badge(check, message)
        if not path.exists() or path.read_text() != image:
            path.write_text(image)
            changed.append(f"{path.relative_to(ROOT)}: {message}")
    return changed


def main(arguments):
    if arguments == ["badges"]:
        STATUS.mkdir(exist_ok=True)
        changed = [line for variant in VARIANTS for line in draw(variant)]
        print("\n".join(changed) or "every badge is current")
        return 1 if changed else 0
    if len(arguments) >= 3 and arguments[0] == "record" and arguments[1] in VARIANTS:
        if arguments[2] == "--phases":
            results = json.loads(pathlib.Path(arguments[3]).read_text())
        else:
            results = dict(argument.split("=", 1) for argument in arguments[2:])
        record(arguments[1], results)
        return 0
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
