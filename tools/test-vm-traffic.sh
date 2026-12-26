#!/usr/bin/env bash
# Tests the traffic check in checks/vm_install.py against synthetic captures.
# A fault there could pass an ISO that reaches for the internet, and no
# passing VM run would reveal it. Needs python3 only.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)

PYTHONDONTWRITEBYTECODE=1 python3 - "$repo_root/checks" <<'PYEOF'
import ipaddress
import pathlib
import struct
import sys
import tempfile

sys.path.insert(0, sys.argv[1])
import vm_install

GUEST = bytes.fromhex(vm_install.GUEST_MAC.replace(":", ""))
HOST = bytes.fromhex("525400000001")


def udp(port, payload=b""):
    return struct.pack("!HHHH", 40000, port, 8 + len(payload), 0) + payload


def tcp(port):
    return struct.pack("!HHIIHHHH", 40000, port, 0, 0, 0x5002, 0, 0, 0)


def frame(destination, protocol, segment, source_mac=GUEST):
    address = ipaddress.ip_address(destination)
    if address.version == 4:
        header = struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(segment), 0, 0, 64, protocol, 0)
        header += ipaddress.ip_address("10.0.2.15").packed + address.packed
        ether_type = 0x0800
    else:
        header = struct.pack("!IHBB", 0x60000000, len(segment), protocol, 64)
        header += ipaddress.ip_address("fe80::1").packed + address.packed
        ether_type = 0x86DD
    return HOST + source_mac + struct.pack("!H", ether_type) + header + segment


def dns(name):
    question = b"".join(bytes([len(label)]) + label.encode() for label in name.split("."))
    return udp(53, bytes(12) + question + b"\0\0\1\0\1")


def verdict(frames):
    """Return True when the check accepts the capture."""
    with tempfile.TemporaryDirectory() as folder:
        capture = pathlib.Path(folder, "test.pcap")
        data = struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65536, 1)
        for content in frames:
            data += struct.pack("<IIII", 0, 0, len(content), len(content)) + content
        capture.write_bytes(data)
        try:
            vm_install.report_traffic(capture, "test", enforce=True)
        except vm_install.TestFailure:
            return False
        return True


CANARIES = [
    frame("10.0.2.3", 17, dns(vm_install.CANARY_NAME)),
    frame(vm_install.CANARY_ADDRESS, 6, tcp(443)),
]
DHCP = frame("255.255.255.255", 17, udp(67))
cases = [
    ("DHCP alone passes", [DHCP], True),
    ("SSH replies to the host pass", [DHCP, frame("10.0.2.2", 6, tcp(50000))], True),
    ("multicast DNS passes", [DHCP, frame("224.0.0.251", 17, udp(5353))], True),
    ("IPv6 router solicitation passes", [DHCP, frame("ff02::2", 58, bytes(8))], True),
    ("a time server lookup fails", [DHCP, frame("10.0.2.3", 17, dns("0.nixos.pool.ntp.org"))], False),
    ("a binary cache lookup fails", [DHCP, frame("10.0.2.3", 17, dns("cache.nixos.org"))], False),
    ("a lookup through an outside server fails", [DHCP, frame("1.1.1.1", 17, dns("cache.nixos.org"))], False),
    ("DNS over TCP fails", [DHCP, frame("10.0.2.3", 6, tcp(53))], False),
    ("an outside IPv4 connection fails", [DHCP, frame("151.101.1.91", 6, tcp(443))], False),
    ("an outside IPv6 connection fails", [DHCP, frame("2a04:4e42::347", 6, tcp(443))], False),
    ("traffic from the host is ignored", [DHCP, frame("1.1.1.1", 6, tcp(443), HOST)], True),
]
# These captures lack the canaries, so the check must call itself blind.
blind_cases = [
    ("a capture without guest frames fails", [frame("10.0.2.15", 6, tcp(22), HOST)]),
    ("a capture without any canary fails", [DHCP]),
    ("a capture without the DNS canary fails", [DHCP, CANARIES[1]]),
    ("a capture without the connection canary fails", [DHCP, CANARIES[0]]),
]
failed = 0
for description, frames, expected in cases:
    passed = verdict(CANARIES + frames) == expected
    failed += not passed
    print(f"{'ok  ' if passed else 'FAIL'} - {description}")
for description, frames in blind_cases:
    passed = not verdict(frames)
    failed += not passed
    print(f"{'ok  ' if passed else 'FAIL'} - {description}")
print(f"\npassed {len(cases) + len(blind_cases) - failed}, failed {failed}")
sys.exit(1 if failed else 0)
PYEOF
