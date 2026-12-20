"""Compare committed Palette CUs, predictor history, CABAC bins and pixels with SCM."""
import argparse
from array import array
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re

from ibc_checks import check_trace
from rtl_sources import ROOT
from scc_checks import encode
from stream_cases import STALLS, Stream
from stream_checks import require
from verify import ENCODER_DEFINES, compile_verilator_tb


def cases():
    for fmt in (0x80, 0x81, 0x83, 0x84, 0x85, 0x87):
        yield f"colour_{fmt:02x}", fmt, 64, 64, 2, 0
    yield "lossy", 0x81, 64, 64, 0, 0
    yield "mixed", 0x85, 64, 64, 0, 0
    yield "independent", 0x80, 64, 128, 2, 1
    yield "dependent", 0x87, 64, 128, 2, 0x100
    yield "tiles", 0x83, 128, 128, 2, 0x01010000
    yield "one_column", 0x84, 64, 128, 10, 0x100
    yield "wavefront", 0x85, 192, 128, 10, 0x100


def source(case, depth, folder, mono, chroma):
    raw = array("B" if depth == 8 else "H")
    for plane in range(1 if mono else 3):
        scale = 2 if chroma == 1 and plane else 1
        with (folder / f'in_{"yuv"[plane]}.hex').open("w") as out:
            for y in range(0, case.height, scale):
                for x in range(0, case.width, scale):
                    value = 25 + 47*((x//16 + y//16 + plane) % 4)
                    if case.name == "mixed" and x >= 32:
                        value = (x*5 + y*11 + plane*33) % 178 + 32
                    if case.name == "wavefront":
                        # A different colour at x=2 distinguishes the carry
                        # from the snapshot captured after CTU x=1.
                        value = 25 + 47*((x//64 + plane) % 4)
                    pixel = value << (depth - 8)
                    raw.append(pixel)
                    print(f"{pixel:03x}", file=out)
    return raw


def check_decisions(log, name, exact):
    pattern = (r"^PALETTE poc=(\d+) x=(\d+) y=(\d+) n=(\d+) entries=(\d+) reuse=(\d+) "
               r"runs=(\d+) escapes=(\d+) bypass=(\d+) sad=(\d+)$")
    rows = [tuple(map(int, m)) for m in re.findall(pattern, log, re.M)]
    require(rows and len(rows) == log.count("PALETTE poc="), f"{name} missing or malformed decisions")
    require(all(n in (8, 16, 32) and size == 1 and reuse in (0, 1) and
                runs == 1 and escapes == sad == 0 and bypass == exact
                for _, _, _, n, size, reuse, runs, escapes, bypass, sad in rows),
            f"{name} invalid single-entry coding")
    starts = {(x, y): reuse for _, x, y, _, _, reuse, *_ in rows}
    require(len(starts) == len(rows) and starts.get((0, 0)) == 0, f"{name} stale initial predictor")
    if name in ("dependent", "independent", "wavefront", "one_column", "tiles"):
        expected = int(name in ("dependent", "wavefront"))
        require(starts.get((0, 64)) == expected, f"{name} predictor at row start")
    if name == "tiles":
        require(all(starts.get(pos) == 0 for pos in ((64, 0), (64, 64))), "cross-tile predictor")
    if name == "mixed":
        require(all(x < 32 for x, _ in starts), "Palette selected on the textured half")
    require(sum(starts.values()) > 0, f"{name} predictor never reused")
    return dict(selected=len(rows), reuse=sum(starts.values()),
                pixels=sum(row[3]**2 for row in rows), bypass=sum(row[8] for row in rows))


def verify_case(sim, decoder, traced, root, setting):
    name, code, width, height, mode, layout = setting
    case = Stream(name, width, height, 1, 22, mode=mode, layout=layout,
                  extra=(*STALLS, "+TRACE_PALETTE", "+TRACE_BINS"))
    folder = root / name
    row = encode(sim, decoder, folder, code, case, source=source)
    log = (folder / "rtl.log").read_text(errors="replace")
    counts = check_decisions(log, name, case.exact)
    require(counts["pixels"] == width*height//(2 if name == "mixed" else 1),
            f"{name} Palette coverage")
    selected, bins = check_trace(folder, traced, 10 if code & 4 else 8, log, "PLT")
    require(selected == counts["selected"], f"{name} CU count mismatch")
    print(f"PASS {name} {counts} bins={bins} max_diff=0", flush=True)
    return dict(case=name, bins=bins, **counts, **row)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--scm-decoder", type=Path, required=True)
    parser.add_argument("--trace-decoder", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--build-jobs", type=int, default=2)
    args = parser.parse_args()
    root = args.build_dir.resolve()
    decoder, traced = args.scm_decoder.resolve(), args.trace_decoder.resolve()
    require(not root.is_relative_to(ROOT) and decoder.is_file() and traced.is_file() and
            decoder != traced, "use an external build with independent stock and trace decoders")
    build = root / "palette"
    build.mkdir(parents=True, exist_ok=True)
    report = build / "results.json"
    report.unlink(missing_ok=True)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        rows = list(pool.map(lambda item: verify_case(sim, decoder, traced, build, item), cases()))
    report.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf8")
    print(f"PASS {len(rows)} Palette encodes, {sum(r['selected'] for r in rows)} selections, "
          f"{sum(r['bins'] for r in rows)} matching bins")


if __name__ == "__main__":
    main()
