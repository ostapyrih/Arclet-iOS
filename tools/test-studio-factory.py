#!/usr/bin/env python3
"""Contract test with ephemeral keys; no production private keys or network."""
import hashlib
import json
import shutil
import struct
import subprocess
import tempfile
import unittest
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
