"""Fail a wrapper gate even if synthesis completed with implicit nets."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from check_main10_ooc import check


class SynthesisChecks(unittest.TestCase):
    def test_undriven_port(self):
        header = ("synth_design -top hevc_encoder_v2_axi_top -part xczu7ev-ffvc1156-2-e "
                  "-mode out_of_context\nVivado Synthesis Flow Completed Successfully!\n")
        with tempfile.TemporaryDirectory() as tmp:
            snapshot = Path(tmp)
            for message in ("INFO: [Synth 8-11241] undeclared symbol 'cabac_bypass'",
                            "WARNING: [Synth 8-3848] Net palette_mode.cabac_bypass does not have driver."):
                (snapshot / "console.txt").write_text(header + message)
                with self.assertRaisesRegex(ValueError, "Undeclared or undriven"):
                    check(snapshot, extended=True)
