"""Guard the ordered format matrix and its acceptance criteria."""
import itertools
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from format_checks import matrix, validate, check_trace


class FormatMatrix(unittest.TestCase):
    def test_sequence(self):
        order = matrix()
        self.assertEqual(len(order), 164)
        self.assertEqual(order[0], (5, "ramp"))
        self.assertEqual(order[-1], order[0])
        self.assertEqual(len(set(order)), 42)
        self.assertEqual({(a[0], b[0]) for a, b in zip(order, order[1:145])},
                         set(itertools.product(range(12), repeat=2)))
        for a, b in zip(order, order[1:]):
            self.assertNotEqual(a, b)
        legal = set(range(12)) | set(range(16, 28)) | {35, 39, 43, 51, 55, 59}
        self.assertEqual({fmt for fmt, _ in order}, legal)

    def test_broken_order(self):
        order = matrix()
        repeat = next(i for i in range(1, 145) if order[i][0] == order[i-1][0])
        for bad in (order[:-1], order[:144] + order[145:],
                    order[:repeat] + [order[repeat-1]] + order[repeat+1:],
                    order[:145] + [(0x25, "stripe")] + order[146:]):
            with self.assertRaises(ValueError):
                validate(bad)

    def test_trace(self):
        order = matrix()
        lines = ["PASS AXI rejected 178 invalid format bytes"]
        lines += [f"FORMAT seq={i} code={fmt:02x} samples=4096" for i, (fmt, _) in enumerate(order, 1)]
        lines += ["PASS AXI format matrix without reset"]
        check_trace("\n".join(lines), order)
        for bad in (lines[:-1], lines[1:], lines[:4]+lines[5:], lines[:5]+lines[4:],
                    [v.replace("4096", "4095") for v in lines],
                    [v.replace("code=05", "code=07") for v in lines]):
            with self.assertRaises(ValueError):
                check_trace("\n".join(bad), order)
