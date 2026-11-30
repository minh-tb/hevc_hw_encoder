#!/usr/bin/env python3
"""Download real Xiph.org foreman_cif.y4m (352x288) and prepare 10-bit 1280x720 4:2:0 inputs.

Outputs in the repository root:
  - foreman_cif.y4m (downloaded if absent or size mismatch; expected 45,621,044 bytes)
  - foreman720p_<N>f_y.hex
  - foreman720p_<N>f_u.hex
  - foreman720p_<N>f_v.hex
  - orig_foreman_720p_<N>f_1280x720_10b.yuv
"""

from __future__ import annotations

import argparse
from array import array
from pathlib import Path
import subprocess
import sys
from PIL import Image


FOREMAN_CIF_URL = "https://media.xiph.org/video/derf/y4m/foreman_cif.y4m"
EXPECTED_Y4M_BYTES = 45621044
DST_W = 1280
DST_H = 720


def ensure_y4m(y4m_path: Path, url: str = FOREMAN_CIF_URL) -> None:
    if y4m_path.is_file() and y4m_path.stat().st_size == EXPECTED_Y4M_BYTES:
        print(f"Using existing {y4m_path.name} ({y4m_path.stat().st_size:,d} bytes)")
        return
    if y4m_path.exists():
        y4m_path.unlink()
    print(f"Downloading {url} -> {y4m_path}...")
    res = subprocess.run(
        ["curl.exe", "-fL", "-o", str(y4m_path), url],
        check=False,
    )
    if res.returncode != 0 or not y4m_path.is_file():
        raise RuntimeError(f"curl.exe failed to download {url} (rc={res.returncode})")
    size = y4m_path.stat().st_size
    if size != EXPECTED_Y4M_BYTES:
        raise RuntimeError(f"Unexpected {y4m_path.name} size: {size} bytes (expected {EXPECTED_Y4M_BYTES})")
    print(f"Downloaded {y4m_path.name} ({size:,d} bytes)")


def parse_y4m_header(f) -> tuple[int, int]:
    header_line = f.readline()
    if not header_line.startswith(b"YUV4MPEG2"):
        raise ValueError(f"Invalid Y4M header: {header_line!r}")
    tokens = header_line.decode("ascii").split()
    width = height = None
    chroma = "420jpeg"
    for tok in tokens[1:]:
        if tok.startswith("W"):
            width = int(tok[1:])
        elif tok.startswith("H"):
            height = int(tok[1:])
        elif tok.startswith("C"):
            chroma = tok[1:]
    if width != 352 or height != 288 or not chroma.startswith("420"):
        raise ValueError(f"Unexpected Y4M geometry/format: W={width}, H={height}, C={chroma}")
    return width, height


def main() -> int:
    parser = argparse.ArgumentParser(description="Prepare 720p 10-bit 4:2:0 Foreman inputs from foreman_cif.y4m")
    parser.add_argument("--frames", type=int, default=60, help="Number of frames to export (default: 60)")
    args = parser.parse_args()

    num_frames = args.frames
    if num_frames <= 0:
        raise ValueError("--frames must be positive")

    root = Path(__file__).resolve().parent.parent
    y4m_path = root / "foreman_cif.y4m"
    ensure_y4m(y4m_path)

    hex_y_path = root / f"foreman720p_{num_frames}f_y.hex"
    hex_u_path = root / f"foreman720p_{num_frames}f_u.hex"
    hex_v_path = root / f"foreman720p_{num_frames}f_v.hex"
    yuv_path = root / f"orig_foreman_720p_{num_frames}f_1280x720_10b.yuv"

    hex_lut = [f"{(v << 2):03x}\n" for v in range(256)]
    u16_lut = [v << 2 for v in range(256)]

    dst_cw = DST_W // 2
    dst_ch = DST_H // 2
    need_byteswap = sys.byteorder != "little"

    y_lines = 0
    u_lines = 0
    v_lines = 0

    with (
        y4m_path.open("rb") as f_in,
        hex_y_path.open("w", encoding="ascii", buffering=1 << 20) as f_hy,
        hex_u_path.open("w", encoding="ascii", buffering=1 << 20) as f_hu,
        hex_v_path.open("w", encoding="ascii", buffering=1 << 20) as f_hv,
        yuv_path.open("wb") as f_yuv,
    ):
        src_w, src_h = parse_y4m_header(f_in)
        src_cw, src_ch = src_w // 2, src_h // 2
        y_sz = src_w * src_h
        c_sz = src_cw * src_ch

        for idx in range(num_frames):
            frame_hdr = f_in.readline()
            if not frame_hdr.startswith(b"FRAME"):
                raise EOFError(f"Unexpected frame header at frame {idx}: {frame_hdr!r}")

            raw_y = f_in.read(y_sz)
            raw_u = f_in.read(c_sz)
            raw_v = f_in.read(c_sz)
            if len(raw_y) != y_sz or len(raw_u) != c_sz or len(raw_v) != c_sz:
                raise EOFError(f"Truncated Y4M plane data at frame {idx}")

            up_y = Image.frombytes("L", (src_w, src_h), raw_y).resize(
                (DST_W, DST_H), Image.Resampling.BICUBIC
            ).tobytes()
            up_u = Image.frombytes("L", (src_cw, src_ch), raw_u).resize(
                (dst_cw, dst_ch), Image.Resampling.BICUBIC
            ).tobytes()
            up_v = Image.frombytes("L", (src_cw, src_ch), raw_v).resize(
                (dst_cw, dst_ch), Image.Resampling.BICUBIC
            ).tobytes()

            f_hy.write("".join(hex_lut[b] for b in up_y))
            f_hu.write("".join(hex_lut[b] for b in up_u))
            f_hv.write("".join(hex_lut[b] for b in up_v))
            y_lines += len(up_y)
            u_lines += len(up_u)
            v_lines += len(up_v)

            frame_arr = array("H", (u16_lut[b] for b in up_y))
            frame_arr.extend(u16_lut[b] for b in up_u)
            frame_arr.extend(u16_lut[b] for b in up_v)
            if need_byteswap:
                frame_arr.byteswap()
            f_yuv.write(frame_arr.tobytes())

    print(
        f"Prepared {num_frames}-frame 1280x720 10-bit Foreman: "
        f"Y={y_lines:,d} lines, U={u_lines:,d} lines, V={v_lines:,d} lines, "
        f"YUV={yuv_path.stat().st_size:,d} bytes"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
