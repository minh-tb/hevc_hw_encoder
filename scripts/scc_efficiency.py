"""Four-QP, paired SCC efficiency measurements on deterministic mixed screen content."""
import argparse
from array import array
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import math
from pathlib import Path
import re
import tempfile

from calc_bd_rate import bd_rate
from hm_monochrome import decoder
from ibc_checks import selection_counts
from rtl_sources import ROOT
from scc_baseline import frame_cycles
from scc_checks import encode
from scc_integration import source
from stream_cases import Stream
from stream_checks import check_decoder, require
from verify import ENCODER_DEFINES, compile_verilator_tb, run_cmd

QPS = (22, 27, 32, 37)
SWEEP = (17, *QPS)
MODES = {"off": 0, "ibc": 0x40, "palette": 0x80, "both": 0xc0}
# Each clip has identical content across the four modes and all QPs.
CLIPS = [(fmt, 1) for fmt in (0, 4, 1, 5, 3, 7)] + [(5, 3), (3, 3)]


def psnr(raw, recon, depth, pixels, frames, chroma):
    stride = pixels * (2, 3, 4, 6)[chroma] // 2
    require(len(raw) == len(recon) == stride * frames, "incomplete planar samples")
    sse = sum((raw[i] - recon[i])**2 for start in range(0, len(raw), stride)
              for i in range(start, start + pixels))
    require(sse > 0, "lossless point has no finite PSNR")
    return 10 * math.log10(((1 << depth) - 1)**2 * pixels * frames / sse)


def activity(log, code):
    copies = len(re.findall(r"^COPY poc=\d+ ", log, re.M))
    palette = len(re.findall(r"^PALETTE poc=\d+ ", log, re.M))
    probes = re.findall(r"^IBC surface writes=(\d+) reads=\d+ local=(\d+) matches=\d+$", log, re.M)
    require(len(probes) == int(bool(code & 64)), "missing or unexpected IBC surface")
    require(not copies or code & 64, "unexpected IBC win")
    require(not palette or code & 128, "unexpected Palette win")
    if code & 64:
        require(all(int(v) > 0 for v in probes[0]), "inactive IBC search")
        counts = selection_counts(log)
        require(copies == sum(counts[k] for k in ("idr", "p", "b")), "IBC count mismatch")
    return copies, palette


def verify_curve(rows, mode):
    # Keep high-QP points even when the search found no winning CU.
    # encode() checks the Palette flags, activity() checks IBC traffic at each QP.
    for name in ("ibc", "palette"):
        require(any(row[name] > 0 for row in rows) == (mode in (name, "both")),
                f"{mode} curve has incorrect {name} activation")


def compare_activity(rows, mode, exact):
    """Do not credit a search-only result as proof that the tool was selected."""
    verify_curve([exact], mode)
    missing = [name for name in ("ibc", "palette") if mode in (name, "both")
               and not any(row[name] for row in rows)]
    if not missing:
        verify_curve(rows, mode)
    return missing


class ReversedCurve(ValueError):
    """A higher QP fails to reduce the rate or Y-PSNR."""


def interval(anchor, test, qps):
    """Record the unusable interval without dropping points or hiding other errors."""
    try:
        return compare(anchor, test, qps)
    except ReversedCurve as err:
        return dict(bd_rate_pct=None, reason=str(err), overlap_db=None,
                    cycle_delta_pct=cycle_delta(anchor, test))


def cycle_delta(anchor, test):
    return 100*(sum(r["cycles"] for r in test) / sum(r["cycles"] for r in anchor) - 1)


def compare(anchor, test, qps=QPS):
    """Integrate log-rate on the common Y-PSNR interval, with equal QP weights for cycles."""
    curves = []
    for rows in (anchor, test):
        require(tuple(r["qp"] for r in rows) == qps and len(qps) == 4, "expected the complete ordered QP sweep")
        require(all(r["input_sha256"] == anchor[0]["input_sha256"] for r in rows), "input mismatch")
        y = [r["y_psnr"] for r in rows]
        require(all(math.isfinite(p) for p in y), "invalid PSNR curve")
        require(all(r["bytes"] > 0 and r["cycles"] > 0 for r in rows), "invalid size or cycles")
        curves.append(([r["bytes"] for r in rows], y))
    for side, (rates, quality) in zip(("off", "test"), curves):
        for key, values in (("bytes", rates), ("Y-PSNR", quality)):
            for q0, q1, u, v in zip(qps, qps[1:], values, values[1:]):
                if u <= v:
                    raise ReversedCurve(f"{side} {key} did not fall between QP {q0} and {q1}")
    lo = max(y[-1] for _, y in curves)
    hi = min(y[0] for _, y in curves)
    require(hi > lo, "no PSNR overlap")
    # Center and scale before the repository's cubic fit to condition its normal equations.
    a, b = [(rates, [(p - lo) / (hi - lo) for p in y]) for rates, y in curves]
    delta = bd_rate(*a, *b)
    require(math.isfinite(delta), "non-finite BD-rate")
    return dict(bd_rate_pct=delta, cycle_delta_pct=cycle_delta(anchor, test), overlap_db=[lo, hi])


def measure(sim, scm, hm, root, point):
    base, frames, mode, qp = point
    exact = qp == "exact"
    code = base | MODES[mode]
    tag = f"fmt{base:02x}_{frames}f"
    folder = root / tag / f"{mode}_{qp}"
    extra = ("+GOP=2", "+P5=5f", "+ZERO_L1") if frames == 3 else ()
    case = Stream("tools", 64, 64, frames, 22 if exact else qp, mode=2 if exact else 0,
                  extra=(*extra, "+TRACE_IBC", "+TRACE_PALETTE"))
    inputs = []

    def fixture(*args):
        raw = source(*args)
        inputs.append(raw)
        return raw

    row = encode(sim, scm, folder, code, case, source=fixture)
    raw, = inputs
    depth = 10 if code & 4 else 8
    recon = (folder / "decoded.yuv").read_bytes()
    bitstream = folder / "str_b_frame.bin"
    if mode == "off":
        with tempfile.TemporaryDirectory(dir=folder) as tmp:
            path = Path(tmp)
            run_cmd(path, [hm, "-b", bitstream, "-o", "decoded.yuv", "-d", depth], path / "decoder.log")
            check_decoder(path, frames)
            require((path / "decoded.yuv").read_bytes() == recon, "HM and SCM controls disagree")
    log = (folder / "rtl.log").read_text(errors="replace")
    ibc, palette = activity(log, code)
    cycles = sum(frame_cycles(log, frames))
    y = None if exact else psnr(raw, array(raw.typecode, recon), depth, case.width*case.height, frames, code & 3)
    size = bitstream.stat().st_size
    print(f"PASS {tag} {mode} QP={qp} bytes={size} Y={y} cycles={cycles} "
          f"IBC={ibc} Palette={palette} max_diff=0", flush=True)
    return dict(qp=qp, bytes=size, y_psnr=y, cycles=cycles, ibc=ibc, palette=palette,
                input_sha256=sha256(raw.tobytes()).hexdigest(), **row)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--scm-decoder", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--build-jobs", type=int, default=2)
    args = parser.parse_args()
    build, scm = args.build_dir.resolve(), args.scm_decoder.resolve()
    require(not build.is_relative_to(ROOT) and scm.is_file(), "external build and SCM decoder required")
    dest = build / "efficiency"
    dest.mkdir(parents=True, exist_ok=True)
    report = dest / "results.json"
    report.unlink(missing_ok=True)
    hm = decoder(build, args.build_jobs)
    sim = compile_verilator_tb(build / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    clips = []
    with ThreadPoolExecutor(args.jobs) as pool:
        for base, frames in CLIPS:
            points = [(base, frames, mode, qp) for mode in MODES for qp in (*SWEEP, "exact")]
            rows = list(pool.map(lambda p: measure(sim, scm, hm, dest, p), points))
            stride = len(SWEEP) + 1
            curves = {mode: rows[i*stride:i*stride+len(SWEEP)] for i, mode in enumerate(MODES)}
            exact = {mode: rows[(i+1)*stride-1] for i, mode in enumerate(MODES)}
            require(len({r["input_sha256"] for r in rows}) == 1, "unpaired source")
            metrics = {}
            for mode, curve in curves.items():
                missing = compare_activity(curve, mode, exact[mode])
                if mode == "off":
                    continue
                if missing:
                    print(f"SEARCH ONLY {base:#04x} {frames}f {mode} no lossy wins for {missing}")
                metrics[mode] = dict(primary=interval(curves["off"][1:], curve[1:], QPS),
                                     supplemental=interval(curves["off"][:-1], curve[:-1], SWEEP[:-1]),
                                     no_lossy_wins=missing,
                                     lossless_byte_delta_pct=100*(exact[mode]["bytes"]/exact["off"]["bytes"]-1))
            clips.append(dict(format=f"0x{base:02x}", frames=frames, curves=curves,
                              lossless=exact, metrics=metrics))
    report.write_text(json.dumps(clips, indent=2) + "\n", encoding="utf8")
    n = sum(m[window]["bd_rate_pct"] is not None for c in clips for m in c["metrics"].values()
            for window in ("primary", "supplemental"))
    print(f"PASS {len(clips)*len(MODES)*(len(SWEEP)+1)} matched encodes, "
          f"{n}/{len(clips)*6} monotone BD-rate comparisons")


if __name__ == "__main__":
    main()
