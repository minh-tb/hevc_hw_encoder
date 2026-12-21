"""Palette hardware decisions must be visible at the independent decoder."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ibc_checks import compare_trace
from palette_checks import check_decisions, edge_counts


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
        self.assertEqual(check_decisions(log, "dependent", 0x87, 2)["reuse"], 1)
        for bad in ("", self.first, log.replace("reuse=1", "reuse=0"),
                    log.replace("runs=1", "runs=2"), log.replace("sad=0", "sad=3"),
                    log.replace("escapes=0", "escapes=1"), log.replace("bypass=1", "bypass=0")):
            with self.assertRaises(ValueError):
                check_decisions(bad, "dependent", 0x87, 2)
        with self.assertRaises(ValueError):
            check_decisions(log, "independent", 0x80, 2)

    def test_component_levels_and_delta(self):
        decision = "PALETTE poc=0 x=8 y=0 n=8 entries=3 reuse=1 runs=27 escapes=5 bypass=1 sad=0\n"
        log = decision + "PLT_DQP bypass=1 delta=-2\n"
        self.assertEqual(check_decisions(log, "bypass_85", 0x85, 1)["levels"], 5)
        for bad in (decision, log.replace("escapes=5", "escapes=9"), log.replace("delta=-2", "delta=0"),
                    log.replace("DQP bypass=1", "DQP bypass=0"), log.replace("sad=0", "sad=1")):
            with self.assertRaises(ValueError):
                check_decisions(bad, "bypass_85", 0x85, 1)
        with self.assertRaises(ValueError):
            check_decisions(log.replace("escapes=5", "escapes=0"), "runs_only", 0x85, 1)

    def test_mixed_edge_write_masks(self):
        log = ("PLT_OWNER frame=0 x=0 y=0 n=8 palette=1 intra=1 protected=0\n"
               "PLT_OWNER frame=0 x=8 y=0 n=8 palette=0 intra=0 protected=0\n"
               "PLT_EDGE frame=0 x=7 y=0 vert=1 q=0 bs=2 write=0 changed=1\n"
               "PLT_EDGE frame=0 x=8 y=0 vert=1 q=1 bs=2 write=1 changed=1\n")
        self.assertEqual(edge_counts(log), dict(inter=2, palette_masked=1, adjacent_filtered=1))
        for bad in (log.replace("bs=2", "bs=1"), log.replace("write=0", "write=1"),
                    log.replace("write=1", "write=0")):
            with self.assertRaises(ValueError):
                edge_counts(bad)
