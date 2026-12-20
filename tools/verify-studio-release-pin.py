#!/usr/bin/env python3
"""Reject a guest or source closure other than the exact reviewed release inputs."""
import hashlib
import json
import re
import sys
from pathlib import Path

TAG = "studio-s3-v0.2.9"
PREFIX = "https://github.com/ostapyrih/Arclet/releases/download/" + TAG + "/"
ASSETS = {
    "studio-s3-signed-release.zip": ("guest_sha256", 32 << 20),
    "Studio-S3-device-link.json": ("link_sha256", 1 << 20),
    "Studio-S3-hal-closure.json": ("hal_sha256", 1 << 20),
    "studio-s3-029-source-and-evidence.tar.gz": ("source_sha256", 192 << 20),
}
HAL = "ec695bcf41b70c6864b2f151382301eea2161b0ef4f8957dc1f17166a5f3b35c"
HEX = re.compile(r"[0-9a-f]{64}")

def require(ok, message):
    if not ok:
        raise ValueError(message)

def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()

def validate_pin(pin):
    require(pin.get("tag") == TAG and re.fullmatch(r"[a-f0-9]{40}", pin.get("commit", "")), "invalid release pin")
    require(type(pin.get("run")) is int and pin["run"] > 0, "missing producer run pin")
    require(isinstance(pin.get("review"), str) and pin["review"].strip() and not pin["review"].startswith("REPLACE"), "missing release review")
    for field in [key for key, _ in ASSETS.values()] + ["manifest_sha256", "factory_sha256"]:
        require(isinstance(pin.get(field), str) and HEX.fullmatch(pin[field]), f"missing exact {field}")

def verify_release(pin, release):
    validate_pin(pin)
    require(release.get("tag_name") == TAG and release.get("target_commitish") == pin["commit"]
            and not release.get("draft") and release.get("prerelease"), "release has incorrect version, commit or visibility")
    for name, (key, max_size) in ASSETS.items():
        found = [a for a in release.get("assets", []) if a.get("name") == name]
        require(len(found) == 1, f"missing or duplicate {name}")
        a = found[0]
        require(a.get("state") == "uploaded" and a.get("browser_download_url") == PREFIX+name
                and 0 < a.get("size", 0) <= max_size and a.get("digest") == "sha256:"+pin[key], f"{name} metadata mismatch")

def verify_receipts(pin, directory):
    for name, (key, max_size) in ASSETS.items():
        if key == "source_sha256":  # matched against immutable release asset digest before build
            continue
        file = directory / name
        require(0 < file.stat().st_size <= max_size and sha(file) == pin[key], f"{name} content mismatch")
    link = json.loads((directory / "Studio-S3-device-link.json").read_bytes())
    hal = json.loads((directory / "Studio-S3-hal-closure.json").read_bytes())
    require(link.get("type") == "arclet-device-link-evidence-v1"
            and link.get("source_commit") == pin["commit"] and link.get("run") == pin["run"]
            and link.get("factory_sha256") == pin["factory_sha256"]
            and link.get("manifest_sha256") == pin["manifest_sha256"], "link provenance mismatch")
    require(hal.get("type") == "arclet-studio-s3-open-hal-closure-v1"
            and hal.get("archive_sha256") == HAL
            and hal.get("app_elf_sha256") == link.get("app", {}).get("app_elf_sha256")
            and hal.get("map_sha256") == link.get("app", {}).get("map_sha256"), "HAL closure mismatch")

if __name__ == "__main__":
    pin = json.loads(Path(sys.argv[1]).read_bytes())
    verify_release(pin, json.loads(Path(sys.argv[2]).read_bytes()))
    if len(sys.argv) > 3:
        verify_receipts(pin, Path(sys.argv[3]))
        print(pin["manifest_sha256"])
        print(pin["factory_sha256"])
