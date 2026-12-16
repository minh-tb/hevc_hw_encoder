"""Fast negative checks for the monochrome conformance gate."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from depth_checks import check_mono, fixture, CASES


class MonochromeChecks(unittest.TestCase):
    valid = ("MONO frames=1 luma=4096 dpb_read_bursts=256 "
             "dpb_write_bytes=8344 writes=4172 chroma=0")

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.trace = self.root / "decoder.log"
        self.trace.write_bytes(b"parsed chroma_format_idc = 0\\n")

    def verify(self, line):
        return check_mono(self.trace, line, CASES[0])

    def test_rewrites_are_counted_separately(self):
        counts = self.verify(self.valid)
        self.assertEqual(counts["luma_samples"], 4096)
        self.assertEqual(counts["border_rewrites"], 76)

    def test_incomplete_or_chroma_traffic_rejected(self):
        for old, new in (("frames=1", "frames=0"), ("4096", "4095"),
                         ("8344", "8342"), ("bursts=256", "bursts=0"),
                         ("chroma=0", "chroma=1"), ("MONO", "OTHER")):
            with self.subTest(old=old), self.assertRaises(ValueError):
                self.verify(self.valid.replace(old, new))

    def test_chroma_syntax_rejected(self):
        for field in ("slice_cr_qp_offset", "slice_sao_chroma_flag",
                      "delta_chroma_log2_weight_denom", "chroma_weight_l1_flag"):
            self.trace.write_text(f"parsed {field} = 0")
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "chroma syntax"):
                self.verify(self.valid)

    def test_no_dummy_input_planes(self):
        source = fixture(CASES[0], 12, self.root, mono=True)
        self.assertEqual(len(source), 4096)
        self.assertGreater(max(source), 1023)
        self.assertEqual(list(self.root.glob("*.hex")), [self.root / "in_y.hex"])
