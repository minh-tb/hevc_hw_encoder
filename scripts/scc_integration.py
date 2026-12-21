"""Check simultaneous SCC decisions and weighted B pictures against two SCM builds."""
import argparse
from array import array
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re

from ibc_checks import check_counts, check_trace, compare_trace, selection_counts
from phase6_headers import check_entries, check_segments
from rtl_sources import ROOT
from scc_checks import encode
from stream_cases import STALLS, Stream
from stream_checks import require
from verify import ENCODER_DEFINES, compile_verilator_tb


def cases():
    # Temporal cases exercise L0 current-picture insertion, L1, WP and zero L1 MVD.
    for code in (0xc0, 0xc1, 0xc3, 0xc4, 0xc5, 0xc7):
        yield f"exact_{code:02x}", code, 64, 64, 2, 0, 3
    for code in (0xd0, 0xd4, 0xd1, 0xd5, 0xf3, 0xf7):
        yield f"tools_{code:02x}", code, 64, 64, 0, 0, 3
    yield "merge_444_8", 0xf3, 64, 64, 0, 0, 3
    yield "wavefront", 0xc5, 192, 128, 10, 0, 1
    yield "dependent", 0xc3, 128, 128, 10, 0x100, 1
    yield "tiles", 0xc7, 128, 128, 2, 0x10000, 1
    yield "independent", 0xc0, 128, 128, 2, 1, 1


def source(case, depth, folder, mono, chroma):
    raw = array("H" if depth == 10 else "B")
    for poc in range(case.frames):
        for c, plane in enumerate("y" if mono else "yuv"):
            sub = 2 if chroma == 1 and c else 1
            with (folder / f"in_{plane}.hex").open("a", encoding="ascii") as out:
                for y in range(0, case.height, sub):
                    for x in range(0, case.width, sub):
                        u, v = (x % 32)//sub, (y % 64)//sub
                        if y % 64 < 32:
                            value = 24 + 47*((x//4 + c + poc) % 3)
                            if (x % 8, y % 8) in ((0, 0), (3, 3), (6, 5)):
                                value = 211 + x % 8 + c
                        elif y % 64 >= 48 and case.name.startswith("tools"):
                            a, b = (x//sub, y//sub) if (x//16 + y//16) % 2 == 0 else (y//sub, x//sub)
                            value = 36 + (a*97 + 11) % 155 + 16*((poc + b//4) % 2)
                            if c == 2:
                                value = 256 - value
                        else:
                            value = (81*u + 13*v + 71*u*v + 43*c + 59*poc + 5*u*u + 17*v*v) & 255
                        value <<= depth - 8
                        raw.append(value)
                        out.write(f"{value:03x}\n")
    return raw


def check_references(log, frames):
    rows = re.findall(r"^POC\s+(\d+)\s+TId:\s*(\d+)\s+\(\s*([PB])-SLICE.*?"
                      r"\[L0 ([^]]*)\] \[L1 ([^]]*)\]", log, re.M)
    actual = [(int(p), int(t), kind, list(map(int, a.split())), list(map(int, b.split())))
              for p, t, kind, a, b in rows]
    expected = [(0, 0, "P", [0], []), (2, 0, "P", [0, 2], []), (1, 1, "B", [0, 2, 1], [2, 0])]
    require(actual == expected[:frames], f"unexpected reference order {actual}")


def check_activity(log, frames, exact):
    counts = selection_counts(log)
    copies = re.findall(r"^COPY poc=(\d+) x=(\d+) y=(\d+) n=(\d+) ", log, re.M)
    maps = re.findall(r"^PALETTE poc=(\d+) x=(\d+) y=(\d+) n=(\d+) entries=(\d+) reuse=(\d+) "
                      r"runs=(\d+) escapes=(\d+) bypass=(\d+) sad=(\d+)$", log, re.M)
    require(len(maps) == log.count("PALETTE poc=") and len(copies) == log.count("COPY poc="),
            "malformed decisions")
    covered = set()
    for row in copies + maps:
        poc, x, y, side = map(int, row[:4])
        require(side in (8, 16, 32), "invalid CU size")
        for j in range(y, y+side, 8):
            for i in range(x, x+side, 8):
                require((poc, i, j) not in covered, "overlapping screen selections")
                covered.add((poc, i, j))
    expected = Counter({"0": counts["idr"], "2": counts["p"], "1": counts["b"]})
    require(counts["idr"] and Counter(r[0] for r in copies) == +expected, "IBC count per POC")
    require(counts["weighted"] == counts["p"] + counts["b"], "IBC selection in weighted slices")
    palette = Counter(r[0] for r in maps)
    escapes = sum(int(r[7]) for r in maps)
    require(palette["0"] and escapes and any(int(r[5]) > 0 for r in maps), "inactive Palette or reuse")
    require(all(int(r[8]) == int(exact) for r in maps), "Palette bypass mode")
    if frames == 3:
        require(palette["2"] and (not exact or (counts["p"] and counts["b"] and palette["1"])),
                "missing temporal screen activation")
    temporal = len(re.findall(r"^PU poc=[12] ", log, re.M)) - counts["weighted"]
    require(temporal >= 0, "missing PU traces")
    return dict(**counts, copies=len(copies), palette=len(maps), escapes=escapes, temporal=temporal)


def verify_case(sim, stock, traced, root, setting):
    name, code, width, height, mode, layout, frames = setting
    pred = ("+GOP=2", "+P5=5f", "+ZERO_L1") if frames == 3 else ()
    case = Stream(name, width, height, frames, 22, mode=mode, layout=layout,
                  extra=(*pred, *STALLS, "+TRACE_PALETTE", "+TRACE_IBC", "+TRACE_BINS", "+TRACE_SCC_BI"))
    folder = root / name
    row = encode(sim, stock, folder, code, case, source=source)
    log = (folder / "rtl.log").read_text(errors="replace")
    decoder = (folder / "decoder.log").read_text(errors="replace")
    check_references(decoder, frames)
    counts = check_activity(log, frames, case.exact)
    surface = check_counts(log, row["planar_bytes"]//(32 if code & 4 else 16), width > 64)
    data = (folder / "str_b_frame.bin").read_bytes()
    if layout or mode & 8:
        check_segments(data, frames, width, height, layout)
        if case.has_entry_points:
            check_entries(data, log, decoder)
    counts["merge_restricted"] = log.count("SCC_L0 poc=")
    counts["amvp_restricted"] = log.count("SCC_AMVP_RESTRICT poc=")
    if name == "merge_444_8":
        require("SCC_L0 poc=1 x=40 y=48 index=3 mv0=-32,-97 mv1=32,97" in log,
                "8x8 fractional temporal merge regression")
    if code & 16:
        require(counts["temporal"] > 0, f"{name} no temporal PU")
    if case.exact:
        require((folder / "hw_recon_pre.yuv").read_bytes() == (folder / "decoded.yuv").read_bytes(),
                f"{name} pre-filter mismatch")
    copies, bins = check_trace(folder, traced, 10 if code & 4 else 8, log)
    events = (folder / "bins.txt").read_text()
    palette, other = compare_trace(events, log, folder, "PLT")
    require((copies, palette, other) == (counts["copies"], counts["palette"], bins),
            f"{name} inconsistent trace")
    print(f"PASS {name} copies={copies} palette={palette} bins={bins} max_diff=0", flush=True)
    return dict(case=name, bins=bins, **counts, **surface, **row)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", required=True, type=Path)
    parser.add_argument("--scm-decoder", required=True, type=Path)
    parser.add_argument("--trace-decoder", required=True, type=Path)
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--build-jobs", type=int, default=2)
    args = parser.parse_args()
    root = args.build_dir.resolve()
    stock, traced = args.scm_decoder.resolve(), args.trace_decoder.resolve()
    require(not root.is_relative_to(ROOT) and stock.is_file() and traced.is_file() and stock != traced,
            "external build and separate SCM decoders required")
    dest = root / "combined_scc"
    dest.mkdir(parents=True, exist_ok=True)
    report = dest / "results.json"
    report.unlink(missing_ok=True)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    with ThreadPoolExecutor(args.jobs) as pool:
        rows = list(pool.map(lambda s: verify_case(sim, stock, traced, dest, s), cases()))
    require(any(r["amvp_restricted"] for r in rows), "no fractional explicit restriction")
    report.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf8")
    print(f"PASS {len(rows)} combined SCC encodes, {sum(r['bins'] for r in rows)} matching bins")


if __name__ == "__main__":
    main()
