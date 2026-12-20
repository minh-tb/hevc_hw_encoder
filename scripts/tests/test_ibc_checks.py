"""Non-vacuous acceptance criteria for the IBC storage probes."""
import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ibc_checks import check_counts, selection_counts, compare_trace


class SurfaceChecks(unittest.TestCase):
    def test_wide(self):
        valid = "IBC surface writes=1152 reads=15 local=142 matches=157\n"
        self.assertEqual(check_counts(valid, 1152, True)["reads"], 15)
        for bad in ("", valid + valid, valid.replace("1152", "1153"),
                    valid.replace("15 ", "0 "), valid.replace("142", "0"),
                    valid.replace("157", "0")):
            with self.assertRaises(ValueError):
                check_counts(bad, 1152, True)

    def test_positive_counters(self):
        report = "IBC selected idr=1 p=2 b=3 odd420=1 far=1 weighted=2\n"
        self.assertEqual(selection_counts(report)["weighted"], 2)
        for invalid in ("", report + report, report.replace("odd420=1 ", "")):
            with self.assertRaises(ValueError):
                selection_counts(invalid)

    def test_decoder_order_and_grouped_ep(self):
        events = "SCC IBC 2\nCAB C 1 1 26\nCAB E 3 5 0\nCAB T 1 1 0\n"
        log = ("COPY poc=2 x=8 y=0\nBIN 2 C 1 24\nBIN 2 E 1 0\n"
               "BIN 2 E 0 0\nBIN 2 E 1 0\nBIN 2 T 1 0\n")
        self.assertEqual(compare_trace(events, log, "fixture"), (1, 5))
        for invalid in (log.replace("poc=2", "poc=1"), log.replace("C 1", "C 0"),
                        log.replace("E 0", "E 1"), log.replace("T 1", "C 1"),
                        log[:-12], log + "BIN 2 T 1 0\n"):
            with self.assertRaises(ValueError):
                compare_trace(events, invalid, "fixture")
        with self.assertRaises(ValueError):
            compare_trace(events.replace("SCC IBC 2\n", ""), log, "fixture")

    def test_region(self):
        local = "IBC surface writes=1536 reads=0 local=42 matches=42\n"
        self.assertEqual(check_counts(local, 1536, False)["local"], 42)
        with self.assertRaises(ValueError):
            check_counts(local.replace("reads=0", "reads=1"), 1536, False)
        with self.assertRaises(ValueError):
            check_counts(local, 1536, True)
        with self.assertRaises(ValueError):
            check_counts(local, 0, False)
        self.assertEqual(check_counts("", 0, False)["writes"], 0)


if __name__ == "__main__":
    unittest.main()
