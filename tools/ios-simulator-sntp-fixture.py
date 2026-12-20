#!/usr/bin/env python3
"""Local CI-only SNTP responder. Never binds beyond IPv4 loopback."""
import argparse
from pathlib import Path
import socket
import struct
import time

NTP_EPOCH = 2_208_988_800
NS = 1_000_000_000


def ntp_stamp(unix_ns):
    seconds, nanos = divmod(unix_ns, NS)
    return struct.pack("!II", (seconds + NTP_EPOCH) & 0xFFFFFFFF, (nanos << 32) // NS)


def reply(request, received_ns, transmitted_ns):
    version = (request[0] >> 3) & 7 if request else 0
    if len(request) != 48 or version not in (3, 4) or request[0] & 7 != 3:
        return None
    response = bytearray(48)
    response[0] = (version << 3) | 4  # unambiguous: no leap warning, server answer
    response[1:4] = bytes((1, 4, 236))  # stratum, poll exponent, signed precision exponent
    response[12:16] = b"LOCL"
    response[16:24] = ntp_stamp(received_ns)
    response[24:32] = request[40:48]  # echo (even initial guest epoch may be unset)
    response[32:40] = ntp_stamp(received_ns)
    response[40:48] = ntp_stamp(transmitted_ns)
    return response


def serve(port, journal, ttl=480):
    if not 1_704_067_200 < time.time() < 4_102_444_800:
        raise RuntimeError("local CI UTC is outside the fixture's supported range")
    count = 0
    malformed = 0
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", port))
        sock.settimeout(0.5)
        deadline = time.monotonic() + ttl
        journal.write_text("ready\n", encoding="ascii")
        while time.monotonic() < deadline and count < 128 and malformed < 128:
            try:
                request, client = sock.recvfrom(1024)
            except TimeoutError:
                continue
            received = time.time_ns()
            response = reply(request, received, time.time_ns())
            if response is None:
                malformed += 1
                continue
            sock.sendto(response, client)
            count += 1
            with journal.open("a", encoding="ascii") as output:
                output.write(f"query_answered {count}\n")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--journal", required=True, type=Path)
    p.add_argument("--port", type=int, default=10123)
    p.add_argument("--ttl", type=int, default=480)
    args = p.parse_args()
    if not 1024 <= args.port <= 65535 or not 1 <= args.ttl <= 600:
        p.error("fixture requires an unprivileged UDP port and finite TTL")
    serve(args.port, args.journal, args.ttl)
