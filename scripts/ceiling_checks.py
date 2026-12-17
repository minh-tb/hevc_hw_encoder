"""Encode a lossless picture through both AXI wrappers at the runtime ceiling."""
import argparse
from array import array
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
from pathlib import Path

from depth_checks import check_headers
from rtl_sources import ROOT
from stream_cases import Stream
from stream_checks import check_decoder, require
from verify import TAPP_DEC, compile_verilator_tb, run_cmd


def plane(width, height, fmt, component):
    """Flat patches with a distinct bottom row and right column expose padding errors."""
    step = 2 if component and fmt == 5 else 1
    width, height = width // step, height // step
    mask = 1023 if fmt == 5 else 4095
    values = array("H")
    for y in range(height):
        base = 1703 * component + 177 * (y // 32) + 711 * (y == height - 1)
        values.extend((base + 301 * (x // 32) + 259 * (x == width - 1)) & mask
                      for x in range(width))
    return values


def check_trace(log, width, height, fmt):
    count = ((width + 63)//64) * ((height + 63)//64)
    rows = [s for s in log.splitlines() if s.startswith("FRAME ")]
    expected = (f"FRAME fmt={fmt:02x} width={width} height={height} "
                f"samples={count * 4096} ends={count} starts=1")
    require(rows == [expected] and "[ERROR]" not in log, f"wrong accepted video framing {rows}")


def compare_pixels(source, decoded, expected_bytes):
    require(len(source) == len(decoded) == expected_bytes, "wrong planar size")
    if source != decoded:
        a, b = array("H", source), array("H", decoded)
        index = next(i for i, pair in enumerate(zip(a, b)) if pair[0] != pair[1])
        raise ValueError(f"sample {index} expected {a[index]}, decoded {b[index]}")


def run(root, small, jobs, build_jobs):
    width, height = (136, 136) if small else (1920, 1080)
    target = root / "ceiling" / f"{width}x{height}"
    target.mkdir(parents=True, exist_ok=True)
    report = target / "results.json"
    report.unlink(missing_ok=True)
    sims = {}
    for v in (1, 2):
        defines = ("QUIET_SIM", "FULL_FRAME") + (("EXTENDED_PROFILE",) if v == 2 else ())
        sims[v] = compile_verilator_tb(root / f"ceiling/axi_v{v}",
                                       "tb/tb_full_encoder/tb_runtime_resolution_axi.sv",
                                       "tb_runtime_resolution_axi", defines, 1, build_jobs, True)

    def encode(item):
        version, fmt = item
        tag = f"v{version}_{fmt:02x}"
        directory = target / tag
        directory.mkdir(exist_ok=True)
        for filename in ("out.bin", "decoded.yuv", "decoder.log", "rtl.log"):
            (directory / filename).unlink(missing_ok=True)
        source = array("H")
        for c, name in enumerate("yuv"):
            samples = plane(width, height, fmt, c)
            source.extend(samples)
            with (directory / f"in_{name}.hex").open("w", encoding="ascii") as stream:
                stream.writelines(f"{v:03x}\n" for v in samples)
        exe, env = sims[version]
        args = (["+SMALL_FRAME"] if small else []) + (["+FULL_444"] if fmt == 11 else [])
        run_cmd(directory, [exe, *args], directory / "rtl.log", env)
        check_trace((directory / "rtl.log").read_text(errors="replace"), width, height, fmt)
        data = (directory / "out.bin").read_bytes()
        depth = 10 if fmt == 5 else 12
        check_headers(data, depth, Stream(tag, width, height, 1, mode=2), fmt & 3)
        run_cmd(directory, [TAPP_DEC, "-b", "out.bin", "-o", "decoded.yuv", "-d", depth],
                directory / "decoder.log")
        check_decoder(directory, 1)
        decoded = (directory / "decoded.yuv").read_bytes()
        compare_pixels(source.tobytes(), decoded, width * height * (3 if fmt == 5 else 6))
        high = sum(p > 1023 for p in source)
        require((high > 0) == (fmt == 11), "upper sample bits")
        print(f"PASS {tag} {width}x{height} bytes={len(decoded)} max_diff=0 above_1023={high}", flush=True)
        return dict(case=tag, width=width, height=height, stream_bytes=len(data),
                    planar_bytes=len(decoded), max_diff=0, above_1023=high,
                    stream_sha256=sha256(data).hexdigest(), recon_sha256=sha256(decoded).hexdigest())

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        rows = list(pool.map(encode, [(1, 5), (2, 5), (2, 11)]))
    for key in ("stream_sha256", "recon_sha256"):
        require(rows[0][key] == rows[1][key], f"Main10 wrapper mismatch {key}")
    report.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")
    print("PASS v1/v2 Main10 hashes and v2 12-bit 4:4:4 lossless")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/signoff_gate")
    parser.add_argument("--small", action="store_true", help="use the 136x136 partial-frame fixture")
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--build-jobs", type=int, default=4)
    args = parser.parse_args()
    run(args.build_dir.resolve(), args.small, args.jobs, args.build_jobs)
