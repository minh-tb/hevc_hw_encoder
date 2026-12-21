"""Fail closed on incomplete combined SCC motion and list evidence."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from scc_integration import check_references, check_activity


class CombinedChecks(unittest.TestCase):
    lists = ("POC 0 TId: 0 ( P-SLICE, QP 22 ) [L0 0 ] [L1 ]\n"
             "POC 2 TId: 0 ( P-SLICE, QP 22 ) [L0 0 2 ] [L1 ]\n"
             "POC 1 TId: 1 ( B-SLICE, QP 22 ) [L0 0 2 1 ] [L1 2 0 ]\n")
    log = ("IBC selected idr=1 p=1 b=1 odd420=0 far=0 weighted=2\n" +
           "".join(f"COPY poc={p} x=0 y=0 n=8 dx=-8 dy=0 ex=0 ey=0\n"
                   f"PU poc={p} x=0 y=0 n=8 part=0 dir=0 refs=2 merge=0\n"
                   f"PALETTE poc={p} x=8 y=0 n=8 entries=2 reuse=1 runs=6 escapes=3 bypass=1 sad=0\n"
                   for p in (0, 2, 1)))

    def test_reference_order(self):
        check_references(self.lists, 3)
        for bad in (self.lists.replace("2 0 ]", "2 1 ]"), self.lists.replace("0 2 1", "0 1 2"),
                    self.lists.replace("B-SLICE", "P-SLICE"), self.lists + self.lists):
            with self.assertRaises(ValueError):
                check_references(bad, 3)

    def test_both_tools_and_weighted_counts(self):
        check_activity(self.log, 3, True)
        for bad in (self.log.replace("weighted=2", "weighted=1"),
                    self.log.replace("COPY poc=1", "COPY poc=2"),
                    self.log.replace("PALETTE poc=1", "PALETTE poc=2"),
                    self.log.replace("escapes=3", "escapes=0"),
                    self.log.replace("PALETTE poc=2 x=8", "PALETTE poc=2 x=0")):
            with self.assertRaises(ValueError):
                check_activity(bad, 3, True)
