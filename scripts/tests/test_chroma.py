"""Counter and display-window tests for the full-chroma conformance runs."""
from array import array
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from depth_checks import check_chroma, require_chroma, crop_planar, check_scaling


class ChromaChecks(unittest.TestCase):
    def test_geometry_and_presence(self):
        for fmt, line in ((2, "CHROMA dual_422=13 full_444=0"),
                          (3, "CHROMA dual_422=0 full_444=21")):
            with self.subTest(fmt=fmt):
                counters = check_chroma("case", line, fmt)
                self.assertEqual(sum(counters.values()), 13 if fmt == 2 else 21)
                for bad in ("", line + "x", line + "\n" + line, line.replace("=0", "=1")):
                    with self.assertRaises(ValueError):
                        check_chroma("case", bad, fmt)
                with self.assertRaises(ValueError):
                    check_chroma("case", line, 5 - fmt)

    def test_each_depth_requires_its_own_activation(self):
        for fmt, key in ((2, "dual_422"), (3, "full_444")):
            data = [{"depth": d, key: 1} for d in (8, 10, 12)]
            data.append({"depth": 12, key: 0})
            self.assertEqual(require_chroma(data, fmt), {8: 1, 10: 1, 12: 1})
            for d in (8, 10, 12):
                with self.subTest(fmt=fmt, depth=d), self.assertRaises(ValueError):
                    require_chroma([row for row in data if row["depth"] != d or not row[key]], fmt)

    def test_each_plane_cropped_at_its_own_stride(self):
        for fmt, lengths, indices in (
                (0, 12, [0, 1, 4, 5]),
                (2, 24, [0, 1, 4, 5, 12, 14, 18, 20]),
                (3, 36, [0, 1, 4, 5, 12, 13, 16, 17, 24, 25, 28, 29])):
            for typ in ("B", "H"):
                source = array(typ, range(lengths))
                got = crop_planar(source.tobytes(), source.itemsize, 4, 3, 2, 1, fmt)
                self.assertEqual(got, array(typ, indices).tobytes())

    def test_incomplete_or_incorrect_scaling_list(self):
        for suffix in ("", "parsed scaling_list_delta_coef = 8"):
            with self.assertRaises(ValueError):
                check_scaling(["parsed scaling_list_enabled_flag = 1",
                               "parsed sps_scaling_list_data_present_flag = 0",
                               "parsed pps_scaling_list_data_present_flag = 1",
                               "parsed scaling_list_pred_mode_flag = 1", suffix])

    def test_partial_chroma_pair_rejected(self):
        with self.assertRaises(ValueError):
            crop_planar(bytes(24), 1, 4, 3, 1, 1, 2)
