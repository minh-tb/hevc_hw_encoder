"""Verify two Main10 lossless AXI pictures against HM 18.0 and the 7I hashes."""
import argparse
from array import array
from hashlib import sha256
import os
from pathlib import Path
import sys

from rtl_sources import ROOT
from stream_checks import check_decoder, require
from verify import compile_verilator_tb, decode, run_cmd


# The stream includes the six-byte Annex B EOS added by the AXI bench.
# Each tuple gives stream bytes, stream SHA-256 and planar reconstruction SHA-256.
EXPECTED = {
    (136, 136): (
        23582,
        "14e9e041817b85e08fb7dbe5748a47da96c953f2c7bb7033229083a84a411435",
        "b82f352cf1929a1335b8eb63efcabbd25d0f6e320f8cf7aae91f2f35d9174806",
    ),
    (1920, 1080): (
        2119033,
        "ca54a24a6cda0d5be613d7ed063e049e8c15583323134ea6889be8dfb3c1593a",
        "f09c1253fa707578f9d5b811da7a25d17471f6b5483b21a6eec8677ed4b78c7c",
    ),
}


def picture(folder, width, height):
    """Mark the right and bottom edges separately to detect stale CTU references."""
    source = array("H")
    for component, name in enumerate("yuv"):
        w, h = (width, height) if not component else (width // 2, height // 2)
        with (folder / f"in_{name}.hex").open("w", encoding="ascii") as f:
            for y in range(h):
                base = 1703 * component + 177 * (y // 32) + 711 * (y == h - 1)
                row = [(base + 301 * (x // 32) + 259 * (x == w - 1)) & 1023 for x in range(w)]
                source.extend(row)
                f.writelines(f"{value:03x}\n" for value in row)
    if sys.byteorder != "little":
        source.byteswap()
    return source.tobytes()


def verify_frame(sim, root, width, height):
    exe, env = sim
    folder = root / f"{width}x{height}"
    folder.mkdir(parents=True, exist_ok=True)
    for name in ("out.bin", "decoded.yuv", "decoder.log", "rtl.log"):
        (folder / name).unlink(missing_ok=True)
    expected = picture(folder, width, height)
    args = ["+LOSSLESS"] + (["+SMALL_FRAME"] if width == 136 else [])
    run_cmd(folder, [exe, *args], folder / "rtl.log", env)
    log = (folder / "rtl.log").read_text(errors="replace")
    ctus = ((width + 63) // 64) * ((height + 63) // 64)
    marker = f"PASS lossless {width}x{height} samples={ctus*4096} CTUs={ctus}"
    require(log.count(marker) == 1 and "[ERROR]" not in log, f"{folder}: bad AXI framing")
    stream = (folder / "out.bin").read_bytes()
    decode(folder, "out.bin")
    check_decoder(folder, 1)
    pixels = (folder / "decoded.yuv").read_bytes()
    require(len(pixels) == width * height * 3, f"{folder}: wrong planar length")
    require(pixels == expected, f"{folder}: HM reconstruction differs from the input")
    observed = len(stream), sha256(stream).hexdigest(), sha256(pixels).hexdigest()
    require(observed == EXPECTED[width, height], f"{folder}: unexpected length or hashes {observed}")
    print(f"PASS {width}x{height} stream={len(stream)} planar={len(pixels)} max_diff=0 "
          f"stream_sha256={observed[1]} recon_sha256={observed[2]}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path,
                        default=os.environ.get("HEVC_VERIFY_BUILD_DIR", ROOT / "build_verilator"))
    parser.add_argument("--build-jobs", type=int, default=4)
    args = parser.parse_args()
    root = args.build_dir.resolve() / "ceiling"
    sim = compile_verilator_tb(root / "axi", "tb/tb_full_encoder/tb_runtime_resolution_axi.sv",
                               "tb_runtime_resolution_axi", ("QUIET_SIM",), 1, args.build_jobs, True)
    for width, height in EXPECTED:
        verify_frame(sim, root, width, height)


if __name__ == "__main__":
    main()
