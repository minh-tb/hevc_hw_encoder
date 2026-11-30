#!/usr/bin/env python3
"""Generate a deterministic 10-frame 1280x720 10-bit 4:2:0 sequence for HEVC HW tests.

Reads the first 10 frames of Foreman 128x128 10-bit hex files (foreman15_y/u/v.hex),
bilinearly upscales them to 1280x720 (Y) and 640x360 (Cb/Cr), and blends subtle
deterministic spatial-temporal detail across the full frame (explicitly including
bottom rows y=704..719 of the 64x16 partial CTU row).

Outputs:
  - foreman720p_10f_y.hex
  - foreman720p_10f_u.hex
  - foreman720p_10f_v.hex
  - orig_720p_1280x720_10b.yuv
"""

from array import array
from pathlib import Path
import sys


SRC_W = 128
SRC_H = 128
DST_W = 1280
DST_H = 720
NUM_FRAMES = 10


def read_hex_frames(path: Path, count: int) -> list[int]:
    vals: list[int] = []
    with path.open("r", encoding="ascii") as f:
        for line in f:
            s = line.strip()
            if not s:
                continue
            vals.append(int(s, 16))
            if len(vals) >= count:
                break
    if len(vals) != count:
        raise ValueError(f"{path} had {len(vals)} samples, expected {count}")
    return vals


def build_bilinear_lut(src_len: int, dst_len: int) -> list[tuple[int, int, int, int]]:
    """Return (idx0, idx1, w0_q10, w1_q10) per destination coordinate."""
    lut: list[tuple[int, int, int, int]] = []
    scale_num = src_len - 1
    scale_den = dst_len - 1
    for i in range(dst_len):
        num = i * scale_num
        i0 = num // scale_den
        rem = num % scale_den
        i1 = i0 + 1 if i0 + 1 < src_len else i0
        w1 = (rem * 1024 + (scale_den // 2)) // scale_den
        w0 = 1024 - w1
        lut.append((i0, i1, w0, w1))
    return lut


def upscale_plane(
    src_frames: list[int],
    src_w: int,
    src_h: int,
    dst_w: int,
    dst_h: int,
    num_frames: int,
    is_luma: bool,
) -> tuple[array, list[str]]:
    y_lut = build_bilinear_lut(src_h, dst_h)
    x_lut = build_bilinear_lut(src_w, dst_w)
    hex_table = [f"{v:03x}\n" for v in range(1024)]

    src_plane_sz = src_w * src_h
    out_arr = array("H")
    hex_lines: list[str] = []

    for f in range(num_frames):
        base = f * src_plane_sz
        src = src_frames[base : base + src_plane_sz]
        pan_x = f * (4 if is_luma else 2)
        pan_y = f * (2 if is_luma else 1)

        # Precompute horizontal interpolations per source row for this frame
        row_interp: list[list[int]] = []
        for sy in range(src_h):
            srow = src[sy * src_w : (sy + 1) * src_w]
            irow = [
                (srow[x0] * wx0 + srow[x1] * wx1 + 512) >> 10
                for (x0, x1, wx0, wx1) in x_lut
            ]
            row_interp.append(irow)

        for y in range(dst_h):
            y0, y1, wy0, wy1 = y_lut[y]
            r0 = row_interp[y0]
            r1 = row_interp[y1]
            row_vals = [0] * dst_w
            py = y + pan_y
            # Boost subtle high-frequency texture across the whole picture and
            # ensure rich edge/gradient variation in the bottom partial CTU row.
            band_bias = ((y & 7) - 3) if is_luma else (((y & 3) - 1))
            bottom_edge = 12 if (is_luma and y >= 704 and ((y - 704) % 4 == 0)) else 0
            for x in range(dst_w):
                val = (r0[x] * wy0 + r1[x] * wy1 + 512) >> 10
                px = x + pan_x
                if is_luma:
                    tex = (((px * 3 + py * 5) & 31) - 16) + band_bias + bottom_edge
                else:
                    tex = ((((px + py * 2) & 15) - 8) >> 1) + band_bias
                v = val + tex
                if v < 0:
                    v = 0
                elif v > 1023:
                    v = 1023
                row_vals[x] = v
                hex_lines.append(hex_table[v])
            out_arr.extend(row_vals)

    return out_arr, hex_lines


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    src_y_path = root / "foreman15_y.hex"
    src_u_path = root / "foreman15_u.hex"
    src_v_path = root / "foreman15_v.hex"

    src_y = read_hex_frames(src_y_path, NUM_FRAMES * SRC_W * SRC_H)
    src_u = read_hex_frames(src_u_path, NUM_FRAMES * (SRC_W // 2) * (SRC_H // 2))
    src_v = read_hex_frames(src_v_path, NUM_FRAMES * (SRC_W // 2) * (SRC_H // 2))

    y_arr, y_hex = upscale_plane(src_y, SRC_W, SRC_H, DST_W, DST_H, NUM_FRAMES, True)
    u_arr, u_hex = upscale_plane(src_u, SRC_W // 2, SRC_H // 2, DST_W // 2, DST_H // 2, NUM_FRAMES, False)
    v_arr, v_hex = upscale_plane(src_v, SRC_W // 2, SRC_H // 2, DST_W // 2, DST_H // 2, NUM_FRAMES, False)

    (root / "foreman720p_10f_y.hex").write_text("".join(y_hex), encoding="ascii")
    (root / "foreman720p_10f_u.hex").write_text("".join(u_hex), encoding="ascii")
    (root / "foreman720p_10f_v.hex").write_text("".join(v_hex), encoding="ascii")

    y_plane_sz = DST_W * DST_H
    c_plane_sz = (DST_W // 2) * (DST_H // 2)
    yuv_arr = array("H")
    for f in range(NUM_FRAMES):
        yuv_arr.extend(y_arr[f * y_plane_sz : (f + 1) * y_plane_sz])
        yuv_arr.extend(u_arr[f * c_plane_sz : (f + 1) * c_plane_sz])
        yuv_arr.extend(v_arr[f * c_plane_sz : (f + 1) * c_plane_sz])

    if sys.byteorder != "little":
        yuv_arr.byteswap()

    yuv_path = root / "orig_720p_1280x720_10b.yuv"
    yuv_path.write_bytes(yuv_arr.tobytes())

    print(
        f"Generated 720p 10-frame test sequence: "
        f"Y={len(y_hex)} samples, U={len(u_hex)}, V={len(v_hex)}, "
        f"YUV={yuv_path.stat().st_size} bytes"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
