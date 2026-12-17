"""Protect the active-picture and padded-transfer checks at the IP ceiling."""
from array import array
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ceiling_checks import check_trace, compare_pixels, plane


class CeilingTests(unittest.TestCase):
    def test_tail(self):
        for fmt in (5, 11):
            for c in range(3):
                samples = plane(136, 136, fmt, c)
                size = 68 if c and fmt == 5 else 136
                self.assertEqual(len(samples), size**2)
                self.assertNotEqual(samples[-size-1], samples[-1])
                self.assertNotEqual(samples[-2], samples[-1])
                self.assertLess(max(samples), 4096 if fmt == 11 else 1024)
                if fmt == 11:
                    self.assertGreater(max(samples), 1023)

    def test_trace(self):
        line = "FRAME fmt=0b width=1920 height=1080 samples=2088960 ends=510 starts=1"
        check_trace(line, 1920, 1080, 11)
        for bad in ("", line+"\n"+line, line.replace("2088960", "2073600"),
                    line.replace("510", "509"), line.replace("0b", "05"), line.replace("starts=1", "starts=0"), line+"\n[ERROR]"):
            with self.assertRaises(ValueError):
                check_trace(bad, 1920, 1080, 11)

    def test_planes(self):
        pixels = array("H", [0, 1023, 1024, 4095]).tobytes()
        compare_pixels(pixels, pixels, 8)
        for bad in (pixels[:-2], pixels+b"\0\0", pixels[:4]+b"\0\0"+pixels[6:]):
            with self.assertRaises(ValueError):
                compare_pixels(pixels, bad, 8)
        with self.assertRaises(ValueError):
            compare_pixels(pixels, pixels, 10)
