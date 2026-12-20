#!/usr/bin/env python3
"""Boot a fresh iPhone Simulator and exercise the real signed Studio guest."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import time
import uuid

POINT = re.compile(r'^\+\d+ms  QEMU: \[netdiag\] service=([a-z_]+) stage=([a-z_]+) elapsed_ms=\d+ status=(-?\d+)$')
GATES = (
    ("boot", "link_ready", 0), ("time", "sntp_ready", 0),
    ("worker", "store_end", 0), ("system_store", "queued", 0),
    ("system_store", "dequeued", 0), ("system_store", "worker_start", 0),
    ("system_store", "download_start", 0), ("system_store", "download_end", 200),
    ("system_store", "verify_end", 0), ("system_store", "worker_end", 0),
)
QUEUE_WAIT_SECONDS = 30
QUEUED_GATE = GATES.index(("system_store", "dequeued", 0))


def sim(*args, env=None, timeout=120):
    return subprocess.check_output(("xcrun", "simctl", *args), text=True, env=env, timeout=timeout)


def catalog_checkpoint(log):
    synced = active = got_body = dns_failure = False
    for line in log.splitlines():
        match = POINT.fullmatch(line)
        if not match:
            continue
        service, stage, value = match.groups()
        event = service, stage, int(value)
        if event == ("time", "sntp_ready", 0):
            synced = True
        if not synced:
            continue
        if event == ("worker", "store_start", 0):
            active, got_body = True, False
        elif active:
            if event == ("http", "body_end", 200):
                got_body = True
            if (service, stage) == ("http", "dns_failed"):
                dns_failure = True
            if (service, stage) == ("worker", "store_end"):
                if got_body and event[2] == 0:
                    return True, dns_failure
                active = False
    return False, dns_failure


def evaluate(log, digest):
    if (f"Guest storage: network diagnostic factory sha256 {digest}" not in log
            or "First nonblank framebuffer received" not in log
            or "Simulator Store: driving launcher controls" not in log
            or not catalog_checkpoint(log)[0]):
        return 0
    gate = 0
    installing = False
    accepted = False
    for line in log.splitlines():
        match = POINT.fullmatch(line)
        if not match:
            continue
        service, stage, value = match.groups()
        event = service, stage, int(value)
        if service == "system_store" and stage == "queued":
            installing = True
        if installing and service == "system_store" and stage == "accepted" and not int(value):
            accepted = True
        if installing and service == "system_store" and stage in {"verify_end", "worker_end"} and int(value):
            raise RuntimeError(f"Store installation failed at {stage} (status {value})")
        if gate < len(GATES) and event == GATES[gate]:
            gate += 1
    return gate if accepted or gate < len(GATES) else gate - 1


def queue_wait_since(gate, now, since):
    if gate != QUEUED_GATE:
        return None
    if since is None:
        return now
    if now - since >= QUEUE_WAIT_SECONDS:
        raise RuntimeError(f"Store installation remained queued for {QUEUE_WAIT_SECONDS}s")
    return since


def latest_iphone():
    runtimes = json.loads(sim("list", "runtimes", "--json"))["runtimes"]
    devices = json.loads(sim("list", "devicetypes", "--json"))["devicetypes"]
    usable = [r for r in runtimes if r.get("isAvailable") and ".iOS-" in r["identifier"]]
    if not usable:
        raise RuntimeError("no iOS Simulator runtime is installed on the runner")
    runtime = max(usable, key=lambda x: tuple(int(n) for n in x["version"].split(".")))
    supported = {t["identifier"] for t in runtime.get("supportedDeviceTypes", [])}
    phones = [d for d in devices if d.get("productFamily") == "iPhone"
              and (not supported or d["identifier"] in supported)]
    if not phones:
        raise RuntimeError("no iPhone device type for chosen iOS Simulator runtime")
    return phones[-1]["identifier"], runtime["identifier"]


def run(app, log_output, bundle_id):
    factory = app / "studio-s3-diagnostic-factory.bin"
    digest = hashlib.sha256(factory.read_bytes()).hexdigest()
    device, runtime = latest_iphone()
    udid = sim("create", "Arclet CI " + str(uuid.uuid4()), device, runtime).strip()
    print(f"Booting {runtime} on a fresh {device}", flush=True)
    data = ""
    try:
        sim("boot", udid)
        sim("bootstatus", udid, "-b", timeout=240)
        sim("install", udid, str(app))
        sim("launch", udid, bundle_id, env=dict(os.environ, SIMCTL_CHILD_ARCLET_SIM_STORE_TEST="1"))
        container = Path(sim("get_app_container", udid, bundle_id, "data").strip())
        bootlog = container / "Library/Application Support/Arclet-Boot.txt"
        deadline = time.monotonic() + 420
        gate = 0
        queued_since = None
        while time.monotonic() < deadline:
            if bootlog.exists():
                data = bootlog.read_text(encoding="utf-8", errors="replace")
                gate = evaluate(data, digest)
                queued_since = queue_wait_since(gate, time.monotonic(), queued_since)
                if gate == len(GATES):
                    print("PASS: real iPhone Simulator booted the expected signed guest, got network, installed and verified Store", flush=True)
                    return
            if "Simulator Store: guest DNS failed before a successful catalog HTTP 200 after SNTP sync" in data:
                raise RuntimeError("Guest DNS failed before a successful catalog HTTP 200 after SNTP sync")
            if "Simulator Store: no catalog HTTP 200 after SNTP sync before deadline" in data:
                raise RuntimeError("Guest did not return a catalog HTTP 200 after SNTP sync")
            time.sleep(2)
        raise RuntimeError(f"Store checkpoint timeout: next required gate {GATES[gate]}")
    finally:
        if data:
            # Logs are already bounded and redact raw UART on the guest path.
            log_output.write_text(data, encoding="utf-8")
        try:
            sim("shutdown", udid, timeout=60)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            pass
        try:
            sim("delete", udid, timeout=60)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            pass


if __name__ == "__main__":
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--app", type=Path, required=True)
    args.add_argument("--log", type=Path, required=True)
    args.add_argument("--bundle-id", default="com.ostapyrih.arcletpad")
    parsed = args.parse_args()
    run(parsed.app, parsed.log, parsed.bundle_id)
