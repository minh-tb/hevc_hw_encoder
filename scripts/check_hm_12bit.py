"""Exercise HM's installed 12-bit decoder with a deterministic one-frame RExt stream."""
from array import array
from hashlib import sha256
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "HM/bin/mgwmake/gcc-mingw-14.2/x86_64/release"


def probe(directory, binary_dir=BIN):
    source = array("H", ((x * 61 + y * 127 + c * 823) & 4095
                         for c, size in enumerate((64, 32, 32))
                         for y in range(size) for x in range(size)))
    (directory / "input.yuv").write_bytes(source.tobytes())
    for app, args in (
        ("TAppEncoder.exe", ["-c", ROOT / "HM/cfg/encoder_intra_main_rext.cfg",
                             "-i", "input.yuv", "-b", "fixture.bin", "-o", "reference.yuv",
                             "-wdt", "64", "-hgt", "64", "-f", "1", "-fr", "30", "-q", "22",
                             "--InternalBitDepth=12", "--InputBitDepth=12", "--OutputBitDepth=12",
                             "--InputChromaFormat=420", "--ExtendedPrecision=0", "--SEIDecodedPictureHash=1"]),
        ("TAppDecoder.exe", ["-b", "fixture.bin", "-o", "decoded.yuv", "-d", "12"]),
    ):
        result = subprocess.run([binary_dir / app, *args], cwd=directory, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, errors="replace")
        if result.returncode:
            raise RuntimeError(result.stdout[-1700:])
    pixels = (directory / "decoded.yuv").read_bytes()
    above = sum(v > 1023 for v in array("H", pixels))
    if ("18.0" not in result.stdout or result.stdout.count("(OK)") != 1 or len(pixels) != len(source)*2
            or pixels != (directory / "reference.yuv").read_bytes() or not above
            or sha256(pixels).hexdigest() != "fa31295c64a2e3cce5dafffa02ede16b72e5bff89a992483dc3417c6c07ea86e"):
        raise RuntimeError(f"Invalid 12-bit result ({len(pixels)} bytes, high samples {above})\n{result.stdout[-500:]}")
    print(f"PASS HM 18.0 12-bit 420 bytes={len(pixels)} max_diff=0 samples>1023={above}"
          f" reconstruction_sha256={sha256(pixels).hexdigest()}")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        probe(Path(tmp))
