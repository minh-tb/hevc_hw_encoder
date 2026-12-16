"""Integration gates must fail closed on missing RExt syntax or missing pictures."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rext_integration import cases, check_trace, check_progress, watchdog_defines
from stream_cases import STALLS

TRACE = """parsed sps_extension_present_flag = 1
parsed implicit_rdpcm_enabled_flag = 1
parsed explicit_rdpcm_enabled_flag = 1
parsed extended_precision_processing_flag = 0
parsed dependent_slice_segments_enabled_flag = 1
parsed weighted_pred_flag = 1
parsed weighted_bipred_flag = 1
parsed tiles_enabled_flag = 0
parsed entropy_coding_sync_enabled_flag = 1
parsed pps_extension_present_flag = 1
parsed cross_component_prediction_enabled_flag = 1
parsed num_entry_point_offsets = 0
POC    0 TId: 0 ( I-SLICE, QP 18 )
POC    2 TId: 0 ( P-SLICE, QP 18 )
POC    1 TId: 1 ( B-SLICE, QP 18 )
"""


class Integration(unittest.TestCase):
    def test_coverage(self):
        items = cases()
        self.assertEqual({(c, d) for c, d, _ in items}, {(c, d) for c in range(4) for d in (8, 10, 12)})
        self.assertEqual(len(items), len({(case.name, d) for c, d, case in items}))
        for c, d, case in items:
            self.assertTrue(case.picture_hash and case.has_entry_points)
            self.assertEqual(case.frames, 3)
            self.assertTrue(set(("+GOP=2", *STALLS)) <= set(case.extra))
            if case.layout >> 16:
                self.assertFalse(case.mode & 8)
                self.assertGreaterEqual(case.width, 256 * (1 + (case.layout >> 16 & 255)))
                self.assertGreaterEqual(case.height, 64 * (1 + (case.layout >> 24)))
        for fmt in (2, 3):
            sub = [case for c, _, case in items if c == fmt]
            self.assertTrue(any(s.layout >> 16 for s in sub))
            self.assertTrue(any(s.layout == 2 and s.width == s.height == 136 for s in sub))
            self.assertTrue(any(s.mode & 8 and s.layout == 0x100 for s in sub))
            self.assertEqual({s.exact for s in sub}, {True, False})

    def test_ctu_progress(self):
        for _, _, case in cases():
            partial = case.width == 136
            expected = ("CTU_WATCHDOG_LIMIT=4000000",) if partial else ()
            self.assertEqual(watchdog_defines(case), expected)
            count = ((case.width + 63)//64) * ((case.height + 63)//64)
            peak = 10612405 if partial else 7666322
            lines = [f"[PROFILER] Frame {poc} CTU {idx}: Total={peak if poc == 1 else 123} cycles"
                     for poc in (0, 2, 1) for idx in range(count)]
            self.assertEqual(check_progress("\n".join(lines), case), peak)
            for bad in (lines[:-1], lines + lines[:1], lines[:-1] + lines[:1],
                        lines + ["[ERROR] [STALL_WATCHDOG]"], [l.replace(str(peak), "16000001") for l in lines]):
                with self.assertRaises(ValueError):
                    check_progress("\n".join(bad), case)

    def test_trace(self):
        case = next(s for c, d, s in cases() if c == 3 and d == 10 and s.layout == 0x100)
        check_trace(TRACE, case, 3)
        for field in ("implicit_rdpcm_enabled", "explicit_rdpcm_enabled", "weighted_bipred",
                      "cross_component_prediction_enabled", "entropy_coding_sync_enabled"):
            with self.assertRaises(ValueError):
                check_trace(TRACE.replace(field + "_flag = 1", field + "_flag = 0"), case, 3)
        for bad in ("B-SLICE", "num_entry_point_offsets", "POC    0", "extended_precision_processing"):
            with self.assertRaises(ValueError):
                check_trace(TRACE.replace(bad, "missing"), case, 3)
        with self.assertRaises(ValueError):
            check_trace(TRACE, case, 2)
        with self.assertRaises(ValueError):
            check_trace(TRACE.replace("offsets = 0", "offsets = 1"), case, 3)

    def test_tile_entries(self):
        case = next(s for c, _, s in cases() if c == 2 and s.layout >> 16)
        trace = TRACE.replace("dependent_slice_segments_enabled_flag = 1", "dependent_slice_segments_enabled_flag = 0")
        trace = trace.replace("tiles_enabled_flag = 0", "tiles_enabled_flag = 1")
        trace = trace.replace("entropy_coding_sync_enabled_flag = 1", "entropy_coding_sync_enabled_flag = 0")
        trace = trace.replace("pps_extension_present_flag = 1", "pps_extension_present_flag = 0")
        trace = trace.replace("parsed cross_component_prediction_enabled_flag = 1\n", "")
        with self.assertRaises(ValueError):
            check_trace(trace, case, 2)
        check_trace(trace.replace("offsets = 0", "offsets = 1"), case, 2)
