#!/usr/bin/env python3

"""Connect to an Android device's wireless ADB port.

Wireless debugging uses a random port that changes whenever it is toggled, so
this tries, in order:

  1. a port given with --port
  2. the port that worked last time (cached per host)
  3. mDNS service discovery over the local network (like the old _scrcpy)
  4. a TCP port scan of the host's address (works over Tailscale, where mDNS
     multicast cannot reach)

The port that works is cached in $XDG_STATE_HOME/adbconnect/<host>.port so
later runs connect instantly.

Examples:
    adbconnect oppo-find-x9-pro
    adbconnect 192.168.68.56
    adbconnect oppo-find-x9-pro --port 20440
"""

import argparse
import asyncio
import os
import re
import socket
import subprocess
import sys
from pathlib import Path

# Filled in by the Nix wrapper; usable directly from a checkout for testing.
ADB = "@adb@"
AVAHI_BROWSE = "@avahi-browse@"
if ADB.startswith("@"):
    ADB = "adb"
if AVAHI_BROWSE.startswith("@"):
    AVAHI_BROWSE = "avahi-browse"

SCAN_CONCURRENCY = 2000
SCAN_TIMEOUT = 0.5
CONNECT_TIMEOUT = 20
MDNS_TIMEOUT = 5


def cache_dir() -> Path:
    state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")
    return Path(state) / "adbconnect"


def cache_path(host: str) -> Path:
    return cache_dir() / (re.sub(r"[^A-Za-z0-9_.-]", "_", host) + ".port")


def read_cached_port(host: str) -> int | None:
    try:
        return int(cache_path(host).read_text().strip())
    except (OSError, ValueError):
        return None


def write_cached_port(host: str, port: int) -> None:
    try:
        cache_dir().mkdir(parents=True, exist_ok=True)
        cache_path(host).write_text(f"{port}\n")
    except OSError:
        pass


def resolve(host: str) -> list[str]:
    """Resolve a hostname using the system resolver (MagicDNS included)."""
    try:
        infos = socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)
    except socket.gaierror as error:
        sys.exit(f"error: could not resolve {host!r}: {error}")
    addresses = []
    for family, _, _, _, sockaddr in infos:
        if family not in (socket.AF_INET, socket.AF_INET6):
            continue
        address = sockaddr[0]
        if address not in addresses:
            addresses.append(address)
    # IPv4 first: it is the common case and needs no bracket handling.
    addresses.sort(key=lambda address: ":" in address)
    return addresses


def mdns_candidates(addresses: list[str]) -> list[tuple[str, int]]:
    """Ask avahi for devices advertising _adb-tls-connect._tcp."""
    try:
        result = subprocess.run(
            [
                AVAHI_BROWSE,
                "--terminate",
                "--resolve",
                "--parsable",
                "--no-db-lookup",
                "_adb-tls-connect._tcp",
            ],
            capture_output=True,
            text=True,
            timeout=MDNS_TIMEOUT,
        )
    except (OSError, subprocess.TimeoutExpired):
        return []

    services = []
    for line in result.stdout.splitlines():
        if not line.startswith("="):
            continue
        fields = line.split(";")
        if len(fields) < 9:
            continue
        address = fields[7]
        try:
            port = int(fields[8])
        except ValueError:
            continue
        services.append((address, port))

    # Prefer entries that resolve to the host we were asked about.
    matched = [service for service in services if service[0] in addresses]
    return matched or services


async def scan_ports(address: str) -> list[int]:
    """Find listening TCP ports on address."""
    loop = asyncio.get_running_loop()
    semaphore = asyncio.Semaphore(SCAN_CONCURRENCY)
    found = []
    family = socket.AF_INET6 if ":" in address else socket.AF_INET

    async def probe(port: int) -> None:
        async with semaphore:
            sock = socket.socket(family, socket.SOCK_STREAM)
            sock.setblocking(False)
            connected = False
            try:
                await asyncio.wait_for(
                    loop.sock_connect(sock, (address, port)), SCAN_TIMEOUT
                )
                connected = True
            except (TimeoutError, OSError):
                pass
            finally:
                sock.close()
            if connected:
                found.append(port)

    # Probe in chunks to keep the number of live tasks bounded. Ports below
    # 1024 are skipped: adbd never uses them and some services there leave
    # bogus offline transports behind.
    chunk_size = 4096
    for start in range(1024, 65536, chunk_size):
        ports = range(start, min(start + chunk_size, 65536))
        await asyncio.gather(*(probe(port) for port in ports))

    return sorted(found)


def connect(host: str, port: int) -> bool:
    target = f"{host}:{port}"
    try:
        result = subprocess.run(
            [ADB, "connect", target],
            capture_output=True,
            text=True,
            timeout=CONNECT_TIMEOUT,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False

    output = (result.stdout + result.stderr).lower()
    if "connected" in output and "failed" not in output:
        return True

    # A TCP connection can succeed against a non-adb service and leave an
    # offline transport behind; drop it.
    try:
        subprocess.run(
            [ADB, "disconnect", target],
            capture_output=True,
            text=True,
            timeout=CONNECT_TIMEOUT,
        )
    except (OSError, subprocess.TimeoutExpired):
        pass
    return False


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Auto-connect to a device's wireless ADB port."
    )
    parser.add_argument("host", help="hostname or IP (e.g. a MagicDNS name)")
    parser.add_argument("--port", type=int, help="skip discovery and use this port")
    parser.add_argument(
        "--no-scan", action="store_true", help="do not fall back to a TCP port scan"
    )
    args = parser.parse_args()

    host = args.host
    addresses = resolve(host)

    candidates: list[tuple[str, int]] = []
    if args.port:
        candidates.append((host, args.port))

    cached = read_cached_port(host)
    if cached:
        candidates.append((host, cached))

    for address, port in mdns_candidates(addresses):
        candidates.append((address, port))

    for address, port in candidates:
        if connect(address, port):
            write_cached_port(host, port)
            print(f"connected to {address}:{port}")
            return 0

    if args.no_scan:
        print(f"error: no ADB port found for {host}", file=sys.stderr)
        return 1

    for address in addresses:
        print(f"scanning {address} for an ADB port...", file=sys.stderr)
        target_host = host if address in addresses else address
        for port in asyncio.run(scan_ports(address)):
            if connect(target_host, port):
                write_cached_port(host, port)
                print(f"connected to {target_host}:{port}")
                return 0

    print(f"error: no ADB port found for {host}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
