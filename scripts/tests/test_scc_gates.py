"""Negative tests for the SCC release gates."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from setup_coverage import validate_endpoints, register_fmax
from scc_baseline import compare_rows, frame_cycles


class GateTests(unittest.TestCase):
    def test_negative_setup(self):
        rows = [("-1.814", "top/q/C", "top/u/p/D"), ("-.100", "top/f/C", "top/v/D")]
        validate_endpoints(rows, -1.814, -1.914, 2, characterize=True)
        for invalid in (rows[:1], rows + rows, rows[:1] * 2, rows[::-1][:1]):
            with self.assertRaises(ValueError):
                validate_endpoints(invalid, -1.814, -1.914, 2, characterize=True)
        with self.assertRaises(ValueError):
            validate_endpoints(rows, -1.814, -1.914, 2)
        with self.assertRaises(ValueError):
            validate_endpoints([], -0.001, 0, 0)
        validate_endpoints([], 0, 0, 0)

    def test_slack(self):
        path = "Slack (VIOLATED) : -1.814ns\nRequirement: 6.667ns (clk rise@6.667ns - clk rise@0.000ns)"
        with self.assertRaises(ValueError):
            register_fmax(path)
        path += "\n(rising edge-triggered cell FDRE clocked by clk ...)" * 2
        self.assertAlmostEqual(register_fmax(path), 117.910624, places=5)
        with self.assertRaises(ValueError):
            register_fmax(path.replace("6.667ns", "13.334ns"))

    def test_frame_cycles(self):
        log = ("Time=55000: [CTU_RASTER] Frame started. Latching slice_type=2, qp=27\n"
               "Time=155000: [HEVC_TOP] sync_frame_done_pulse asserted!\n")
        self.assertEqual(frame_cycles(log, 1), [10])
        with self.assertRaises(ValueError):
            frame_cycles(log, 2)

    def test_only_relax_v2_cycles(self):
        for profile in ("v1", "v2"):
            row = dict(profile=profile, suite="stream", case="case1", cycles=[4], recon="abc")
            slower = dict(row, cycles=[5])
            changed = dict(row, recon="xxx")
            compare_rows([row], [row])
            with self.assertRaises(ValueError):
                compare_rows([row], [slower])
            for invalid in ([], [changed], [row, row]):
                with self.assertRaises(ValueError):
                    compare_rows([row], invalid, rebaseline_v2=True)
            if profile == "v2":
                compare_rows([row], [slower], rebaseline_v2=True)
            else:
                with self.assertRaises(ValueError):
                    compare_rows([row], [slower], rebaseline_v2=True)
