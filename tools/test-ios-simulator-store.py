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
        log = BASE + "".join(rows)
        self.assertEqual(module.evaluate(log, DIGEST), len(module.GATES))
        self.assertEqual(module.evaluate(log, "b" * 64), 0)
        self.assertLess(module.evaluate(log.replace(accepted, ""), DIGEST), len(module.GATES))
        self.assertLess(module.evaluate(log.replace(rows[-1], ""), DIGEST), len(module.GATES))
        self.assertLess(module.evaluate(log.replace(rows[3], ""), DIGEST), len(module.GATES))
        self.assertLess(module.evaluate(log.replace(rows[7], "raw guest payload\n"), DIGEST), len(module.GATES))
        with self.assertRaises(RuntimeError):
            module.evaluate(log.replace(rows[-1], row("system_store", "worker_end", -1)), DIGEST)

if __name__ == "__main__":
    unittest.main()
