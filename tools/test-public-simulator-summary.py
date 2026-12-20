import unittest
import public_simulator_summary as summary

class PublicSummary(unittest.TestCase):
    def test_only_structured_rows_and_static_witness(self):
        rows = [
            "+1ms  First nonblank framebuffer received",
            "+01ms  QEMU: [netdiag] service=system_store stage=verify_end elapsed_ms=010 status=0",
            "+2ms  QEMU: [netdiag] service=system_store stage=blocked elapsed_ms=2 status=11",
            "+3ms  QEMU: [netdiag] service=system_store stage=worker_start elapsed_ms=2 status=0 url=https://private.example",
            "+4ms  QEMU error: private payload",
            "+5ms  Simulator Store: driving launcher controls private payload",
            "+6ms  Guest storage: network diagnostic factory sha256 " + "c" * 64,
        ]
        shown = "\n".join(summary.boot(rows))
        self.assertIn("verify_end elapsed_ms=10 status=0", shown)
        self.assertIn("First nonblank", shown)
        self.assertIn("sha256 " + "c" * 64, shown)
        self.assertNotIn("blocked", shown)
        self.assertNotIn("private", shown)
        self.assertIn("omitted lines: 4", shown)

    def test_bounded_and_no_fixture_datagrams_or_addresses(self):
        self.assertEqual(len(summary.boot(["+1ms  First nonblank framebuffer received"] * 400)),
                         summary.MAX_ROWS + 1)
        self.assertIn("answered: 2", summary.sntp(
            ["ready", "query_answered 1", "query_answered 2", "query_answered 4", "private"])[0])


if __name__ == "__main__":
    unittest.main()
