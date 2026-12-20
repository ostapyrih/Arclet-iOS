#!/usr/bin/env python3
"""Stage public simulator summaries, never raw QEMU or device data."""
import argparse
from pathlib import Path
import re

MAX_BYTES = 65536
MAX_ROWS = 192
SEEN = {
    "boot": {"network_ready", "link_start", "link_ready", "link_failed"},
    "time": {"sntp_start", "sntp_wait", "sntp_ready", "sntp_timeout"},
    "worker": {"store_queued", "store_start", "store_end", "update_queued", "update_start", "update_end"},
    "system_store": {"queued", "accepted", "dequeued", "wait_slot", "slot_ready", "worker_wait",
                     "worker_start", "worker_end", "download_start", "download_end", "verify_start",
                     "verify_end", "blocked", "heartbeat", "ui_heartbeat"},
    "http": {"open_start", "open_end", "dns_failed", "tls_error", "headers_start", "headers_end",
             "body_start", "body_end", "redirect"},
    "api": {"open_start", "open_end", "dns_failed", "tls_error", "headers_start", "headers_end",
            "body_start", "body_end"},
}
POINT = re.compile(r"\+([0-9]{1,9})ms  QEMU: \[netdiag\] service=([a-z_]{1,20}) stage=([a-z_]{1,24}) elapsed_ms=([0-9]{1,7}) status=(-?[0-9]{1,10})")
STAMP = re.compile(r"\+([0-9]{1,9})ms  (.+)")
STATIC = {
    "First nonblank framebuffer received",
    "Simulator Store: guest DNS failed before a successful catalog HTTP 200 after SNTP sync",
    "Simulator Store: no catalog HTTP 200 after SNTP sync before deadline",
    "Simulator Store: driving launcher controls",
    "QEMU: Guest UART self-test FAILED: backend not open",
    "QEMU: Guest UART self-test FAILED: native callback not reached",
    "QEMU: Guest UART self-test passed: frontend open and native callback reached",
    "QEMU: First guest UART data received (raw data discarded)",
    "QEMU: First allowlisted guest network checkpoint received",
}
FACTORY = re.compile(r"Guest storage: network diagnostic factory sha256 ([0-9a-f]{64})")
COUNT = re.compile(r"query_answered ([1-9][0-9]{0,2})")

def read(path):
    if not path.is_file():
        return []
    with path.open("rb") as stream:
        return stream.read(MAX_BYTES).decode("ascii", "replace").splitlines()

def boot(rows):
    allowed = []
    for row in rows:
        if len(allowed) >= MAX_ROWS:
            break
        hit = POINT.fullmatch(row)
        if hit:
            host, service, stage, guest, status = hit.groups()
            value = int(status)
            elapsed = int(guest)
            if (stage in SEEN.get(service, ()) and elapsed <= 3600000
                    and -(1 << 31) <= value < 1 << 31
                    and (stage != "blocked" or 1 <= value <= 10)):
                allowed.append(f"+{int(host)}ms  QEMU: [netdiag] service={service} stage={stage} elapsed_ms={elapsed} status={value}")
            continue
        hit = STAMP.fullmatch(row)
        if hit:
            host, body = hit.groups()
            if body in STATIC or FACTORY.fullmatch(body):
                allowed.append(f"+{int(host)}ms  {body}")
    return allowed + [f"[public simulator summary] omitted lines: {len(rows) - len(allowed)}"]

def sntp(rows):
    answered = 0
    ready = False
    for row in rows[:MAX_ROWS]:
        if row == "ready":
            ready = True
        match = COUNT.fullmatch(row)
        if match:
            n = int(match[1])
            if n == answered + 1 and n <= 128:
                answered = n
    return [f"[public SNTP summary] fixture ready: {'yes' if ready else 'no'}; qualifying queries answered: {answered}"]

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--boot", type=Path, required=True)
    parser.add_argument("--sntp", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "Boot-summary.txt").write_text("\n".join(boot(read(args.boot))) + "\n", encoding="ascii")
    (args.output / "SNTP-summary.txt").write_text("\n".join(sntp(read(args.sntp))) + "\n", encoding="ascii")

if __name__ == "__main__":
    main()
