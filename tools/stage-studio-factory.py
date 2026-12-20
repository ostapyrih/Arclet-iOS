#!/usr/bin/env python3
"""Stage the signed Arclet Studio S3 factory for the iOS app bundle."""
import argparse
import hashlib
import json
import re
import struct
import subprocess
import tempfile
import urllib.request
import zipfile
from pathlib import Path

RELEASES = "https://github.com/ostapyrih/Arclet/releases/download/"
CHANNEL = RELEASES + "studio-s3/"
ROOT = bytes.fromhex("2a67f38d44bf158962546fff58574ce6c5daf0ea778f523fd1d4b5e3e737d6d7")
SPKI_ED25519 = bytes.fromhex("302a300506032b6570032100")
MAX_FLASH = 16 * 1024 * 1024
MAX_MANIFEST = 64 * 1024
CERT_MAGIC = 0x43435241
SIG_MAGIC = 0x47535241


def get(url, maximum):
    with urllib.request.urlopen(url, timeout=30) as response:
        data = response.read(maximum + 1)
    if not 0 < len(data) <= maximum:
        raise ValueError(f"Unexpected download size: {url}")
    return data


def verify_ed25519(openssl, public_key, data, signature):
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "key").write_bytes(SPKI_ED25519 + public_key)
        (tmp / "message").write_bytes(data)
        (tmp / "signature").write_bytes(signature)
        subprocess.run(
            [openssl, "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey",
             str(tmp / "key"), "-rawin", "-in", str(tmp / "message"),
             "-sigfile", str(tmp / "signature")],
            check=True, stdout=subprocess.DEVNULL,
        )


SIMULATOR_SNTP_MARKER = b"arclet-studio-simulator-sntp-fixture-v1"


def check_factory_mode(manifest, image, simulator_fixture):
    data = json.loads(manifest)
    if "simulator_only" in data and data["simulator_only"] is not True:
        raise ValueError("Invalid signed simulator-only marker")
    if (data.get("simulator_only") is True) != simulator_fixture:
        raise ValueError("Wrong firmware lane: simulator-only artifacts cannot be packaged for devices")
    if (SIMULATOR_SNTP_MARKER in image) != simulator_fixture:
        raise ValueError("Factory bytes do not match the authorized simulator lane")


def factory_descriptor(manifest, signature, openssl, root=ROOT):
    if len(signature) != 200:
        raise ValueError("Invalid Arclet manifest signature length")
    cert, signed = signature[:128], signature[128:]
    if struct.unpack_from("<I", cert)[0] != CERT_MAGIC or cert[4:8] != root[:4]:
        raise ValueError("Invalid Arclet system certificate header")
    publisher = cert[8:40]
    if cert[40:64] != b"system".ljust(24, b"\0"):
        raise ValueError("Firmware manifest must use the Arclet system publisher")
    if struct.unpack_from("<I", signed)[0] != SIG_MAGIC or signed[4:8] != publisher[:4]:
        raise ValueError("Invalid Arclet manifest signature header")
    verify_ed25519(openssl, root, cert[:64], cert[64:])
    verify_ed25519(openssl, publisher, manifest, signed[8:])

    data = json.loads(manifest)
    if type(data.get("format")) is not int or data["format"] != 0:
        raise ValueError("Unsupported Arclet manifest format")
    version = data.get("version")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Invalid Arclet firmware version")
    image = data["factory"]["studio-s3"]
    expected = RELEASES + f"studio-s3-v{version}/factory-studio-s3.bin"
    if image.get("url") != expected or image.get("partitions") != "arclet_16mb_fs":
        raise ValueError("Unexpected Studio S3 factory URL or partition layout")
    size, digest = image.get("size"), image.get("sha512")
    if type(size) is not int or not 1 <= size <= MAX_FLASH:
        raise ValueError("Invalid Studio S3 factory size")
    if not isinstance(digest, str) or not re.fullmatch(r"[a-fA-F0-9]{128}", digest):
        raise ValueError("Invalid Studio S3 factory SHA-512")
    return version, expected, size, digest.lower()


def verified_factory(fetch, openssl, root=ROOT):
    manifest = fetch(CHANNEL + "firmware.json", MAX_MANIFEST)
    signature = fetch(CHANNEL + "firmware.json.sig", 200)
    version, url, size, digest = factory_descriptor(manifest, signature, openssl, root)
    image = fetch(url, size)
    if len(image) != size or hashlib.sha512(image).hexdigest() != digest:
        raise ValueError("Studio S3 factory failed signed length or SHA-512 check")
    check_factory_mode(manifest, image, False)
    return version, image


def verified_local_factory(read, openssl, expected_manifest_sha256, root=ROOT, *, simulator_fixture=False):
    if not re.fullmatch(r"[a-fA-F0-9]{64}", expected_manifest_sha256 or ""):
        raise ValueError("An exact SHA-256 for the diagnostic package manifest is required")
    manifest = read("firmware.json", MAX_MANIFEST)
    if hashlib.sha256(manifest).hexdigest() != expected_manifest_sha256.lower():
        raise ValueError("Diagnostic manifest SHA-256 does not match the selected candidate")
    signature = read("firmware.json.sig", 200)
    version, _, size, digest = factory_descriptor(manifest, signature, openssl, root)
    image = read("factory-studio-s3.bin", size)
    if len(image) != size or hashlib.sha512(image).hexdigest() != digest:
        raise ValueError("Studio S3 factory failed signed length or SHA-512 check")
    check_factory_mode(manifest, image, simulator_fixture)
    return version, image


def directory_reader(directory):
    def read(name, maximum):
        with (directory / name).open("rb") as stream:
            data = stream.read(maximum + 1)
        if not 0 < len(data) <= maximum:
            raise ValueError(f"Incorrect diagnostic file size: {name}")
        return data
    return read


def archive_reader(bundle):
    def read(name, maximum):
        entries = [item for item in bundle.infolist() if item.filename == name]
        if len(entries) != 1 or not 0 < entries[0].file_size <= maximum:
            raise ValueError(f"Missing, duplicate or oversized diagnostic archive file: {name}")
        with bundle.open(entries[0]) as stream:
            data = stream.read(maximum + 1)
        if not 0 < len(data) <= maximum:
            raise ValueError(f"Incorrect diagnostic archive file size: {name}")
        return data
    return read


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--openssl", default="openssl")
    parser.add_argument("--output", required=True, type=Path)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--directory", type=Path)
    source.add_argument("--archive", type=Path)
    parser.add_argument("--manifest-sha256")
    parser.add_argument("--simulator-root-pub", type=Path,
                        help="read the ephemeral packaging root (only for local simulator fixture)")
    parser.add_argument("--simulator-fixture", action="store_true",
                        help="require signed simulator-only metadata and matching factory bytes")
    args = parser.parse_args()
    if args.simulator_fixture and not (args.archive or args.directory):
        parser.error("--simulator-fixture requires a local signed diagnostic package")
    if args.simulator_root_pub and not args.simulator_fixture:
        parser.error("--simulator-root-pub is only permitted for a simulator fixture")
    root = ROOT
    if args.simulator_root_pub:
        root_text = args.simulator_root_pub.read_text(encoding="ascii").strip()
        if not re.fullmatch(r"[a-fA-F0-9]{64}", root_text):
            parser.error("Expected one raw Ed25519 public key in hexadecimal")
        root = bytes.fromhex(root_text)
    if args.directory:
        version, image = verified_local_factory(directory_reader(args.directory), args.openssl, args.manifest_sha256,
                                                root, simulator_fixture=args.simulator_fixture)
    elif args.archive:
        with zipfile.ZipFile(args.archive) as bundle:
            version, image = verified_local_factory(archive_reader(bundle), args.openssl, args.manifest_sha256,
                                                    root, simulator_fixture=args.simulator_fixture)
    elif args.manifest_sha256:
        parser.error("--manifest-sha256 is only valid for a local diagnostic package")
    else:
        version, image = verified_factory(get, args.openssl)
    args.output.write_bytes(image)
    print(f"Verified Studio S3 factory v{version} ({len(image)} bytes)")


if __name__ == "__main__":
    main()
