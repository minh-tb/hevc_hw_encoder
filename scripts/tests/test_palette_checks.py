"""Palette hardware decisions must be visible at the independent decoder."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ibc_checks import compare_trace
from palette_checks import check_decisions


class PaletteChecks(unittest.TestCase):
    first = "PALETTE poc=0 x=0 y=0 n=8 entries=1 reuse=0 runs=1 escapes=0 bypass=1 sad=0\n"
    second = "PALETTE poc=0 x=0 y=64 n=8 entries=1 reuse=1 runs=1 escapes=0 bypass=1 sad=0\n"

    def test_decoder_evidence(self):
        events = "SCC PLT 0\nCAB C 1 1 0\nCAB E 2 2 0\n"
        log = self.first + "BIN 0 C 1 0\nBIN 1 E 1 0\nBIN 2 E 0 0\n"
        self.assertEqual(compare_trace(events, log, "test", "PLT"), (1, 3))
        for bad in (events.replace("PLT", "IBC"), events.replace("PLT 0", "PLT 1"),
                    events.replace("E 2 2", "E 2 3"), events + "SCC PLT 0\n"):
            with self.assertRaises(ValueError):
                compare_trace(bad, log, "test", "PLT")

    def test_predictor_checks(self):
        log = self.first + self.second
        self.assertEqual(check_decisions(log, "dependent", True)["reuse"], 1)
        for bad in ("", self.first, log.replace("reuse=1", "reuse=0"),
                    log.replace("runs=1", "runs=2"), log.replace("sad=0", "sad=3"),
                    log.replace("escapes=0", "escapes=1"), log.replace("bypass=1", "bypass=0")):
            with self.assertRaises(ValueError):
                check_decisions(bad, "dependent", True)
        with self.assertRaises(ValueError):
            check_decisions(log, "independent", True)
