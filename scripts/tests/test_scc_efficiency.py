"""Reject comparisons with missing activation, mismatched clips or unusable RD curves."""
from array import array
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from scc_efficiency import QPS, activity, compare, compare_activity, interval, psnr, verify_curve


class EfficiencyChecks(unittest.TestCase):
    def test_luma_uses_display_order_and_full_depth(self):
        # Two 2x2 4:2:0 frames. Chroma errors must not leak into Y PSNR.
        ref = array("H", [0]*12)
        out = array("H", [0, 0, 0, 0, 500, 500, 2, 2, 2, 2, 500, 500])
        self.assertAlmostEqual(psnr(ref, out, 10, 4, 2, 1), 57.187212, places=4)
        with self.assertRaises(ValueError):
            psnr(ref, out[:-1], 10, 4, 2, 1)
        with self.assertRaises(ValueError):
            psnr(ref, ref, 10, 4, 2, 1)

    def test_tools_must_be_selected(self):
        log = ("IBC surface writes=256 reads=0 local=196 matches=1\n"
               "IBC selected idr=1 p=0 b=0 odd420=0 far=0 weighted=0\n"
               "COPY poc=0 x=32 y=8 n=8 dx=-32 dy=0\nPALETTE poc=0 x=0 y=0 n=8 entries=3\n")
        self.assertEqual(activity(log, 0xc5), (1, 1))
        self.assertEqual(activity("", 5), (0, 0))
        for text, code in ((log, 5), ("", 0xc5), (log, 0x45), (log, 0x85),
                           (log.replace("idr=1", "idr=2"), 0xc5)):
            with self.assertRaises(ValueError):
                activity(text, code)

    def test_no_winner_must_still_have_search_evidence(self):
        probe = ("IBC surface writes=256 reads=0 local=196 matches=0\n"
                 "IBC selected idr=0 p=0 b=0 odd420=0 far=0 weighted=0\n")
        self.assertEqual(activity(probe, 0x40), (0, 0))
        with self.assertRaises(ValueError):
            activity(probe.replace("local=196", "local=0"), 0x40)
        rows = [dict(ibc=0, palette=1) for _ in QPS]
        with self.assertRaises(ValueError):
            verify_curve(rows, "both")
        rows[0]["ibc"] = 3
        verify_curve(rows, "both")

    def test_activation_control_and_no_win_classification(self):
        rows = [dict(ibc=0, palette=0) for _ in QPS]
        self.assertEqual(compare_activity(rows, "ibc", dict(ibc=2, palette=0)), ["ibc"])
        with self.assertRaises(ValueError):
            compare_activity(rows, "ibc", dict(ibc=0, palette=0))
        with self.assertRaises(ValueError):
            compare_activity(rows, "off", dict(ibc=2, palette=0))

    def test_reversed_points_do_not_produce_a_savings_claim(self):
        a = [dict(qp=q, bytes=1600-200*i, y_psnr=42-i*3, cycles=100, input_sha256="clip")
             for i, q in enumerate(QPS)]
        for change in (dict(y_psnr=37), dict(bytes=1300)):
            b = [*a[:-1], dict(a[-1], **change)]
            self.assertIsNone(interval(a, b, QPS)["bd_rate_pct"])
            self.assertTrue(interval(a, b, QPS)["reason"])
        self.assertEqual(interval(a, a, QPS)["bd_rate_pct"], 0)
        with self.assertRaises(ValueError):
            interval(a, a[:-1], QPS)

    def test_known_rate_and_cycle_ratio(self):
        anchor = [dict(qp=q, bytes=1600-200*i, y_psnr=42-i*3, cycles=100, input_sha256="clip")
                  for i, q in enumerate(QPS)]
        other = [dict(r, bytes=r["bytes"]//2, cycles=120) for r in anchor]
        result = compare(anchor, other)
        self.assertAlmostEqual(result["bd_rate_pct"], -50, places=6)
        self.assertAlmostEqual(result["cycle_delta_pct"], 20)
        self.assertEqual(result["overlap_db"], [33, 42])
        for change in (dict(y_psnr=39), dict(input_sha256="other"), dict(qp=32),
                       dict(bytes=0), dict(cycles=0), dict(y_psnr=float("nan"))):
            with self.assertRaises(ValueError):
                compare(anchor, [dict(other[0], **change), *other[1:]])
        with self.assertRaises(ValueError):
            compare(anchor, other[:-1])
        with self.assertRaises(ValueError):
            compare(anchor, [dict(r, y_psnr=r["y_psnr"]-20) for r in other])
