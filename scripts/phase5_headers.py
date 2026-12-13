"""Independent Annex B checks for the hierarchical +P5=5f +ZERO_L1 fixture.

This verifier deliberately accepts only the settings used in phase5_integration
and the 257-picture wrap test. HM remains the sample-level oracle.
"""
from pathlib import Path
import argparse
import re


class Bits:
    def __init__(self, ebsp):
        rbsp = ebsp.replace(b'\x00\x00\x03', b'\x00\x00')
        self.data = ''.join(format(b, '08b') for b in rbsp)
        self.index = 0

    def u(self, width=1):
        start = self.index
        self.index += width
        assert self.index <= len(self.data)
        return int(self.data[start:self.index], 2) if width else 0

    def ue(self):
        zeros = 0
        while not self.u():
            zeros += 1
        return (1 << zeros) - 1 + self.u(zeros)

    def se(self):
        v = self.ue()
        return (v + 1)//2 if v & 1 else -(v//2)


def schedule(frames):
    def b_pictures(lo, hi, layer):
        if hi-lo <= 1:
            return
        mid = (lo+hi)//2
        yield mid, layer, lo, hi
        yield from b_pictures(lo, mid, layer+1)
        yield from b_pictures(mid, hi, layer+1)

    yield 0, 0, None, None
    base = 0
    while base+1 < frames:
        length = min(16, 1 << ((frames-base-1).bit_length()-1))
        yield base+length, 0, base, None
        yield from b_pictures(base, base+length, 1)
        base += length


def check_parameter_set(b, vps):
    b.u(12 if vps else 4)
    assert b.u(3) == 4 and b.u() == 1
    if vps:
        assert b.u(16) == 65535
    assert b.u(8) == 2  # Main10
    b.u(80)
    assert b.u(8) == 153 and b.u(16) == 0
    if not vps:
        assert b.ue() == 0 and b.ue() == 1
        assert b.ue() == b.ue() and b.u() == 0
        assert [b.ue() for _ in range(3)] == [2, 2, 4]
    explicit = b.u()
    levels = [tuple(b.ue() for _ in range(3)) for _ in range(5 if explicit else 1)]
    assert levels == [(7, 4, 0)] * len(levels)
    if not vps:
        for _ in range(6):
            b.ue()
        assert b.u(2) == 2  # scaling enabled, data in PPS
        b.u()  # AMP
        assert b.u(2) == 2 and b.ue() == 0  # SAO, no PCM, inline RPS
        assert b.u() == 1 and b.ue() == 0 and b.u() == 1  # LT and TMVP


def check_pps(b):
    assert b.ue() == b.ue() == 0
    assert b.u(7) in (0, 2)
    assert b.ue() == b.ue() == 0
    initial = 26 + b.se()
    b.u(2)
    if b.u():
        b.ue()
    b.se()
    b.se()
    cqp = b.u()
    assert b.u(2) == 3 and b.u(4) == 1  # WP, WBP, no tiles/WPP
    deblock = b.u()
    if deblock:
        assert b.u(2) == 2
        b.se()
        b.se()
    assert b.u() == 1
    values, dc = [], []
    for size in range(4):
        side = 4 if size == 0 else 8
        scan = sorted(range(side**2), key=lambda i: (i//side + i%side, i%side))
        for matrix in range(0, 6, 3 if size == 3 else 1):
            assert b.u() == 1, (size, matrix)
            prev = 8
            if size > 1:
                prev += b.se()
                dc.append(prev)
            raster = [0] * len(scan)
            for k in scan:
                prev = (prev + b.se()) % 256
                raster[k] = prev
            values.extend(raster)
    assert values == [8 + (i*17+7) % 29 for i in range(992)]
    assert dc == list(range(12, 20)) and b.u() == 0
    return initial, cqp, deblock


def check_weights(b, refs, poc, means):
    assert b.ue() == 6 and b.se() == 0
    for active in refs:
        assert all(b.u() for _ in range(2*len(active)))
        for ref in active:
            for comp in range(3):
                w, delta = 64+b.se(), b.se()
                off = delta if comp == 0 else max(-128, min(127, delta+128-((128*w) >> 6)))
                assert -128 <= off <= 127 and 0 < w < 128
                if means:
                    cur, old = means[poc][comp], means[ref][comp]
                    diff = cur - old
                    expected = 68 if diff > 8 else 60 if diff < -8 else 65 if diff > 0 else 63 if diff < 0 else 64
                    bias = (cur*64-old*expected+128)//256 if comp == 0 else (diff+2)//4 + 128-2*expected
                    assert (w, off) == (expected, bias), (poc, ref, comp, w, off, expected, bias)


def check(path, frames, qp, ramp=False):
    sequence = list(schedule(frames))
    means = None
    if ramp:
        means = [(338+(i*7)%80, 440+(i*7)%80, 440+(i*7)%80) for i in range(frames)]
    result = dict(pictures=0, leaves=0, checksums=0, lt_entries=0, wraps=[])
    parameter_sets = []
    live = set()
    for raw in re.split(b'\x00\x00+\x01', Path(path).read_bytes())[1:]:
        typ, tid = (raw[0] >> 1) & 63, (raw[1] & 7)-1
        b = Bits(raw[2:])
        if typ in (32, 33, 34):
            parameter_sets.append(typ)
            if typ == 34:
                init_qp, cqp, db = check_pps(b)
            else:
                check_parameter_set(b, typ == 32)
            continue
        if typ == 36:  # end_of_seq_rbsp
            assert result['pictures'] == frames and tid == 0
            continue
        if typ == 40:
            assert tid == sequence[result['pictures']-1][1]
            result['checksums'] += 1
            continue
        poc, expected_tid, lo, hi = sequence[result['pictures']]
        result['pictures'] += 1
        assert tid == expected_tid and typ == (19 if not poc else 0 if tid == 4 else 1), (poc, tid, typ)
        result['leaves'] += int(tid == 4)
        assert b.u() == 1
        if not poc:
            b.u()
        assert b.ue() == 0 and b.ue() == (2 if not poc else 0 if tid else 1)
        if poc:
            assert b.u(8) == poc % 256 and b.u() == 0
            counts = [b.ue(), b.ue()]
            kept, used = set(), []
            for n, sign in zip(counts, (-1, 1)):
                target = poc
                for _ in range(n):
                    target += sign*(1+b.ue())
                    kept.add(target)
                    if b.u():
                        used.append(target)
            assert used == ([lo, hi] if tid else [lo]), (poc, used)
            anchor = ((poc-1)//32)*32
            lt = poc-anchor > 16
            assert b.ue() == int(lt)
            if lt:
                result['lt_entries'] += 1
                lsb, active, msb = b.u(8), b.u(), b.u()
                assert (lsb, active, msb) == (anchor % 256, int(not tid), 1)
                cycle = b.ue()
                assert cycle == poc//256 - anchor//256
                if cycle:
                    result['wraps'].append(dict(poc=poc, anchor=anchor, msb_present=msb, cycle=cycle))
                kept.add(anchor)
                if active:
                    used.append(anchor)
            assert kept <= live and len(kept) < 8, (poc, kept, live)
            live = kept
            assert b.u() == 1  # TMVP
        if tid < 4:
            live.add(poc)
        b.u(2)  # SAO
        if poc:
            lists = [used, used[::-1]] if tid else [used]
            if b.u():
                assert [1+b.ue() for _ in lists] == list(map(len, lists))
            else:
                assert len(used) == 1
            if tid:
                assert b.u() == 1 and b.u() == 0  # zero L1 MVD, collocated from L1
            if len(used) > 1:
                assert b.ue() == 0
            check_weights(b, lists, poc, means)
            assert b.ue() == 0
        assert init_qp + b.se() == qp
        if cqp:
            b.se()
            b.se()
        if db:
            assert b.u(2) == 2
            b.se()
            b.se()
        assert b.u(2) == 1  # slice loop filter flag, alignment bit
        assert b.u(-b.index % 8) == 0
    assert parameter_sets == [32, 33, 34] and result['pictures'] == result['checksums'] == frames
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('path', type=Path)
    parser.add_argument('--qp', type=int, default=22)
    parser.add_argument('--frames', type=int, default=257)
    parser.add_argument('--ramp', action='store_true')
    args = parser.parse_args()
    print(check(args.path, args.frames, args.qp, args.ramp))
