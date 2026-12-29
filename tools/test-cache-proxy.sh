#!/usr/bin/env bash
# Tests the stand-in cache proxy that checks/vm_proxied.py gives its VM. A
# stand-in for cache.nixos.org replaces the internet. Needs python3, and nix to
# check that Nix accepts the inputs that the proxy serves.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)

PYTHONDONTWRITEBYTECODE=1 python3 - "$repo_root/checks" <<'PYEOF'
import hashlib
import http.client
import http.server
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import types
import unittest.mock

checks = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(checks))
import cache_proxy
import vm_install
import vm_proxied

HELD = "/" + "a" * 32 + ".narinfo"
MISSING = "/" + "b" * 32 + ".narinfo"
BROKEN = "/nar/broken.nar.xz"
NAR = "/nar/whole.nar.xz"
upstream_requests = []


class Upstream(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        upstream_requests.append(self.path)
        body = b"content of " + self.path.encode()
        if self.path == MISSING:
            self.send_error(404)
            return
        self.send_response(200)
        # A dropped connection must not leave half a file in the store.
        self.send_header("Content-Length", str(len(body) + (9 if self.path == BROKEN else 0)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_arguments):
        pass


def check(description, actual, expected):
    if actual != expected:
        sys.exit(f"FAIL: {description}: got {actual!r}, expected {expected!r}")
    print(f"ok: {description}")


with tempfile.TemporaryDirectory() as work_name:
    work = pathlib.Path(work_name)
    inputs = work / "inputs"
    inputs.mkdir()
    (inputs / "file").write_text("an input")
    (work / "secret").write_text("not an input")

    upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
    threading.Thread(target=upstream.serve_forever, daemon=True).start()

    # Start the proxy as the VM test does: a separate process gets the listener.
    ours, theirs = socket.socketpair()
    proxy = subprocess.Popen(
        [
            sys.executable, "-B", str(checks / "cache_proxy.py"),
            "--control-fd", str(theirs.fileno()),
            "--inputs", str(inputs),
            "--downloads", str(work / "downloads"),
            "--request-log", str(work / "requests.log"),
            "--upstream", f"http://127.0.0.1:{upstream.server_port}",
        ],
        pass_fds=[theirs.fileno()],
        stderr=subprocess.DEVNULL,
    )  # fmt: skip
    theirs.close()
    listener = socket.create_server(("127.0.0.1", 0))
    port = listener.getsockname()[1]
    socket.send_fds(ours, [b"x"], [listener.fileno()])
    listener.close()

    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=20)

    def ask(path, method="GET"):
        # One connection carries every request, as Nix does it.
        connection.request(method, path)
        reply = connection.getresponse()
        return reply.status, reply.read()

    check("passes a request on", ask(HELD), (200, b"content of " + HELD.encode()))
    check("answers again from its store", ask(HELD), (200, b"content of " + HELD.encode()))
    check("asked upstream only once", upstream_requests.count(HELD), 1)
    check("passes a missing path on", ask(MISSING), (404, b""))
    check("asks again for a missing path", (ask(MISSING)[0], upstream_requests.count(MISSING)), (404, 2))
    check("passes a package on", ask(NAR)[0], 200)
    check("answers HEAD without a body", ask(NAR, "HEAD"), (200, b""))
    check("refuses a broken download", ask(BROKEN)[0], 502)
    leftovers = [path.name for path in (work / "downloads" / "nar").iterdir()]
    check("stores no broken download", leftovers, ["whole.nar.xz"])
    check("serves an input", ask("/inputs/file"), (200, b"an input"))
    for path in ("/inputs/../secret", "/inputs/..", "/etc/passwd", "http://example.org/", "/nar/../x"):
        if ask(path)[0] not in (403, 404):
            sys.exit(f"FAIL: served {path}")
    print("ok: refuses other paths")

    check("logs each request", (work / "requests.log").read_text().splitlines()[0], f"200 fetched {len(HELD) + 11} GET {HELD}")
    try:
        vm_proxied.report_requests(work / "requests.log")
    except vm_install.TestFailure:
        print("ok: reports a request that the proxy could not serve")
    else:
        sys.exit("FAIL: the summary missed the failed requests")

    # ── Nix must accept a rewritten lock and take the inputs from the proxy ──
    vm_proxied.PROXY_URL = f"http://127.0.0.1:{port}"
    tree = work / "tree"
    (tree / "folder").mkdir(parents=True)
    (tree / "default.nix").write_text('"from the tree"')
    (tree / "folder" / "script").write_text("#!/bin/sh\n")
    (tree / "folder" / "script").chmod(0o755)
    (tree / "link").symlink_to("folder/script")
    # The store links identical files together, so an input can hold links.
    (tree / "twin").write_text("same content")
    os.link(tree / "twin", tree / "other-twin")
    single = work / "single"
    single.write_text("a single file")

    settings = ["--extra-experimental-features", "nix-command flakes", "--store", str(work / "store")]

    def nix(*arguments):
        environment = dict(os.environ, HOME=str(work), XDG_CACHE_HOME=str(work / "cache"))
        run = subprocess.run(["nix", *settings, *arguments], env=environment, capture_output=True, text=True)
        if run.returncode != 0:
            sys.exit(f"FAIL: nix {arguments[0]}:\n{run.stderr}")
        return run.stdout.strip()

    revision = hashlib.sha1(b"any").hexdigest()
    lock = {
        "nodes": {
            "root": {"inputs": {"tree": "tree", "single": "single"}},
            "tree": {
                "flake": False,
                "locked": {
                    "lastModified": 1700000000, "narHash": nix("hash", "path", str(tree)),
                    "owner": "example", "repo": "tree", "rev": revision, "type": "github",
                },
                "original": {"owner": "example", "repo": "tree", "type": "github"},
            },
            "single": {
                "flake": False,
                "locked": {
                    "narHash": nix("hash", "path", str(single)),
                    "type": "file", "url": "https://example.org/single",
                },
                "original": {"type": "file", "url": "https://example.org/single"},
            },
        },
        "root": "root",
        "version": 7,
    }  # fmt: skip
    vm_proxied.prepare_inputs(lock, {"tree": str(tree), "single": str(single)}, inputs)
    flake = work / "flake"
    flake.mkdir()
    (flake / "flake.lock").write_text(json.dumps(lock))
    (flake / "flake.nix").write_text("""{
  inputs.tree = { url = "github:example/tree"; flake = false; };
  inputs.single = { url = "file+https://example.org/single"; flake = false; };
  outputs = { tree, single, ... }: {
    answer = [ (import tree) tree.rev tree.lastModified (builtins.readFile single) ];
  };
}""")
    answer = json.loads(nix("eval", "--json", "--no-write-lock-file", f"path:{flake}#answer"))
    check("Nix takes locked inputs from the proxy", answer, ["from the tree", revision, 1700000000, "a single file"])

    # ── Walk through the VM steps with a stand-in machine ──
    # It rejects calls that the real Machine would reject. Without this, only a
    # long VM run finds such a mistake.
    machine_class = unittest.mock.create_autospec(vm_install.Machine)
    machine = machine_class.return_value
    machine.__enter__.return_value = machine
    machine.capture = work / "unused.pcap"
    machine.ssh.return_value = (0, "")
    machine.must.side_effect = lambda command, *_arguments, **_options: (
        "/etc/zoneinfo/America/Chicago" if "localtime" in command else ""
    )
    (work / "install.log").write_text("no complaint")
    options = types.SimpleNamespace(iso=work / "test.iso", output=work, phases={})
    with (
        unittest.mock.patch.object(vm_proxied, "Machine", machine_class),
        unittest.mock.patch.object(vm_proxied, "check_traffic", autospec=True),
        unittest.mock.patch.object(vm_proxied, "require_healthy", autospec=True),
    ):
        vm_proxied.install_through_proxy(options, str(work), vm_proxied.TARGET)
        vm_proxied.check_installed_system(options, str(work))
    check("the VM steps call the machine correctly", options.phases, {"boot": "pass", "install": "fail"})

    # The rebuild step edits the example configuration, which may change.
    edit_command = next(call.args[0] for call in machine.must.call_args_list if "tmux hello" in call.args[0])
    etc_nixos = work / "etc-nixos"
    shutil.copytree(vm_proxied.TARGET, etc_nixos)
    edit_command = edit_command.split(" && ! ls")[0].replace("/etc/nixos", str(etc_nixos))
    check("the rebuild step can edit the example", subprocess.run(["bash", "-c", edit_command]).returncode, 0)

    ours.close()
    check("the proxy stops with the test", proxy.wait(timeout=20), 0)
PYEOF
echo "PASS: the stand-in cache proxy"
