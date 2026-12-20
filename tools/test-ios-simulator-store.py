#!/usr/bin/env python3
"""Host contract tests only: cannot substitute for an Apple Simulator run."""
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("sim_store", Path(__file__).with_name("run-ios-simulator-store.py"))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

DIGEST = "a" * 64
BASE = f"Guest storage: network diagnostic factory sha256 {DIGEST}\nFirst nonblank framebuffer received\nSimulator Store: driving launcher controls\n"

def row(service, stage, status):
    return f"+100ms  QEMU: [netdiag] service={service} stage={stage} elapsed_ms=1 status={status}\n"

class Gates(unittest.TestCase):
    def test_requires_real_launcher_traversal_and_verified_install(self):
        rows = [row(*x) for x in module.GATES]
        accepted = row("system_store", "accepted", 0)
        rows.insert(5, accepted)
        log = BASE + "".join(rows[:2]) + row("worker", "store_start", 0) + row("http", "body_end", 200) + "".join(rows[2:])
        self.assertEqual(module.evaluate(log, DIGEST), len(module.GATES))
        self.assertEqual(module.evaluate(log, "b" * 64), 0)
        self.assertLess(module.evaluate(log.replace(accepted, ""), DIGEST), len(module.GATES))
        self.assertLess(module.evaluate(log.replace(rows[-1], ""), DIGEST), len(module.GATES))
        self.assertLess(module.evaluate(log.replace(rows[3], ""), DIGEST), len(module.GATES))
        self.assertLess(module.evaluate(log.replace(rows[7], "raw guest payload\n"), DIGEST), len(module.GATES))
        with self.assertRaises(RuntimeError):
            module.evaluate(log.replace(rows[-1], row("system_store", "worker_end", -1)), DIGEST)

    def test_dns_failure_with_completed_worker_never_unlocks_controls(self):
        sync = row("time", "sntp_ready", 0)
        start = row("worker", "store_start", 0)
        finish = row("worker", "store_end", 0)
        http200 = row("http", "body_end", 200)
        dns = row("http", "dns_failed", 32769)
        self.assertEqual(module.catalog_checkpoint(http200 + sync + start + dns + finish), (False, True))
        self.assertEqual(module.catalog_checkpoint(sync + http200 + start + finish), (False, False))
        self.assertEqual(module.catalog_checkpoint(sync + start + dns + finish + start + http200 + finish), (True, True))
        falsely_driven = BASE + sync + start + dns + finish + "".join(row(*gate) for gate in module.GATES if gate != ("time", "sntp_ready", 0))
        self.assertEqual(module.evaluate(falsely_driven, DIGEST), 0)


    def test_only_a_stuck_install_queue_fails_fast(self):
        q = module.QUEUED_GATE
        check = module.queue_wait_since
        self.assertIsNone(check(q - 1, 200, None))  # Catalog wait is separate.
        started = check(q, 201, None)
        self.assertEqual(check(q, 230, started), 201)
        with self.assertRaisesRegex(RuntimeError, "remained queued for 30s"):
            check(q, 231, started)
        self.assertIsNone(check(q + 1, 232, started))  # Slow download is separate.


if __name__ == "__main__":
    unittest.main()
