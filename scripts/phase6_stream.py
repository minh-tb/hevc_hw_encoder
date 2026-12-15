"""Compile fixed-size synthetic Main10 fixtures and compare the AXI DPB dump to HM."""
import argparse
from array import array
import os
from pathlib import Path

from phase5_gate import BIN, ROOT, compile_sim, run
from stream_cases import Stream, SYNTHETIC
from stream_checks import check_stream, require


def check_mixed(directory, case):
    source = array("H", (directory / "input.yuv").read_bytes())
    recon = array("H", (directory / "hw_recon.yuv").read_bytes())
    at = protected = changed = 0
    for poc in range(case.frames):
        for scale in (1, 2, 2):
            for y in range(case.height // scale):
                for x in range(case.width // scale):
                    if ((x * scale // 32) ^ (y * scale // 32) ^ poc) & 1:
                        require(source[at] == recon[at], f"Protected sample changed at {poc}, {x}, {y}, {scale}")
                        protected += 1
                    elif source[at] != recon[at]:
                        changed += 1
                    at += 1
    require(protected and changed, "Expected both lossless samples and lossy differences")
    print("Exact samples", protected, "lossy differences", changed)


def simulate(case, directory, fast, mixed=False):
    defines = [f"DEFAULT_FRAME_WIDTH={case.width}", f"DEFAULT_FRAME_HEIGHT={case.height}"]
    if mixed:
        require(case.mode == 1, "--mixed requires --mode 1")
        defines.extend(["TEST_MIXED_TQ", "CFG_AQ_EN=1"])
    if fast:
        defines.append("CFG_RT_FAST_MODE")
    exe, env = compile_sim(ROOT, directory, case.frames, defines)
    case.stage(directory, "foreman")
    for name in ("str_b_frame.bin", "hw_recon.yuv", "decoded.yuv", "decoder.log"):
        (directory / name).unlink(missing_ok=True)
    run(directory, [exe, f"+QP={case.qp}", *case.plusargs()], "rtl.log", env)
    run(directory, [BIN / "TAppDecoder.exe", "-b", "str_b_frame.bin", "-o", "decoded.yuv", "-d", "10"],
        "decoder.log")
    result = check_stream(directory, case)
    if mixed:
        check_mixed(directory, case)
    print(f"PASS {case.name}  {result['bytes']} bytes  HM max_diff=0  source_exact={result['source_exact']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", action="store_true", help="run all fixed-size synthetic regression cases")
    parser.add_argument("--name", default="exact")
    parser.add_argument("--frames", type=int, default=3)
    parser.add_argument("--width", type=int, default=64)
    parser.add_argument("--height", type=int, default=64)
    parser.add_argument("--mode", type=int, default=2)
    parser.add_argument("--layout", type=lambda value: int(value, 16), default=0)
    parser.add_argument("--qp", type=int, default=22)
    parser.add_argument("--fast", action="store_true")
    parser.add_argument("--pattern", choices=["ramp", "edges", "noise", "zero", "split"], default="ramp")
    parser.add_argument("--args", nargs="*", default=[])
    parser.add_argument("--mixed", action="store_true")
    opts = parser.parse_args()
    build = Path(os.environ.get("PHASE6_BUILD", ROOT / "build_verilator/phase6"))
    if opts.suite:
        for case in SYNTHETIC:
            simulate(case, build / ("final_" + case.name), fast=True)
    else:
        case = Stream(opts.name, opts.width, opts.height, opts.frames, opts.qp, opts.pattern,
                      opts.mode, opts.layout, tuple(opts.args))
        simulate(case, build / case.name, opts.fast, opts.mixed)


if __name__ == "__main__":
    main()
