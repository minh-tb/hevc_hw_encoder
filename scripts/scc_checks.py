"""Validate v2 SCC signaling and the complete AXI format byte with stock SCM."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
from pathlib import Path
import re
import shutil

from depth_checks import check_headers, fixture
from format_checks import BASE, TOOLS
from phase5_headers import Bits
from rtl_sources import ROOT
from stream_cases import Stream
from stream_checks import check_decoder, check_encode, require
from verify import ENCODER_DEFINES, TAPP_DEC, compile_verilator_tb, run_cmd


def codes():
    # Enumerate the supported profiles independently of the RTL invalid signal.
    modes = [*BASE, *TOOLS]
    for screen in (0x40, 0x80, 0xc0):
        for chroma in (0, 1, 3):
            for depth in (0, 4):
                for tools in ((0, 16, 32, 48) if chroma == 3 else (0, 16)):
                    modes.append(screen | tools | depth | chroma)
    modes.remove(5)
    modes.append(5)
    require(len(set(modes)) == len(modes) == 78, "format matrix")
    return modes


def check_ptl(bits, code):
    # Tables A.4 and A.5. In the RBSP max_14bit follows lower_bit_rate.
    screen_420 = code & 3 == 1 and not code & 16
    depth = "110" if code & 4 else "111"
    flags = depth + ("110" if screen_420 else "000") + "0011"
    require(bits[:8] == "00001001" and int(bits[8:40], 2) == 1 << 22,
            f"{code:#x} SCC profile or compatibility")
    require(bits[40:54] == "1001" + flags and bits[54:88] == "0"*34,
            f"{code:#x} constraints {bits[40:88]}")
    require(bits[88:] == "10011001", f"{code:#x} level")


def check_extensions(bits, kind, code):
    # Check the tail independently of the preceding VUI and scaling-list syntax.
    # The directed AXI settings use transform_skip_enabled_flag=1.
    rdpcm, ccp, ibc, palette = (int(bool(code & (1 << k))) for k in range(4, 8))
    if kind == 33:
        has_range = rdpcm or ccp
        syntax = f"1{has_range}0010000"
        if has_range:
            syntax += f"00{rdpcm}{rdpcm}00000"
        syntax += f"{ibc}{palette}"
        if palette:
            syntax += ("0000001000001" * 2) + "0"  # ue(64), ue(64), no initializers
        syntax += "000"
    else:
        syntax = f"01{ccp}0010000"
        if ccp:
            syntax += "11011"
        syntax += f"{ibc}00"
    require(bits.rstrip("0").endswith(syntax + "1"),
            f"{code:#x} NAL {kind} extension expected {syntax}1 in {bits[-68:]}")


def headers(data, code, case):
    depth = 8 + 2*((code >> 2) & 3)
    if code < 64:
        check_headers(data, depth, case, code & 3, rdpcm=bool(code & 16))
        return
    seen = set()
    for nal in re.split(rb"\x00\x00\x00?\x01", data):
        if len(nal) < 3:
            continue
        kind = (nal[0] >> 1) & 63
        if kind not in (32, 33, 34):
            continue
        seen.add(kind)
        bits = Bits(nal[2:])
        if kind != 34:
            bits.u(12 if kind == 32 else 4)
            layers = bits.u(3)
            require(layers == (4 if "+GOP=2" in case.extra else 0), "temporal layers")
            require(bits.u() == 1, "temporal nesting")
            if kind == 32:
                require(bits.u(16) == 0xffff, "reserved VPS bits")
            check_ptl(bits.data[bits.index:bits.index+96], code)
            bits.u(96)
            if layers:
                require(bits.u(16) == 0, "unexpected sub-layer overrides")
        if kind == 33:
            require(bits.ue() == 0 and bits.ue() == code & 3, "changed chroma format")
            if code & 3 == 3:
                require(bits.u() == 0, "separate colour planes")
            require((bits.ue(), bits.ue(), bits.u()) == (case.width, case.height, 0), "geometry")
            require(bits.ue() == bits.ue() == depth-8, "bit depth")
        if kind != 32:
            check_extensions(bits.data, kind, code)
    require(seen == {32, 33, 34}, "missing SCC parameter sets")


def check_tools(log, code):
    def counter(pattern, present):
        values = re.findall(pattern, log, re.M)
        require(len(values) == int(present), f"{code:#04x} missing or duplicate counter {pattern}")
        return int(values[0]) if values else 0

    flags = counter(r"^SCC palette_flags=(\d+)$", code >= 64)
    rdpcm = counter(r"^RDPCM intra_bypass=0 intra_ts=(\d+) ", bool(code & 16))
    ccp = counter(r"^CCP cb=\d+ cr=\d+ .*inverse=(\d+)$", bool(code & 32))
    require((flags > 0) == bool(code & 128), f"{code:#04x} inactive or unexpected Palette flag")
    require((rdpcm > 0) == bool(code & 16), f"{code:#04x} RDPCM activity")
    require((ccp > 0) == bool(code & 32), f"{code:#04x} CCP activity")
    return flags, rdpcm, ccp


def check_lists(log, expected):
    pairs = re.findall(r"^POC\s+\d+ .*B-SLICE.*\[L0 ([^]]*)\] \[L1 ([^]]*)\]", log, re.M)
    require(len(pairs) == 1, "expected one B picture")
    lists = tuple([int(x) for x in side.split()] for side in pairs[0])
    require(lists == expected, f"B list mismatch {lists} != {expected}")


def encode(sim, decoder, folder, code, case, *, source=fixture):
    exe, env = sim
    chroma = code & 3
    depth = 8 + 2*((code >> 2) & 3)
    folder.mkdir(parents=True, exist_ok=True)
    for f in ("in_y.hex", "in_u.hex", "in_v.hex", "str_b_frame.bin", "hw_recon.yuv", "decoded.yuv"):
        (folder / f).unlink(missing_ok=True)
    raw = source(case, depth, folder, not chroma, chroma)
    args = [exe, f"+FORMAT={code:x}", f"+ACTIVE_W={case.width}", f"+ACTIVE_H={case.height}",
            f"+FRAMES={case.frames}", f"+QP={case.qp}", "+RT_FAST=0", *case.plusargs(),
            *(f"+HEX_{p.upper()}=in_{p}.hex" for p in ("yuv" if chroma else "y")),
            "+OUT_BIN=str_b_frame.bin", "+OUT_YUV=hw_recon.yuv", "+OUT_PRE_YUV=hw_recon_pre.yuv"]
    run_cmd(folder, args, folder / "rtl.log", env)
    data, log = check_encode(folder)
    headers(data, code, case)
    run_cmd(folder, [decoder, "-b", "str_b_frame.bin", "-o", "decoded.yuv", "-d", depth],
            folder / "decoder.log")
    check_decoder(folder, case.frames, scm=True)
    recon = (folder / "hw_recon.yuv").read_bytes()
    expected = case.frames * case.height * case.width * (2, 3, 4, 6)[chroma] // 2 * raw.itemsize
    require(len(recon) == expected and recon == (folder / "decoded.yuv").read_bytes(),
            f"{folder} SCM plane size or sample mismatch")
    if case.exact:
        require(raw.tobytes() == recon, f"{folder} original lossless sample mismatch")
    count, rdpcm, ccp = check_tools(log, code)
    return dict(code=f"0x{code:02x}", frames=case.frames, palette_flags=count, planar_bytes=expected,
                intra_rdpcm=rdpcm, inverse_ccp=ccp,
                max_diff=0, stream_sha256=sha256(data).hexdigest(), recon_sha256=sha256(recon).hexdigest())


def temporal(sim, decoder, folder, code):
    # The 0x07 control and 0x87 Palette case exposed the same B-picture
    # predictor error at (16, 0) when there is one ref per list and no TMVP.
    extra = () if code == 0xc5 else ("+GOP=2",)
    if code == 0x45:
        extra += ("+P5=5f", "+ZERO_L1")
    case = Stream("stripe", 64, 64, 3, 22, pattern="stripe", extra=extra)
    row = encode(sim, decoder, folder, code, case)
    # currPic is the last L0 reference. B is POC 2 for low delay,
    # POC 1 for the hierarchical GOP. L1 remains exclusively temporal.
    expected = {0xc5: ([1, 2], [1]), 0x45: ([0, 2, 1], [2, 0]),
                0x41: ([0, 1], [2])}.get(code, ([0], [2]))
    check_lists((folder / "decoder.log").read_text(errors="replace"), expected)
    if code == 7:
        target = folder / "hm"
        target.mkdir(exist_ok=True)
        (target / "decoded.yuv").unlink(missing_ok=True)
        run_cmd(target, [TAPP_DEC, "-b", folder / "str_b_frame.bin", "-o", "decoded.yuv", "-d", 10],
                target / "decoder.log")
        check_decoder(target, 3)
        require((target / "decoded.yuv").read_bytes() == (folder / "hw_recon.yuv").read_bytes(),
                "4:4:4 single-reference HM control mismatch")
    print(f"PASS {code:#04x} three pictures, L0/L1={expected}, max_diff=0", flush=True)
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--scm-decoder", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--build-jobs", type=int, default=3)
    args = parser.parse_args()
    root = args.build_dir.resolve()
    decoder = args.scm_decoder.resolve()
    require(not root.is_relative_to(ROOT) and decoder.is_file(), "external build and SCM decoder required")
    folder = root / "screen_matrix"
    folder.mkdir(parents=True, exist_ok=True)
    results = folder / "results.json"
    results.unlink(missing_ok=True)
    temporal_results = folder / "temporal.json"
    temporal_results.unlink(missing_ok=True)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    order = codes()

    def prepare(item):
        seq, code = item
        case = Stream("stripe", 64, 64, 1, 22, pattern="stripe")
        src = folder / "reference" / f"{code:02x}"
        row = encode(sim, decoder, src, code, case)
        dst = folder / f"seq{seq}"
        dst.mkdir(exist_ok=True)
        (dst / "out.bin").unlink(missing_ok=True)
        for p in ("yuv" if code & 3 else "y"):
            shutil.copyfile(src / f"in_{p}.hex", dst / f"in_{p}.hex")
        print(f"PASS core {code:#04x} SCM max_diff=0 flags={row['palette_flags']}", flush=True)
        return row

    with ThreadPoolExecutor(args.jobs) as pool:
        rows = list(pool.map(prepare, enumerate(order, 1)))
    exe, env = compile_verilator_tb(root / "depth/axi_model", "tb/tb_full_encoder/tb_runtime_resolution_axi.sv",
                                    "tb_runtime_resolution_axi", ("QUIET_SIM", "EXTENDED_PROFILE"),
                                    1, args.build_jobs, True)
    (folder / "formats.hex").write_text("".join(f"{code:02x}\n" for code in order))
    run_cmd(folder, [exe, "+FORMAT_MATRIX", "+SCC_MATRIX"], folder / "rtl.log", env)
    log = (folder / "rtl.log").read_text(errors="replace").splitlines()
    require(log.count("PASS AXI rejected 178 invalid format bytes") == 1 and
            log.count("PASS AXI format matrix without reset") == 1, "START validation")
    require([s for s in log if s.startswith("FORMAT ")] ==
            [f"FORMAT seq={i} code={code:02x} samples=4096" for i, code in enumerate(order, 1)],
            "AXI sample count or order")
    for seq, row in enumerate(rows, 1):
        binary = folder / f"seq{seq}/out.bin"
        require(sha256(binary.read_bytes()).hexdigest() == row["stream_sha256"],
                f"{binary} differs from SCM-verified core stream")
    print(f"PASS 78 AXI/core streams, 178 rejected STARTs, {sum(r['planar_bytes'] for r in rows)} bytes, "
          f"{sum(r['palette_flags'] for r in rows)} Palette flags, max_diff=0", flush=True)
    with ThreadPoolExecutor(args.jobs) as pool:
        cases = (0x45, 0x07, 0x87, 0x41, 0x85, 0xc5)
        temporal_rows = list(pool.map(
            lambda code: temporal(sim, decoder, folder / "temporal" / f"{code:02x}", code), cases))
    temporal_results.write_text(json.dumps(temporal_rows, indent=2) + "\n")
    results.write_text(json.dumps(rows, indent=2) + "\n")


if __name__ == "__main__":
    main()
