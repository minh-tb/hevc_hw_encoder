"""Exercise every ordered base-format switch without resetting the v2 AXI wrapper."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import itertools
import json
from pathlib import Path
import re
import shutil

from depth_checks import run_case
from hm_monochrome import decoder
from rtl_sources import ROOT
from stream_cases import Stream
from stream_checks import check_decoder, require
from verify import ENCODER_DEFINES, TAPP_DEC, compile_verilator_tb, run_cmd


BASE = tuple(range(12))
TOOLS = tuple(16 + fmt for fmt in BASE) + (0x23, 0x27, 0x2b, 0x33, 0x37, 0x3b)


def matrix():
    """An Euler circuit covers every directed pair in 145 pictures, including loops."""
    edges = [list(BASE) for _ in BASE]
    path, tour = [5], []
    while path:
        if edges[path[-1]]:
            path.append(edges[path[-1]].pop())
        else:
            tour.append(path.pop())
    order = []
    for fmt in reversed(tour):
        pattern = "stripe" if order and order[-1][0] == fmt else "ramp"
        order.append((fmt, pattern))
    order.extend((fmt, "stripe") for fmt in TOOLS)
    order.append((5, "ramp"))
    validate(order)
    return order


def validate(order):
    require(len(order) == 164 and order[0] == order[-1] == (5, "ramp"), "Main10 endpoints")
    pairs = {(a[0], b[0]) for a, b in zip(order, order[1:145])}
    require(pairs == set(itertools.product(BASE, repeat=2)), "ordered base-format coverage")
    require(set(order[145:-1]) == {(f, "stripe") for f in TOOLS}, "extension coverage")
    require(all(a != b for a, b in zip(order, order[1:])), "repeat needs different pixels")


def check_trace(log, order):
    lines = log.splitlines()
    require(lines.count("PASS AXI rejected 178 invalid format bytes") == 1, "invalid START coverage")
    require(lines.count("PASS AXI format matrix without reset") == 1, "incomplete AXI matrix")
    rows = [line for line in lines if line.startswith("FORMAT ")]
    require(rows == [f"FORMAT seq={i} code={fmt:02x} samples=4096"
                     for i, (fmt, _) in enumerate(order, 1)], "format or beat count mismatch")


def reference(sim, folder, mono, item):
    fmt, pattern = item
    depth = 8 + 2*((fmt >> 2) & 3)
    chroma = fmt & 3
    case = Stream(pattern, 64, 64, 1, 22, pattern=pattern)
    target = folder / f"{fmt:02x}"
    row = run_case(sim, target, depth, case, chroma, TAPP_DEC if chroma else mono,
                   rdpcm=bool(fmt & 16), ccp=bool(fmt & 32))
    src = target / row["case"]
    if fmt & 0x30:
        trace = (src / "decoder.log").read_text(errors="replace").splitlines()
        for tool, bit in (("cross_component_prediction", 32), ("implicit_rdpcm", 16),
                          ("explicit_rdpcm", 16)):
            flag = f"parsed {tool}_enabled_flag = 1"
            require(trace.count(flag) == int(bool(fmt & bit)), f"{item} incorrect {tool}")
        log = (src / "rtl.log").read_text(errors="replace")
        for bit, field, pattern_re in ((16, "rdpcm_blocks", r"^RDPCM intra_bypass=0 intra_ts=(\d+) "),
                                       (32, "ccp_blocks", r"^CCP cb=\d+ cr=\d+ .* inverse=(\d+)$")):
            if fmt & bit:
                values = re.findall(pattern_re, log, re.M)
                require(len(values) == 1 and int(values[0]) > 0, f"{item} inactive {field}")
                row[field] = int(values[0])
    return item, (src, row)


def decode(mono, item):
    seq, fmt, pattern, src, dst, row = item
    depth = row["depth"]
    require((dst / "out.bin").read_bytes() == (src / "str_b_frame.bin").read_bytes(),
            f"sequence {seq} format {fmt:#04x} differs from isolated encode")
    dec = TAPP_DEC if fmt & 3 else mono
    run_cmd(dst, [dec, "-b", "out.bin", "-o", "decoded.yuv", "-d", depth], dst / "decoder.log")
    check_decoder(dst, 1)
    recon = (dst / "decoded.yuv").read_bytes()
    require(len(recon) == row["planar_bytes"] and recon == (src / "hw_recon.yuv").read_bytes(),
            f"sequence {seq} output size or reconstruction mismatch")
    return dict(sequence=seq, format=f"0x{fmt:02x}", pattern=pattern, **row)


def run_matrix(root, jobs, build_jobs):
    order = matrix()
    folder = root / "switch_matrix"
    folder.mkdir(parents=True, exist_ok=True)
    results = folder / "results.json"
    results.unlink(missing_ok=True)
    mono = decoder(root, build_jobs)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, build_jobs, True)
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        refs = dict(pool.map(lambda x: reference(sim, folder / "reference", mono, x), sorted(set(order))))
    for fmt in BASE:
        a, b = (refs[(fmt, p)][1] for p in ("ramp", "stripe"))
        require(a["recon_sha256"] != b["recon_sha256"], f"indistinguishable repeat {fmt}")
    exe, env = compile_verilator_tb(root / "depth/axi_model", "tb/tb_full_encoder/tb_runtime_resolution_axi.sv",
                                    "tb_runtime_resolution_axi", ("QUIET_SIM", "EXTENDED_PROFILE"),
                                    1, build_jobs, True)
    (folder / "formats.hex").write_text("".join(f"{fmt:02x}\n" for fmt, _ in order), encoding="ascii")
    cases = []
    for i, (fmt, pattern) in enumerate(order, 1):
        src, row = refs[fmt, pattern]
        dst = folder / f"seq{i}"
        dst.mkdir(exist_ok=True)
        for name in ("out.bin", "decoded.yuv", "decoder.log", "in_y.hex", "in_u.hex", "in_v.hex"):
            (dst / name).unlink(missing_ok=True)
        for plane in ("yuv" if fmt & 3 else "y"):
            shutil.copyfile(src / f"in_{plane}.hex", dst / f"in_{plane}.hex")
        cases.append((i, fmt, pattern, src, dst, row))
    run_cmd(folder, [exe, "+FORMAT_MATRIX"], folder / "rtl.log", env)
    check_trace((folder / "rtl.log").read_text(errors="replace"), order)
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        rows = list(pool.map(lambda case: decode(mono, case), cases))
    results.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")
    print("PASS 144 ordered pairs, 18 RExt settings, 178 invalid STARTs, return to Main10")
    print(f"PASS AXI {len(rows)} HM decodes, {sum(r['planar_bytes'] for r in rows)} bytes, max_diff=0")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/format_gate")
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--build-jobs", type=int, default=6)
    args = parser.parse_args()
    run_matrix(args.build_dir.resolve(), args.jobs, args.build_jobs)


if __name__ == "__main__":
    main()
