"""Reject missing CCP syntax or silent zero-CBF reconstruction shortcuts."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ccp_checks import activation


class CcpChecks(unittest.TestCase):
    line = ("CCP cb=5 cr=3 zero_cb=2 zero_cr=1 fix_cb=31 fix_cr=4 "
            "intra=6 inter=2 pos=4 neg=4 off=5 inverse=8")

    def test_measured_counts(self):
        self.assertEqual(activation(self.line)["zero_cr"], 1)

    def test_incomplete_counts(self):
        for invalid in ("", self.line + "x", self.line + "\n" + self.line,
                        self.line.replace("zero_cb=2", "zero_cb=0"),
                        self.line.replace("zero_cr=1", "zero_cr=4"),
                        self.line.replace("fix_cr=4", "fix_cr=0"),
                        self.line.replace("fix_cb=31", "fix_cb=0"),
                        self.line.replace("pos=4", "pos=0"),
                        self.line.replace("inter=2", "inter=0"),
                        self.line.replace("inverse=8", "inverse=5")):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                activation(invalid)
