"""Encode and compare v2 4:2:0 samples at each supported runtime depth."""
import argparse
from array import array
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from pathlib import Path
import json
import random
import shutil
import re

from phase5_headers import Bits
from rtl_sources import ROOT
from stream_cases import Stream, STALLS
from stream_checks import check_decoder, check_encode, require
from verify import ENCODER_DEFINES, TAPP_DEC, compile_verilator_tb, run_cmd


CASES = (
    Stream("ramp", 64, 64, 1, 22),
    Stream("high_qp", 64, 64, 1, 51),
    Stream("inter", 128, 128, 3, 27, extra=(*STALLS, "+GOP=2", "+P5=1b")),
    Stream("exact", 64, 64, 1, 22, mode=2, extra=STALLS),
    Stream("pcm", 128, 128, 1, 22, pattern="split", mode=2, extra=STALLS),
)


def fixture(case, depth, directory):
    rng = random.Random(42)
    peak = (1 << depth) - 1
    source = array("B" if depth == 8 else "H")
    for poc in range(case.frames):
        for plane, scale in enumerate((1, 2, 2)):
            with (directory / f"in_{'yuv'[plane]}.hex").open("a", encoding="ascii") as stream:
                for y in range(case.height // scale):
                    for x in range(case.width // scale):
                        value = ((61*x + 127*y + 823*plane + 79*poc) & 4095) >> (12-depth)
                        if case.name == "exact":
                            value = peak * ((x ^ y) & 1)
                        elif case.pattern == "split":
                            value = rng.randrange(peak+1) if x*scale < case.width//2 else peak//2
                        stream.write(f"{value:03x}\n")
                        source.append(value)
    return source


def check_headers(data, depth, case):
    expected = {8: 1, 10: 2, 12: 4}[depth]
    seen = set()
    for nal in re.split(rb"\x00\x00\x00?\x01", data):
        if len(nal) < 3:
            continue
        kind = (nal[0] >> 1) & 63
        if kind not in (32, 33):
            continue
        bits = Bits(nal[2:])
        # VPS has an additional byte before max_sub_layers_minus1 and a
        # reserved 16-bit field after temporal_id_nesting_flag.
        bits.u(12 if kind == 32 else 4)
        sublayers = bits.u(3)
        require(sublayers == (4 if "+GOP=2" in case.extra else 0), "temporal layers")
        require(bits.u() == 1, "temporal nesting")
        if kind == 32:
            require(bits.u(16) == 0xffff, "reserved VPS bits")
        require(bits.u(8) == expected, f"wrong PTL for {depth} bits")
        require(bits.u(32) & (1 << (31-expected)), "missing profile compatibility")
        bits.u(4)
        require(bits.u(9) == (0b100110001 if depth == 12 else 0), "constraint flags")
        bits.u(35)
        level = bits.u(8)
        if depth != 10:
            require(level == 153, "level")
        if sublayers:
            require(bits.u(16) == 0, "unexpected sub-layer PTL overrides")
        if kind == 33:
            require([bits.ue() for _ in range(4)] == [0, 1, case.width, case.height], "SPS geometry")
            require(bits.u() == 0, "unexpected crop")
            require([bits.ue(), bits.ue()] == [depth-8, depth-8], "SPS depth")
        seen.add(kind)
    require(seen == {32, 33}, "missing parameter sets")


def run_case(sim, root, depth, case):
    exe, env = sim
    name = f"{case.name}_{depth}"
    directory = root / name
    directory.mkdir(parents=True, exist_ok=True)
    for filename in ("in_y.hex", "in_u.hex", "in_v.hex", "str_b_frame.bin",
                     "hw_recon.yuv", "hw_recon_pre.yuv", "decoded.yuv", "decoder.log"):
        (directory / filename).unlink(missing_ok=True)
    source = fixture(case, depth, directory)
    code = 1 + 4 * ((depth - 8)//2)
    args = [exe, f"+FORMAT={code:x}", f"+ACTIVE_W={case.width}", f"+ACTIVE_H={case.height}",
            f"+FRAMES={case.frames}", f"+QP={case.qp}", "+RT_FAST=0", *case.plusargs(),
            *(f"+HEX_{c.upper()}=in_{c}.hex" for c in "yuv"),
            "+OUT_BIN=str_b_frame.bin", "+OUT_YUV=hw_recon.yuv", "+OUT_PRE_YUV=hw_recon_pre.yuv"]
    run_cmd(directory, args, directory / "rtl.log", env)
    data, log = check_encode(directory)
    check_headers(data, depth, case)
    run_cmd(directory, [TAPP_DEC, "-b", "str_b_frame.bin", "-o", "decoded.yuv", "-d", depth],
            directory / "decoder.log")
    check_decoder(directory, case.frames)
    size = case.width * case.height * case.frames * 3 // 2 * source.itemsize
    recon = (directory / "hw_recon.yuv").read_bytes()
    decoded = (directory / "decoded.yuv").read_bytes()
    require(len(recon) == len(decoded) == size,
            f"{name} RTL={len(recon)} HM={len(decoded)} expected={size} bytes")
    pixels = array(source.typecode, recon)
    if recon != decoded:
        hm = array(source.typecode, decoded)
        pos = max(range(len(pixels)), key=lambda i: abs(pixels[i]-hm[i]))
        raise ValueError(f"{name} max_diff={abs(pixels[pos]-hm[pos])} at {pos}")
    if case.exact:
        require(source == pixels, f"{name} lossless mismatch")
    require(max(pixels) < 1 << depth, f"{name} sample outside range")
    high = sum(p > 1023 for p in pixels)
    require(depth != 12 or high > 0, f"{name} did not exercise upper bits")
    pcm = log.count("P6_CU pcm=1")
    bypass = log.count("P6_CU pcm=0 bypass=1")
    if case.name == "pcm":
        require(pcm and bypass, f"{name} insufficient activation pcm={pcm} bypass={bypass}")
    print(f"PASS {name} bytes={size} max_diff=0 above_1023={high} pcm={pcm} bypass={bypass}", flush=True)
    return dict(case=name, depth=depth, frames=case.frames, planar_bytes=size, max_diff=0,
                above_1023=high, pcm=pcm, bypass=bypass, stream_sha256=sha256(data).hexdigest(),
                recon_sha256=sha256(recon).hexdigest())


def check_switch(root, jobs):
    """Compare three consecutive AXI sequences with the core and HM."""
    build = root / "depth/axi_model"
    exe, env = compile_verilator_tb(build, "tb/tb_full_encoder/tb_runtime_resolution_axi.sv",
                                    "tb_runtime_resolution_axi", ("QUIET_SIM", "EXTENDED_PROFILE"),
                                    1, jobs, True)
    folder = root / "depth/switch"
    pairs = []
    for seq, depth in enumerate((12, 8, 10), 1):
        src = root / f"depth/ramp_{depth}"
        dst = folder / f"seq{seq}"
        dst.mkdir(parents=True, exist_ok=True)
        for name in ("out.bin", "decoded.yuv", "decoder.log"):
            (dst / name).unlink(missing_ok=True)
        for plane in "yuv":
            shutil.copyfile(src / f"in_{plane}.hex", dst / f"in_{plane}.hex")
        pairs.append((depth, src, dst))
    run_cmd(folder, [exe, "+DEPTH_SWITCH"], folder / "rtl.log", env)
    require("PASS AXI runtime depth" in (folder / "rtl.log").read_text(errors="replace"),
            "Incomplete AXI depth transitions")
    for depth, src, dst in pairs:
        data = (dst / "out.bin").read_bytes()
        require(data == (src / "str_b_frame.bin").read_bytes(), f"AXI bitstream mismatch at {depth} bits")
        run_cmd(dst, [TAPP_DEC, "-b", "out.bin", "-o", "decoded.yuv", "-d", depth], dst / "decoder.log")
        check_decoder(dst, 1)
        decoded = (dst / "decoded.yuv").read_bytes()
        require(len(decoded) == 6144 * (1 if depth == 8 else 2) and
                decoded == (src / "hw_recon.yuv").read_bytes(), f"AXI reconstruction mismatch at {depth} bits")
        print(f"PASS AXI {depth}-bit core stream matched, bytes={len(decoded)} max_diff=0", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/depth_gate")
    parser.add_argument("--build-jobs", type=int, default=6)
    parser.add_argument("--jobs", type=int, default=3)
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--case", choices=[c.name for c in CASES])
    selection.add_argument("--switch-only", action="store_true", help="Reuse the three existing ramp cases")
    args = parser.parse_args()
    root = args.build_dir.resolve()
    if args.switch_only:
        check_switch(root, args.build_jobs)
        return
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    output = root / "depth"
    tests = [(depth, case) for case in CASES if not args.case or case.name == args.case
             for depth in (8, 10, 12)]
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        results = list(pool.map(lambda pair: run_case(sim, output, *pair), tests))
    if not args.case:
        check_switch(root, args.build_jobs)
        (output / "results.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf8")


if __name__ == "__main__":
    main()
