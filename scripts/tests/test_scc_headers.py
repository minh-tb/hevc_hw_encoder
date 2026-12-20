"""Independent checks for the SCC acceptance and emitted syntax gates."""
import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scc_checks import codes, check_ptl, check_extensions, check_tools, check_lists


class ScreenTests(unittest.TestCase):
    def test_codes(self):
        values = codes()
        base = [c for c in values if c < 64]
        self.assertEqual((len(base), len(set(values)), values[-1]), (30, 78, 5))
        for code in range(256):
            allowed = (code & 12) != 12 and (not code & 32 or code & 3 == 3)
            if code >= 64:
                allowed &= (code & 15) in (0, 1, 3, 4, 5, 7)
            self.assertEqual(code in values, allowed, hex(code))

    def test_counters(self):
        trace = "SCC palette_flags=64\nRDPCM intra_bypass=0 intra_ts=3 inter_bypass=0\nCCP cb=1 cr=1 inverse=4\n"
        self.assertEqual(check_tools(trace, 0xf7), (64, 3, 4))
        for invalid in (trace.replace("64", "0"), trace.replace("ts=3", "ts=0"),
                        trace.replace("inverse=4", "inverse=0"), trace + trace):
            with self.assertRaises(ValueError):
                check_tools(invalid, 0xf7)
        with self.assertRaises(ValueError):
            check_tools(trace, 0x45)

    def test_temporal_lists(self):
        log = "POC    1 TId: 1 ( B-SLICE, QP 22 ) [L0 0 ] [L1 2 ] [Checksum:000,(OK)]"
        check_lists(log, ([0], [2]))
        for invalid in ("", log + "\n" + log, log.replace("L1 2", "L1 1"), log.replace("L0 0", "L0 0 2")):
            with self.assertRaises(ValueError):
                check_lists(invalid, ([0], [2]))

    def test_constraints(self):
        # Profile idc, compatibility [9], 4 source flags, 10 PTL
        # constraints in syntax order, reserved bits, inbld and level.
        fixed = "00001001" + "0"*9 + "1" + "0"*22 + "1001"
        for code, constraints in ((0x40, "1110000011"), (0x45, "1101100011"),
                                  (0x55, "1100000011"), (0x87, "1100000011")):
            ptl = fixed + constraints + "0"*34 + "10011001"
            check_ptl(ptl, code)
            for i in (4, 17, 46, 47, 48, 53, 95):
                bad = ptl[:i] + str(1-int(ptl[i])) + ptl[i+1:]
                with self.assertRaises(ValueError):
                    check_ptl(bad, code)

    def test_scc_extensions(self):
        # sps_extension_present, SCC, currPic=1, palette=0, MV precision=0.
        check_extensions("100010000100001", 33, 0x45)
        check_extensions("01000100001001", 34, 0x45)
        for bad in ("100010000000001", "100010000100011", "10001000010001"):
            with self.assertRaises(ValueError):
                check_extensions(bad, 33, 0x45)
