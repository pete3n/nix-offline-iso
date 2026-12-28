#!/usr/bin/env python3
"""A pass-through Nix cache proxy, which stands in for a filtering LAN proxy.

It forwards binary cache requests to cache.nixos.org, keeps what it downloads,
serves the flake inputs that a test prepared, and refuses everything else. It
logs each request, so a test can show what an install needs from its proxy.

vm_proxied.py starts it outside the VM's private network namespace, where the
internet is reachable, and hands it a listening socket made inside, where the
VM is. The proxy is then the VM's only way out.
"""

import argparse
import http.server
import pathlib
import re
import shutil
import socket
import socketserver
import sys
import tempfile
import threading
import urllib.error
import urllib.request

UPSTREAM = "https://cache.nixos.org"
CACHE_PATH = re.compile(r"/(nix-cache-info|[0-9a-z]{32}\.narinfo|nar/[0-9A-Za-z.+_-]+)")
INPUT_PATH = re.compile(r"/inputs/([0-9A-Za-z_-][0-9A-Za-z._-]*)")
UPSTREAM_TIMEOUT = 60


class Handler(http.server.BaseHTTPRequestHandler):
    # Nix keeps connections open, and it makes thousands of requests.
    protocol_version = "HTTP/1.1"

    def do_GET(self):  # noqa: N802
        self.answer()

    def do_HEAD(self):  # noqa: N802
        self.answer()

    def answer(self):
        server = self.server
        if match := INPUT_PATH.fullmatch(self.path):
            source = server.inputs / match[1]
            if source.is_file():
                self.send_file(source, "input")
            else:
                self.send_nothing(404, "no-such-input")
        elif CACHE_PATH.fullmatch(self.path):
            stored = server.downloads / self.path[1:]
            if stored.is_file():
                self.send_file(stored, "stored")
            else:
                self.forward(stored)
        else:
            self.send_nothing(403, "refused")

    def forward(self, stored):
        try:
            # Large files come through whole before the VM gets them. This
            # stays simple, and Nix waits minutes before it gives up.
            with urllib.request.urlopen(self.server.upstream + self.path, timeout=UPSTREAM_TIMEOUT) as reply:
                stored.parent.mkdir(parents=True, exist_ok=True)
                with tempfile.NamedTemporaryFile(dir=stored.parent, prefix=".partial-", delete=False) as partial:
                    partial_path = pathlib.Path(partial.name)
                    try:
                        shutil.copyfileobj(reply, partial)
                        expected = reply.headers.get("Content-Length")
                        if expected is not None and partial.tell() != int(expected):
                            raise OSError(f"got {partial.tell()} of {expected} bytes")
                    except BaseException:
                        partial_path.unlink()
                        raise
            partial_path.replace(stored)
        except urllib.error.HTTPError as error:
            # The cache answers 404 for every path that it does not hold. Do
            # not remember that: the cache may gain the path later.
            self.send_nothing(error.code if error.code == 404 else 502, "upstream")
        except OSError as error:
            print(f"upstream error for {self.path}: {error}", file=sys.stderr, flush=True)
            self.send_nothing(502, "upstream")
        else:
            self.send_file(stored, "fetched")

    def send_file(self, source, origin):
        with open(source, "rb") as content:
            size = source.stat().st_size
            self.server.record(200, origin, size, self)
            self.send_response(200)
            self.send_header("Content-Length", str(size))
            self.end_headers()
            if self.command != "HEAD":
                shutil.copyfileobj(content, self.wfile)

    def send_nothing(self, status, origin):
        self.server.record(status, origin, 0, self)
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *_arguments):
        """The server keeps its own log."""


class CacheProxy(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

    def __init__(self, listener, inputs, downloads, request_log, upstream=UPSTREAM):
        super().__init__(listener.getsockname(), Handler, bind_and_activate=False)
        self.socket.close()
        self.socket = listener
        self.inputs = pathlib.Path(inputs)
        self.downloads = pathlib.Path(downloads)
        self.upstream = upstream
        self.log_lock = threading.Lock()
        self.request_log = open(request_log, "w", buffering=1)  # noqa: SIM115

    def record(self, status, origin, size, request):
        with self.log_lock:
            self.request_log.write(f"{status} {origin} {size} {request.command} {request.path}\n")

    def handle_error(self, _request, client_address):
        # A client that hangs up is normal: the VM powers off at the end.
        error = sys.exception()
        if not isinstance(error, ConnectionError):
            super().handle_error(_request, client_address)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--control-fd", type=int, required=True, help="Unix socket that delivers the listener")
    parser.add_argument("--inputs", required=True)
    parser.add_argument("--downloads", required=True)
    parser.add_argument("--request-log", required=True)
    parser.add_argument("--upstream", default=UPSTREAM)
    options = parser.parse_args()

    control = socket.socket(fileno=options.control_fd)
    _message, descriptors, _flags, _address = socket.recv_fds(control, 1, 1)
    if not descriptors:
        return 0
    listener = socket.socket(fileno=descriptors[0])
    proxy = CacheProxy(listener, options.inputs, options.downloads, options.request_log, options.upstream)
    threading.Thread(target=proxy.serve_forever, daemon=True).start()
    # The test closes its end when it finishes or dies.
    control.recv(1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
