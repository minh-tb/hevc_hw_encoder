"""Guard the RDPCM acceptance checks against empty or inconsistent summaries."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rdpcm_checks import activation, check, STRIPES


class RdpcmChecks(unittest.TestCase):
    line = ("RDPCM intra_bypass=0 intra_ts=37 inter_bypass=0 inter_ts=2 hor=28 ver=11 "
            "sizes=0 off=4 dirs=2 trials=100 wins=56")

    def test_measured_counts(self):
        result = activation(self.line, "skip")
        self.assertEqual(result["inter_ts"], 2)
        self.assertEqual(result["off"], 4)

    def test_both_prediction_types_and_signalling_required(self):
        for invalid in ("", self.line+"x", self.line+"\n"+self.line,
                        self.line.replace("dirs=2", "dirs=3"),
                        self.line.replace("wins=56", "wins=0"),
                        self.line.replace("inter_ts=2", "inter_ts=0").replace(
                            "dirs=2", "dirs=0").replace("hor=28", "hor=26")):
            with self.subTest(line=invalid), self.assertRaises(ValueError):
                activation(invalid, "skip")
        with self.assertRaises(ValueError):
            activation(self.line, "bypass")

    def test_large_implicit_transforms(self):
        line = ("RDPCM intra_bypass=5 intra_ts=0 inter_bypass=0 inter_ts=0 hor=5 ver=0 "
                "sizes=7 off=0 dirs=0 trials=0 wins=0")
        activation(line, "medium")
        with self.assertRaises(ValueError):
            activation(line, "fine")

    def test_monochrome_preserves_zero_chroma_traffic(self):
        with TemporaryDirectory() as output:
            folder = Path(output) / "400/skip_10"
            folder.mkdir(parents=True)
            (folder / "rtl.log").write_text(self.line)
            (folder / "decoder.log").write_text(
                "parsed sps_extension_present_flag = 1\nparsed implicit_rdpcm_enabled_flag = 1\n"
                "parsed explicit_rdpcm_enabled_flag = 1\n")
            with patch("rdpcm_checks.run_case", return_value=dict(case="skip_10", chroma=0)):
                row = check(None, Path(output), None, (0, 10, STRIPES[0]))
            self.assertEqual((row["sampling"], row["chroma"]), ("400", 0))
