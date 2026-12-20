"""Check unfiltered IBC storage, explicit copies, and SCM reconstruction and bins."""
import argparse
from array import array
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import subprocess

from rtl_sources import ROOT
from scc_checks import encode
from stream_cases import STALLS, Stream
from stream_checks import require
from verify import ENCODER_DEFINES, compile_verilator_tb


# One CTU per independent region forces all eligible reads to be local.
# The same content in dependent segments has a legal cross-CTU candidate.
CASES = (
    ("disabled", 0x05, 128, 64, "exact", 0, False),
    ("duplicate", 0x45, 128, 64, "exact", 0, True),
    ("tiles", 0x47, 128, 128, "exact", 0x01010000, False),
    ("partial", 0x40, 136, 72, "exact", 0, True),
    ("dependent", 0x41, 64, 128, "exact", 0x100, True),
    ("independent", 0x43, 64, 128, "exact", 1, False),
    ("stripes", 0x45, 192, 64, "stripe", 0, True),
)


def check_counts(log, expected, remote):
    rows = re.findall(r"^IBC surface writes=(\d+) reads=(\d+) local=(\d+) matches=(\d+)$", log, re.M)
    require(len(rows) == int(expected > 0), "missing, repeated or unexpected IBC count")
    writes, reads, local, matches = map(int, rows[0]) if rows else (0, 0, 0, 0)
    require(writes == expected, f"wrong surface coverage {writes} != {expected}")
    require((reads > 0) == remote, f"unexpected DDR read count {reads}")
    require((local > 0) == bool(expected) and (matches > 0) == bool(expected),
            "inactive forwarding or probe comparison")
    return dict(writes=writes, reads=reads, local=local, matches=matches)


def run_case(sim, decoder, build, setting):
    name, code, width, height, pattern, layout, remote = setting
    case = Stream(pattern, width, height, 1, 22, pattern=pattern, layout=layout, mode=2, extra=STALLS)
    folder = build / name
    row = encode(sim, decoder, folder, code, case)
    log = (folder / "rtl.log").read_text(errors="replace")
    # Compare the complete pre-filter planes against the original input.
    source = array("H" if code & 4 else "B")
    for p in ("yuv" if code & 3 else "y"):
        with (folder / f"in_{p}.hex").open() as f:
            source.extend(int(line, 16) for line in f)
    require(source.tobytes() == (folder / "hw_recon_pre.yuv").read_bytes()
            == (folder / "decoded.yuv").read_bytes(), f"{name} lossless plane mismatch")
    require(len(source) % 16 == 0, "partial DDR word")
    counts = check_counts(log, len(source)//16 if code & 64 else 0, remote)
    if code & 64:
        counts.update(selection_counts(log))
        require(counts["idr"] > 0, f"{name} storage active without an IBC-coded PU")
    else:
        require("IBC selected" not in log, "unexpected disabled-mode selection report")
    print(f"PASS {name} {counts} bytes={row['planar_bytes']} max_diff=0", flush=True)
    return dict(case=name, **counts, **row)


def screen_fixture(case, depth, directory, mono, chroma):
    """Periodic texture, odd horizontal repeat or a remote-only duplicate."""
    raw = array("H" if depth == 10 else "B")
    for poc in range(case.frames):
        for comp, plane in enumerate("y" if mono else "yuv"):
            sub = 2 if chroma == 1 and comp else 1
            with (directory / f"in_{plane}.hex").open("a", encoding="ascii") as out:
                for y in range(case.height // sub):
                    for x in range(case.width // sub):
                        u, v = x % (32 // sub), y
                        if case.pattern in ("odd19", "odd35", "phase420"):
                            # The odd luma period forces a half-chroma displacement.
                            u = 0 if comp else x % (19 if case.pattern == "odd19" else 35)
                            v = y % (8 // sub)
                        elif case.pattern == "wide" and 32 <= x * sub < 576:
                            u, v = 7, 11
                        value = (81*u + 13*v + 71*u*v + 43*comp + 59*poc + 5*u*u + 17*v*v) & 255
                        if comp and case.pattern == "phase420":
                            # Nonconstant samples along the fractional axis.
                            value = 96 + ((x*11 + y*3 + 5*(x % 2)) % 49)
                        value <<= depth - 8
                        raw.append(value)
                        out.write(f"{value:03x}\n")
    return raw


def selection_counts(log):
    rows = re.findall(r"^IBC selected idr=(\d+) p=(\d+) b=(\d+) odd420=(\d+) far=(\d+) weighted=(\d+)$",
                      log, re.M)
    require(len(rows) == 1, "expected one IBC selection report")
    return dict(zip(("idr", "p", "b", "odd420", "far", "weighted"), map(int, rows[0])))


def check_trace(folder, decoder, depth, log, tool="IBC"):
    # Compare the actual decoder choices per POC, independent of the RTL
    # counters. Expand SCM's grouped EP operations for a bin-level check.
    with (folder / "bins.txt").open("wb") as trace, (folder / "trace.log").open("wb") as out:
        subprocess.run([decoder, "-b", "str_b_frame.bin", "-o", "trace.yuv", "-d", str(depth)],
                       cwd=folder, stdout=out, stderr=trace, check=True)
    require((folder / "trace.yuv").read_bytes() == (folder / "hw_recon.yuv").read_bytes(),
            f"{folder} trace decoder mismatch")
    return compare_trace((folder / "bins.txt").read_text(), log, folder, tool)


def compare_trace(events, log, folder, tool="IBC"):
    prefix = {"IBC": "COPY", "PLT": "PALETTE"}[tool]
    copies = Counter(re.findall(rf"^SCC {tool} (\d+)$", events, re.M))
    require(copies and copies == Counter(re.findall(rf"^{prefix} poc=(\d+) ", log, re.M)),
            f"{folder} decoder selection mismatch {copies}")
    bins = iter(re.findall(r"^BIN \d+ ([CET]) ([01]) \d+$", log, re.M))
    count = 0
    for kind, length, value in re.findall(r"^CAB ([CET]) (\d+) (\d+) \d+$", events, re.M):
        for bit in reversed(range(int(length))):
            require(next(bins, None) == (kind, str((int(value) >> bit) & 1)),
                    f"{folder} decoder bin mismatch at {count}")
            count += 1
    require(count and next(bins, None) is None, f"{folder} missing or extra bins")
    return sum(copies.values()), count


def prediction_cases():
    for code in (0x40, 0x41, 0x43, 0x44, 0x45, 0x47):
        yield f"repeat_{code:02x}", code, "repeat", 64, 1, 2, (), ("idr",)
    yield "wide", 0x45, "wide", 640, 1, 2, (), ("far",)
    yield "odd8", 0x41, "odd35", 128, 1, 2, (), ("odd420",)
    yield "odd10", 0x45, "odd35", 128, 1, 0, (), ("odd420",)
    yield "phase420", 0x45, "phase420", 128, 1, 0, (), ("odd420",)
    yield "merge", 0x41, "odd19", 64, 2, 2, (), ("p",)
    weights = ("+GOP=2", "+P5=5f", "+ZERO_L1")
    yield "weighted8", 0x41, "odd19", 64, 3, 2, weights, ("p", "b", "weighted")
    yield "weighted10", 0x45, "repeat", 64, 3, 2, weights, ("idr", "p", "b", "weighted")


def prediction(sim, decoder, traced, root, setting):
    name, code, pattern, width, frames, mode, args, required = setting
    folder = root / "ibc_prediction" / name
    case = Stream(name, width, 64, frames, 22, pattern=pattern, mode=mode,
                  extra=(*args, *STALLS, "+TRACE_IBC", "+TRACE_BINS"))
    row = encode(sim, decoder, folder, code, case, source=screen_fixture)
    log = (folder / "rtl.log").read_text(errors="replace")
    counts = selection_counts(log)
    for key in required:
        require(counts[key] > 0, f"{name} missing activation {key}")
    if case.exact:
        for item in ("hw_recon_pre.yuv", "decoded.yuv"):
            require((folder / item).read_bytes() == (folder / "hw_recon.yuv").read_bytes(),
                    f"{name} protection failure in {item}")
    selected, bins = check_trace(folder, traced, 10 if code & 4 else 8, log)
    require(selected == counts["idr"] + counts["p"] + counts["b"], f"{name} inconsistent CU totals")
    print(f"PASS {name} selected={selected} bins={bins} {counts} max_diff=0", flush=True)
    return dict(case=name, selected=selected, bins=bins, **counts, **row)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--scm-decoder", type=Path, required=True)
    parser.add_argument("--build-jobs", type=int, default=2)
    parser.add_argument("--trace-decoder", type=Path, help="Also verify IBC decisions with traced SCM")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    root = args.build_dir.resolve()
    decoder = args.scm_decoder.resolve()
    require(not root.is_relative_to(ROOT) and decoder.is_file(), "use external builds with stock SCM")
    build = root / "ibc_surface"
    build.mkdir(parents=True, exist_ok=True)
    report = build / "results.json"
    report.unlink(missing_ok=True)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    rows = [run_case(sim, decoder, build, item) for item in CASES]
    require(rows[0]["recon_sha256"] == rows[1]["recon_sha256"], "IBC changed an exact picture")
    report.write_text(json.dumps(rows, indent=2) + "\n")
    print(f"PASS {len(rows)} IBC storage cases, max_diff=0", flush=True)
    if args.trace_decoder:
        traced = args.trace_decoder.resolve()
        require(traced.is_file() and traced != decoder, "provide the independent SCM trace build")
        report = root / "ibc_prediction" / "results.json"
        report.parent.mkdir(parents=True, exist_ok=True)
        report.unlink(missing_ok=True)
        with ThreadPoolExecutor(args.jobs) as pool:
            rows = list(pool.map(lambda item: prediction(sim, decoder, traced, root, item), prediction_cases()))
        report.write_text(json.dumps(rows, indent=2) + "\n")
        print(f"PASS {len(rows)} IBC prediction cases, {sum(r['selected'] for r in rows)} selections, "
              f"{sum(r['bins'] for r in rows)} bins, max_diff=0")


if __name__ == "__main__":
    main()
