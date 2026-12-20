#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).with_name("ios-simulator-sntp-fixture.py")
spec = importlib.util.spec_from_file_location("sntp", SCRIPT)
ntp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ntp)


class LoopbackSNTP(unittest.TestCase):
    def test_bad_packet_rejected(self):
        for packet in (b"", b"\x23" + bytes(10), b"\x24" + bytes(47), b"\x0b" + bytes(47)):
            self.assertIsNone(ntp.reply(packet, 1800000000000000000, 1800000000100000000))

    def test_real_udp_and_timestamps(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as temp:
            temp.bind(("127.0.0.1", 0))
            port = temp.getsockname()[1]
        with tempfile.TemporaryDirectory() as work:
            journal = Path(work) / "witness"
            proc = subprocess.Popen([sys.executable, str(SCRIPT), "--port", str(port),
                                     "--journal", str(journal), "--ttl", "5"])
            try:
                deadline = time.monotonic() + 2
                while not journal.exists() and time.monotonic() < deadline:
                    time.sleep(.02)
                self.assertTrue(journal.exists())
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                    sock.settimeout(1)
                    request = bytearray(48)
                    request[0] = 0x23  # v4 client
                    request[40:48] = b"01234567"
                    sock.sendto(request, ("127.0.0.1", port))
                    answer, peer = sock.recvfrom(128)
                self.assertEqual(peer, ("127.0.0.1", port))
                self.assertEqual(len(answer), 48)
                self.assertEqual(answer[:2], b"\x24\x01")
                self.assertEqual(answer[24:32], request[40:48])
                self.assertAlmostEqual(struct.unpack_from("!I", answer, 40)[0] - ntp.NTP_EPOCH,
                                       time.time(), delta=2)
                deadline = time.monotonic() + 1
                while "query_answered 1" not in journal.read_text() and time.monotonic() < deadline:
                    time.sleep(.01)
                self.assertIn("query_answered 1", journal.read_text())
            finally:
                proc.terminate()
                proc.wait(timeout=2)


if __name__ == "__main__":
    unittest.main()
