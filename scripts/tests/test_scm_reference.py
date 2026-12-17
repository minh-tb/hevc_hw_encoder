"""Run with python -B -m unittest discover -s scripts/tests."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import scm_reference as scm


class ReferenceTests(unittest.TestCase):
    def test_planes(self):
        for chroma, scale in ((400, 2), (420, 3), (444, 6)):
            for depth in (8, 10):
                data = scm.screen(2, chroma, depth)
                self.assertEqual(len(data), 128 * 128 * scale * (1 if depth == 8 else 2))
                self.assertNotEqual(data[:len(data)//2], data[len(data)//2:])
                self.assertEqual(data, scm.screen(2, chroma, depth))

    def test_trace(self):
        log = "CAB C 1 1 13\nCAB E 0 0 0\nCAB E 3 6 0\nCAB T 1 1 0\nSCC PLT 0\nSCC IBC 2\n"
        self.assertEqual(scm.trace_counts(log), dict(ibc=1, palette=1, regular=1, bypass=3, trm=1))
        for bad in ("", "CAB E 2 4 0", "CAB C 1 2 0", "CAB T 1 0 0", "CAB E 0 0 0"):
            with self.assertRaises(ValueError):
                scm.trace_counts(bad)

    def test_reconstruction(self):
        scm.compare(b"\0\0", b"\0\0", 2)
        for a, b in ((b"\0", b"\0"), (b"\0\0", b"\0"), (b"\0\0", b"\0\1")):
            with self.assertRaises(ValueError):
                scm.compare(a, b, 2)
