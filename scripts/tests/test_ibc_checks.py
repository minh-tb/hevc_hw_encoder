"""Non-vacuous acceptance criteria for the IBC storage probes."""
import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ibc_checks import check_counts


class SurfaceChecks(unittest.TestCase):
    def test_wide(self):
        valid = "IBC surface writes=1152 reads=15 local=142 matches=157\n"
        self.assertEqual(check_counts(valid, 1152, True)["reads"], 15)
        for bad in ("", valid + valid, valid.replace("1152", "1153"),
                    valid.replace("15 ", "0 "), valid.replace("142", "0"),
                    valid.replace("157", "0")):
            with self.assertRaises(ValueError):
                check_counts(bad, 1152, True)

    def test_region(self):
        local = "IBC surface writes=1536 reads=0 local=42 matches=42\n"
        self.assertEqual(check_counts(local, 1536, False)["local"], 42)
        with self.assertRaises(ValueError):
            check_counts(local.replace("reads=0", "reads=1"), 1536, False)
        with self.assertRaises(ValueError):
            check_counts(local, 1536, True)
        with self.assertRaises(ValueError):
            check_counts(local, 0, False)
        self.assertEqual(check_counts("", 0, False)["writes"], 0)


if __name__ == "__main__":
    unittest.main()
