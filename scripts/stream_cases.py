"""Shared Main10 stream definitions and deterministic planar input fixtures."""
from array import array
from dataclasses import dataclass
from pathlib import Path
import random

from rtl_sources import ROOT


@dataclass(frozen=True)
class Stream:
    name: str
    width: int = 128
    height: int = 128
    frames: int = 3
    qp: int = 22
    pattern: str = ""
    mode: int = 0
    layout: int = 0
    extra: tuple = ()
    picture_hash: bool = True

    @property
    def exact(self):
        return (self.mode & 3) == 2

    @property
    def has_entry_points(self):
        return bool(self.mode & 8 or self.layout >> 16)

    def plusargs(self):
        args = ["+HASH"] if self.picture_hash else []
        if self.mode:
            args.append(f"+P6={self.mode:x}")
        if self.layout:
            args.append(f"+LAYOUT={self.layout:x}")
        return [*args, *self.extra]

    def stage(self, directory, prefix="input"):
        if self.pattern:
            return gen_pattern_hex_and_yuv(directory, self.width, self.height, self.frames, self.pattern, prefix)
        return stage_foreman_128p_3f(directory, prefix)


STALLS = ("+STALL_DPB", "+STALL_OUT")
FOREMAN = (
    *(Stream(f"legacy{qp}", qp=qp, picture_hash=False) for qp in (22, 27, 32, 37)),
    Stream("exact", mode=2, extra=("+STALL_DPB",)),
    Stream("adaptive", qp=27, mode=5),
    Stream("independent", qp=27, layout=1, extra=("+STALL_DPB",)),
    Stream("dependent", qp=32, layout=0x100, extra=("+P5=5f", "+GOP=2", "+STALL_DPB")),
    Stream("exact_dep", mode=2, layout=0x100),
    Stream("wpp", mode=8, extra=STALLS),
    Stream("wpp_dep", qp=27, mode=8, layout=0x100, extra=("+P5=5f", "+GOP=2", *STALLS)),
)
SYNTHETIC = (
    Stream("tiles", 512, 256, 3, pattern="ramp", layout=0x01010001, extra=(*STALLS, "+P5=17", "+GOP=2")),
    Stream("grid", 512, 256, 1, pattern="ramp", layout=0x01010000, extra=STALLS),
    Stream("uneven", 576, 192, 1, pattern="split", mode=2, layout=0x01010102, extra=STALLS),
    Stream("one_column", 64, 192, 1, pattern="ramp", mode=8, extra=STALLS),
    Stream("wavefront", 192, 192, 3, pattern="split", mode=10, extra=STALLS),
    Stream("combined", 192, 192, 3, pattern="split", mode=10, layout=0x102, extra=(*STALLS, "+GOP=2", "+P5=5f")),
)
STREAMS = {case.name: case for case in (*FOREMAN, *SYNTHETIC)}


def gen_pattern_hex_and_yuv(
    case_dir: Path,
    width: int,
    height: int,
    frames: int,
    pattern: str,
    prefix: str = "input",
    seed: int = 61,
) -> Path:
    rng = random.Random(seed)
    source = array("H")
    planes = [array("H") for _ in range(3)]
    for poc in range(frames):
        for c, s in enumerate((1, 2, 2)):
            for y in range(height // s):
                for x in range(width // s):
                    v = (180 + 3 * x + 2 * y if c == 0 else 440 + x - y + c * 19) + (poc * 7) % 80
                    if pattern == "edges":
                        v = 1023 * ((x // 8 + y // 8 + poc + c) % 2)
                    elif pattern == "noise" or (pattern == "split" and (x * s < width // 2)):
                        v = rng.randrange(1024)
                    elif pattern == "zero":
                        v = 0
                    val = v & 1023
                    planes[c].append(val)
                    source.append(val)
    for plane, values in zip(("y", "u", "v"), planes):
        (case_dir / f"{prefix}_{plane}.hex").write_text("".join(f"{val:03x}\n" for val in values), encoding="ascii")
    yuv_path = case_dir / ("in.yuv" if prefix == "in" else "input.yuv")
    yuv_path.write_bytes(source.tobytes())
    return yuv_path


def stage_foreman_128p_3f(case_dir: Path, prefix: str = "input") -> Path:
    frame_y = 128 * 128
    frame_c = 64 * 64
    planes = []
    for c, count in zip(("y", "u", "v"), (frame_y, frame_c, frame_c)):
        src_hex = ROOT / f"foreman_{c}.hex"
        lines = src_hex.read_text(encoding="ascii").split()[: count * 3]
        (case_dir / f"{prefix}_{c}.hex").write_text("\n".join(lines) + "\n", encoding="ascii")
        planes.append(array("H", (int(x, 16) for x in lines)))
    yuv = b"".join(a[f * n : (f + 1) * n].tobytes() for f in range(3) for a, n in zip(planes, (frame_y, frame_c, frame_c)))
    expected = (ROOT / "orig_foreman_128x128_10b.yuv").read_bytes()[: len(yuv)]
    if len(yuv) != 128 * 128 * 3 * 3 or yuv != expected:
        raise ValueError("Foreman 128x128 3f hex/yuv mismatch")
    yuv_path = case_dir / ("in.yuv" if prefix == "in" else "input.yuv")
    yuv_path.write_bytes(yuv)
    return yuv_path
