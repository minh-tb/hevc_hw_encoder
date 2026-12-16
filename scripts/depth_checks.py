"""Encode and compare v2 monochrome, 4:2:0, 4:2:2 or 4:4:4 samples at each supported runtime depth."""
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


SCALING = Stream("scaling", 64, 64, 1, 51, extra=("+P5=40",))


def crop_case(chroma):
    # The syntax uses units of chroma samples, the CSR uses luma pixels.
    right = 6 if chroma == 2 else 3
    return Stream("crop", 80, 72, 1, 22, extra=(*STALLS, f"+CROP_R={right}", "+CROP_B=5"))


def crop_planar(data, sample_bytes, width, height, right, bottom, chroma):
    """Crop one coded frame without treating subsampled planes as luma."""
    sx = 1 if chroma in (0, 3) else 2
    sy = 2 if chroma == 1 else 1
    require(0 <= right < width and 0 <= bottom < height and
            not (width % sx or right % sx or height % sy or bottom % sy),
            "invalid display window")
    start = 0
    result = bytearray()
    for plane in range(1 if chroma == 0 else 3):
        dx, dy = (sx, sy) if plane else (1, 1)
        stride = width // dx * sample_bytes
        kept = (width - right) // dx * sample_bytes
        for y in range((height - bottom) // dy):
            offset = start + y * stride
            result.extend(data[offset:offset + kept])
        start += stride * (height // dy)
    require(start == len(data), "invalid coded plane sizes")
    return bytes(result)


def check_chroma(name, log, chroma):
    lines = [line for line in log.splitlines() if line.startswith("CHROMA ")]
    require(len(lines) == 1, f"{name} expected one chroma reconstruction summary")
    activation = re.fullmatch(r"CHROMA dual_422=(\d+) full_444=(\d+)", lines[0])
    require(activation, f"{name} invalid chroma reconstruction counters")
    dual, full = map(int, activation.groups())
    require((chroma == 2 and not full) or (chroma == 3 and not dual),
            f"{name} invalid TU geometry")
    return dict(dual_422=dual, full_444=full)


def check_scaling(trace):
    """Check HM's parsed PPS against the 1,000-byte upload in tb_b_frame_encoder."""
    syntax = iter(line.strip() for line in trace if "parsed " in line and "scaling_list" in line)

    def expect(field, value):
        line = next(syntax, None)
        require(line == f"parsed {field} = {value}", f"expected {field}={value}, got {line}")

    expect("scaling_list_enabled_flag", 1)
    expect("sps_scaling_list_data_present_flag", 0)
    expect("pps_scaling_list_data_present_flag", 1)
    base, dc = 0, 12
    for size_id in range(4):
        side = 4 if size_id == 0 else 8
        scan = sorted(range(side*side), key=lambda i: (i//side + i%side, i%side))
        for _ in range(0, 6, 3 if size_id == 3 else 1):
            expect("scaling_list_pred_mode_flag", 1)
            prev = 8
            if size_id > 1:
                expect("scaling_list_dc_coef_minus8", dc - 8)
                prev, dc = dc, dc + 1
            for index in scan:
                weight = 8 + ((base + index)*17 + 7) % 29
                expect("scaling_list_delta_coef", weight - prev)
                prev = weight
            base += side*side
    require(next(syntax, None) is None, "unexpected scaling list data")


def require_chroma(results, chroma):
    key = {2: "dual_422", 3: "full_444"}[chroma]
    totals = {}
    for depth in (8, 10, 12):
        count = sum(row[key] for row in results if row["depth"] == depth)
        require(count > 0, f"{depth}-bit missing {key} activation")
        totals[depth] = count
    return totals


def fixture(case, depth, directory, mono=False, chroma=1):
    rng = random.Random(42)
    peak = (1 << depth) - 1
    source = array("B" if depth == 8 else "H")
    for poc in range(case.frames):
        for plane in range(1 if mono else 3):
            sx = 2 if plane and chroma != 3 else 1
            sy = 2 if plane and chroma == 1 else 1
            with (directory / f"in_{'yuv'[plane]}.hex").open("a", encoding="ascii") as stream:
                for y in range(case.height // sy):
                    for x in range(case.width // sx):
                        value = ((61*x + 127*y + 823*plane + 79*poc) & 4095) >> (12-depth)
                        if case.name == "exact":
                            value = peak * ((x ^ y) & 1)
                        elif case.pattern == "ramp8":
                            value = (value >> (depth-8)) << (depth-8)
                        elif case.pattern in ("stripe", "fine", "medium", "opposed", "half"):
                            cell = 8 if case.pattern == "medium" else 16
                            a, b = (x, y) if (x*sx//cell + y*sy//cell) % 2 == 0 else (y, x)
                            if case.pattern in ("stripe", "opposed", "half"):
                                value = 36 + (a*97+11) % 155 + 16*((poc+b//4) % 2)
                                if case.pattern == "opposed" and plane == 2:
                                    value = 256 - value
                                if case.pattern == "half" and plane:
                                    value = 128 + (value-128)//(2*plane)
                            else:
                                spacing = 16 if case.pattern == "medium" else 4
                                value = 14 + (a*47 + 12*(b//spacing) + plane*25) % 183
                            value <<= depth - 8
                        elif case.pattern == "split":
                            value = rng.randrange(peak+1) if x*sx < case.width//2 else peak//2
                        stream.write(f"{value:03x}\n")
                        source.append(value)
    return source


def check_headers(data, depth, case, chroma=1, *, rdpcm=False):
    expected = 4 if rdpcm or chroma != 1 else {8: 1, 10: 2, 12: 4}[depth]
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
        constraints = 0b100110001 if depth == 12 else 0
        if rdpcm or chroma == 3:
            constraints = {8: 0b111000001, 10: 0b110000001, 12: 0b100000001}[depth]
        elif chroma == 0:
            constraints = {8: 0b111111001, 10: 0b110111001, 12: 0b100111001}[depth]
        elif chroma == 2:  # Main 4:2:2 10 also covers 8-bit input.
            constraints = 0b100100001 if depth == 12 else 0b110100001
        require(bits.u(9) == constraints, "constraint flags")
        bits.u(35)
        level = bits.u(8)
        if rdpcm or chroma != 1 or depth != 10:
            require(level == 153, "level")
        if sublayers:
            require(bits.u(16) == 0, "unexpected sub-layer PTL overrides")
        if kind == 33:
            require([bits.ue(), bits.ue()] == [0, chroma], "SPS chroma format")
            if chroma == 3:
                require(bits.u() == 0, "separate_colour_plane_flag")
            require([bits.ue(), bits.ue()] == [case.width, case.height], "SPS geometry")
            require(bits.u() == int(case.name == "crop"), "crop flag")
            if case.name == "crop":
                require([bits.ue() for _ in range(4)] == [0, 3, 0, 5], "chroma-unit crop offsets")
            require([bits.ue(), bits.ue()] == [depth-8, depth-8], "SPS depth")
        seen.add(kind)
    require(seen == {32, 33}, "missing parameter sets")


def check_mono(decoder_log, log, case):
    """Require complete Y coverage, allow border rewrites and reject chroma syntax."""
    name = decoder_log.parent.name
    luma = case.width * case.height * case.frames
    traffic = re.search(r"MONO frames=(\d+) luma=(\d+) dpb_read_bursts=(\d+) "
                        r"dpb_write_bytes=(\d+) writes=(\d+) chroma=0\b", log)
    require(traffic, f"{name} missing monochrome traffic check")
    frames, samples, reads, written, writes = map(int, traffic.groups())
    require(frames == case.frames and samples == luma and reads and writes >= luma and written == 2*writes,
            f"{name} invalid DPB counters {traffic.groups()}")
    coverage = dict(luma_samples=samples, dpb_reads=reads, dpb_write_bytes=written,
                    border_rewrites=writes-samples, chroma=0)
    forbidden = (b"slice_cb_qp_offset", b"slice_cr_qp_offset", b"slice_sao_chroma_flag",
                 b"delta_chroma_log2_weight_denom", b"chroma_weight_l")
    with decoder_log.open("rb") as trace:
        for line in trace:
            if b"parsed " in line and any(field in line for field in forbidden):
                raise ValueError(f"{name} unexpected chroma syntax {line[:140]}")
    return coverage


def run_case(sim, root, depth, case, chroma=1, decoder=TAPP_DEC, *, rdpcm=False, ccp=False):
    require(not ccp or chroma == 3, "CCP requires 4:4:4")
    mono = chroma == 0
    exe, env = sim
    name = f"{case.name}_{depth}"
    directory = root / name
    directory.mkdir(parents=True, exist_ok=True)
    for filename in ("in_y.hex", "in_u.hex", "in_v.hex", "str_b_frame.bin",
                     "hw_recon.yuv", "hw_recon_pre.yuv", "decoded.yuv", "decoder.log"):
        (directory / filename).unlink(missing_ok=True)
    source = fixture(case, depth, directory, mono, chroma)
    code = chroma + 4 * ((depth - 8)//2) + 16 * rdpcm + 32 * ccp
    args = [exe, f"+FORMAT={code:x}", f"+ACTIVE_W={case.width}", f"+ACTIVE_H={case.height}",
            f"+FRAMES={case.frames}", f"+QP={case.qp}", "+RT_FAST=0", *case.plusargs(),
            *(f"+HEX_{c.upper()}=in_{c}.hex" for c in ("y" if mono else "yuv")),
            "+OUT_BIN=str_b_frame.bin", "+OUT_YUV=hw_recon.yuv", "+OUT_PRE_YUV=hw_recon_pre.yuv"]
    run_cmd(directory, args, directory / "rtl.log", env)
    data, log = check_encode(directory)
    check_headers(data, depth, case, chroma, rdpcm=rdpcm)
    run_cmd(directory, [decoder, "-b", "str_b_frame.bin", "-o", "decoded.yuv", "-d", depth],
            directory / "decoder.log")
    check_decoder(directory, case.frames)
    luma = case.width * case.height * case.frames
    size = (luma, luma * 3 // 2, luma * 2, luma * 3)[chroma] * source.itemsize
    require(len(source) * source.itemsize == size, f"{name} incorrect source plane sizes")
    coverage = check_mono(directory / "decoder.log", log, case) if mono else {}
    if chroma in (2, 3):
        coverage = check_chroma(name, log, chroma)
        if case == SCALING:
            require(sum(coverage.values()) > 0, f"{name} scaling list test missed target TUs")
            with (directory / "decoder.log").open(errors="replace") as trace:
                check_scaling(trace)
    recon = (directory / "hw_recon.yuv").read_bytes()
    decoded = (directory / "decoded.yuv").read_bytes()
    require(len(recon) == size, f"{name} coded RTL={len(recon)} expected={size} bytes")
    if case.name == "crop":
        # HM outputs the display window. Its SEI checksum covers the entire coded picture.
        right = 6 if chroma == 2 else 3
        recon = crop_planar(recon, source.itemsize, case.width, case.height, right, 5, chroma)
        display = (case.width - right) * (case.height - 5)
        size = display * (1, 0, 2, 3)[chroma] * source.itemsize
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
                recon_sha256=sha256(recon).hexdigest(), **coverage)


def check_switch(root, jobs, chroma=1, decoder=TAPP_DEC):
    """Compare consecutive AXI sequences with the core and HM."""
    build = root / "depth/axi_model"
    exe, env = compile_verilator_tb(build, "tb/tb_full_encoder/tb_runtime_resolution_axi.sv",
                                    "tb_runtime_resolution_axi", ("QUIET_SIM", "EXTENDED_PROFILE"),
                                    1, jobs, True)
    if chroma >= 2:
        folder, formats, test = root / "chroma/switch", (11, 2, 7, 10, 3, 6, 5), "CHROMA"
    elif chroma == 0:
        folder, formats, test = root / "mono/switch", (8, 5, 0, 4, 5), "MONO"
    else:
        folder, formats, test = root / "depth/switch", (9, 1, 5), "DEPTH"
    pairs = []
    for seq, fmt in enumerate(formats, 1):
        depth = 8 + 2 * (fmt >> 2)
        luma_only = (fmt & 3) == 0
        src = root / ("mono", "depth", "422", "444")[fmt & 3] / f"ramp_{depth}"
        dst = folder / f"seq{seq}"
        dst.mkdir(parents=True, exist_ok=True)
        for name in ("out.bin", "decoded.yuv", "decoder.log"):
            (dst / name).unlink(missing_ok=True)
        for plane in ("y" if luma_only else "yuv"):
            shutil.copyfile(src / f"in_{plane}.hex", dst / f"in_{plane}.hex")
        pairs.append((fmt, depth, src, dst, (4096, 6144, 8192, 12288)[fmt & 3]))
    run_cmd(folder, [exe, f"+{test}_SWITCH"], folder / "rtl.log", env)
    marker = "PASS AXI runtime " + ("monochrome" if test == "MONO" else test.lower())
    require(marker in (folder / "rtl.log").read_text(errors="replace"),
            "Incomplete AXI format transitions")
    for fmt, depth, src, dst, samples in pairs:
        data = (dst / "out.bin").read_bytes()
        require(data == (src / "str_b_frame.bin").read_bytes(), f"AXI bitstream mismatch at {depth} bits")
        run_cmd(dst, [decoder, "-b", "out.bin", "-o", "decoded.yuv", "-d", depth], dst / "decoder.log")
        check_decoder(dst, 1)
        decoded = (dst / "decoded.yuv").read_bytes()
        require(len(decoded) == samples * (1 if depth == 8 else 2) and
                decoded == (src / "hw_recon.yuv").read_bytes(), f"AXI reconstruction mismatch at {depth} bits")
        print(f"PASS AXI format={fmt:#04x} {depth}-bit core stream matched, bytes={len(decoded)} max_diff=0", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/depth_gate")
    parser.add_argument("--build-jobs", type=int, default=6)
    parser.add_argument("--jobs", type=int, default=3)
    formats = parser.add_mutually_exclusive_group()
    formats.add_argument("--chroma", choices=("420", "422", "444"), default="420")
    formats.add_argument("--monochrome", action="store_true", help="Test 4:0:0 at all three bit depths")
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--case", choices=[c.name for c in CASES] + ["crop", "scaling"])
    selection.add_argument("--switch-only", action="store_true", help="Reuse ramp fixtures for a no-reset AXI test. 422 and 444 use both sets and the 420 reset case.")
    args = parser.parse_args()
    chroma = 0 if args.monochrome else {"420": 1, "422": 2, "444": 3}[args.chroma]
    cases = CASES
    if chroma != 1:
        cases += (crop_case(chroma),)
    if chroma in (2, 3):
        cases += (SCALING,)
    if args.case and args.case not in {c.name for c in cases}:
        parser.error("This case does not support the requested chroma format")
    root = args.build_dir.resolve()
    decoder = TAPP_DEC
    if args.monochrome:
        from hm_monochrome import decoder as build_decoder
        decoder = build_decoder(root, args.build_jobs)
        print(f"[HM] {decoder}", flush=True)
    if args.switch_only:
        check_switch(root, args.build_jobs, chroma, decoder)
        return
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    output = root / ("mono", "depth", "422", "444")[chroma]
    tests = [(depth, case) for case in cases if not args.case or case.name == args.case
             for depth in (8, 10, 12)]
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        results = list(pool.map(lambda pair: run_case(sim, output, *pair, chroma, decoder), tests))
    if not args.case:
        if chroma in (2, 3):
            key = "dual_422" if chroma == 2 else "full_444"
            for depth, count in require_chroma(results, chroma).items():
                print(f"PASS {depth}-bit {key}={count}")
        if args.monochrome:
            run_case(sim, root / "depth", 10, CASES[0])
        if chroma < 2:
            check_switch(root, args.build_jobs, chroma, decoder)
        (output / "results.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf8")


if __name__ == "__main__":
    main()
