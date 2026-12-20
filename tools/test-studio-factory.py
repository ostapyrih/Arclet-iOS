#!/usr/bin/env python3
"""Contract test with ephemeral keys; no production private keys or network."""
import hashlib
import json
import shutil
import struct
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

from importlib.util import module_from_spec, spec_from_file_location

spec = spec_from_file_location("stage", Path(__file__).with_name("stage-studio-factory.py"))
stage = module_from_spec(spec)
spec.loader.exec_module(stage)
OPENSSL = shutil.which("openssl")


def gen(folder, name):
    key = folder / name
    subprocess.run([OPENSSL, "genpkey", "-algorithm", "ED25519", "-out", key], check=True)
    public = subprocess.check_output([OPENSSL, "pkey", "-in", key, "-pubout", "-outform", "DER"])
    return key, public[-32:]


def sign(key, folder, data):
    message = folder / "data"
    message.write_bytes(data)
    return subprocess.check_output([OPENSSL, "pkeyutl", "-sign", "-inkey", key, "-rawin", "-in", message])


@unittest.skipUnless(OPENSSL, "OpenSSL required")
class StudioFactoryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        root_key, self.root = gen(self.folder, "root")
        self.publisher_key, self.publisher = gen(self.folder, "publisher")
        self.url = stage.RELEASES + "studio-s3-v0.2.6/factory-studio-s3.bin"
        self.image = b"factory-image"
        self.manifest = {"format": 0, "version": "0.2.6", "factory": {"studio-s3": {
            "url": self.url, "size": len(self.image),
            "sha512": hashlib.sha512(self.image).hexdigest(), "partitions": "arclet_16mb_fs",
        }}}
        cert_body = struct.pack("<I", stage.CERT_MAGIC) + self.root[:4] + self.publisher + b"system".ljust(24, b"\0")
        self.cert = cert_body + sign(root_key, self.folder, cert_body)

    def inputs(self):
        manifest = json.dumps(self.manifest).encode()
        sig = self.cert + struct.pack("<I", stage.SIG_MAGIC) + self.publisher[:4] + sign(self.publisher_key, self.folder, manifest)
        return {stage.CHANNEL + "firmware.json": manifest, stage.CHANNEL + "firmware.json.sig": sig, self.url: self.image}

    def checked(self, files):
        return stage.verified_factory(lambda url, maximum: files[url], OPENSSL, self.root)

    def test_signed_studio_factory(self):
        self.assertEqual(self.checked(self.inputs()), ("0.2.6", self.image))

    def test_signed_simulator_cannot_cross_device_lane(self):
        self.image += stage.SIMULATOR_SNTP_MARKER
        entry = self.manifest["factory"]["studio-s3"]
        entry.update(size=len(self.image), sha512=hashlib.sha512(self.image).hexdigest())
        self.manifest["simulator_only"] = True
        files, manifest_digest = self.local_inputs()
        read = lambda name, maximum: files[name]
        self.assertEqual(stage.verified_local_factory(
            read, OPENSSL, manifest_digest, self.root, simulator_fixture=True), ("0.2.6", self.image))
        with self.assertRaisesRegex(ValueError, "simulator-only"):
            stage.verified_local_factory(read, OPENSSL, manifest_digest, self.root)
        with self.assertRaisesRegex(ValueError, "simulator-only"):
            self.checked(self.inputs())
        self.manifest.pop("simulator_only")
        files, manifest_digest = self.local_inputs()
        with self.assertRaisesRegex(ValueError, "Factory bytes"):
            stage.verified_local_factory(lambda name, maximum: files[name], OPENSSL, manifest_digest, self.root)

    def test_signed_production_cannot_be_substituted_for_simulator_fixture(self):
        files, manifest_digest = self.local_inputs()
        with self.assertRaisesRegex(ValueError, "simulator-only"):
            stage.verified_local_factory(lambda name, maximum: files[name],
                                         OPENSSL, manifest_digest, self.root, simulator_fixture=True)

    def local_inputs(self):
        files = self.inputs()
        manifest = files[stage.CHANNEL + "firmware.json"]
        return {
            "firmware.json": manifest,
            "firmware.json.sig": files[stage.CHANNEL + "firmware.json.sig"],
            "factory-studio-s3.bin": self.image,
        }, hashlib.sha256(manifest).hexdigest()

    def test_local_directory_and_archive(self):
        files, manifest_digest = self.local_inputs()
        directory = self.folder / "factory"
        directory.mkdir()
        archive = self.folder / "factory.zip"
        with zipfile.ZipFile(archive, "w") as bundle:
            for name, blob in files.items():
                (directory / name).write_bytes(blob)
                bundle.writestr(name, blob)
        self.assertEqual(stage.verified_local_factory(
            stage.directory_reader(directory), OPENSSL, manifest_digest, self.root), ("0.2.6", self.image))
        with zipfile.ZipFile(archive) as bundle:
            self.assertEqual(stage.verified_local_factory(
                stage.archive_reader(bundle), OPENSSL, manifest_digest, self.root), ("0.2.6", self.image))

    def test_local_requires_exact_manifest_digest_and_complete_package(self):
        files, manifest_digest = self.local_inputs()
        read = lambda name, maximum: files[name]
        for incorrect in (None, "0" * 64):
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                stage.verified_local_factory(read, OPENSSL, incorrect, self.root)
        del files["firmware.json.sig"]
        with self.assertRaises(KeyError):
            stage.verified_local_factory(read, OPENSSL, manifest_digest, self.root)

    def test_tampered_manifest(self):
        files = self.inputs()
        files[stage.CHANNEL + "firmware.json"] += b"\n"
        with self.assertRaises(subprocess.CalledProcessError):
            self.checked(files)

    def test_tampered_factory(self):
        files = self.inputs()
        files[self.url] = b"x" + self.image[1:]
        with self.assertRaisesRegex(ValueError, "SHA-512"):
            self.checked(files)

    def test_physical_layout_does_not_pass_even_when_signed(self):
        self.manifest["factory"]["studio-s3"]["partitions"] = "physical-layout"
        with self.assertRaisesRegex(ValueError, "partition"):
            self.checked(self.inputs())


if __name__ == "__main__":
    unittest.main()
