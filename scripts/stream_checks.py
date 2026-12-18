"""Checks shared by fixed-size, runtime-size and AXI simulations."""
from array import array
from hashlib import sha256
import re

from phase6_headers import check_entries, check_segments


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_hm_version(directory, *, scm=False):
    version = "16.21_SCM8.8" if scm else "18.0"
    path = directory / "decoder.log"
    with path.open("rb") as log:
        require(f"HM software: Decoder Version [{version}]".encode("ascii") in log.read(1024),
                f"{path}: expected HM {version} decoder")


def check_decoder(directory, frames, picture_hash=True, collect_entries=False, *, scm=False):
    """Read verbose HM traces incrementally, keeping only entry-point syntax."""
    path = directory / "decoder.log"
    check_hm_version(directory, scm=scm)
    pictures = hashes = 0
    entries = []
    with path.open("rb") as log:
        for line in log:
            if line.startswith(b"POC") and re.match(rb"POC\s+\d+\s+TId:", line):
                pictures += 1
                hashes += int(b"(OK)" in line)
            if collect_entries and b"parsed " in line and (b"entry_point" in line or b"offset_len_minus1" in line):
                entries.append(line)
            upper = line.upper()
            if b"ERROR" in upper or b"MISMATCH" in upper:
                raise ValueError(f"{path}: {line[:240].decode(errors='replace').strip()}")
    require(pictures == frames, f"{path}: {pictures} pictures, expected {frames}")
    if picture_hash:
        require(hashes == frames, f"{path}: {hashes} matching SEI hashes, expected {frames}")
    return b"".join(entries).decode(errors="replace")


def read_yuv(path, width, height, frames):
    size = width * height * frames * 3  # Main10 4:2:0 stored in 16-bit words
    actual = path.stat().st_size
    require(actual == size, f"{path}: {actual} bytes, expected {size}")
    return path.read_bytes()


def compare_reconstruction(directory, width, height, frames):
    rtl = read_yuv(directory / "hw_recon.yuv", width, height, frames)
    hm = read_yuv(directory / "decoded.yuv", width, height, frames)
    if rtl != hm:
        pairs = zip(array("H", rtl), array("H", hm))
        index, (a, b) = max(enumerate(pairs), key=lambda pair: abs(pair[1][0] - pair[1][1]))
        raise ValueError(f"{directory}: HM max_diff={abs(a-b)} at sample {index}, RTL={a}, HM={b}")
    return rtl


def check_encode(directory):
    log = (directory / "rtl.log").read_text(errors="replace")
    require("Encoding Finished Successfully" in log, f"{directory}: incomplete encode")
    data = (directory / "str_b_frame.bin").read_bytes()
    require(data, f"{directory}: empty bitstream")
    return data, log


def check_stream(directory, case):
    """Check the actual source, coded syntax, HM output and reconstructed pixels."""
    dims = case.width, case.height, case.frames
    data, log = check_encode(directory)
    trace = check_decoder(directory, case.frames, case.picture_hash, case.has_entry_points)
    source = read_yuv(directory / "input.yuv", *dims)
    recon = compare_reconstruction(directory, *dims)
    if case.exact:
        require(source == recon, f"{case.name}: lossless reconstruction differs from input")
        if case.pattern == "split":
            require("P6_CU pcm=1" in log and "P6_CU pcm=0 bypass=1" in log,
                    f"{case.name}: expected both PCM and bypass CUs")
    check_segments(data, case.frames, case.width, case.height, case.layout)
    if case.has_entry_points:
        check_entries(data, log, trace)
    return dict(dimensions=[case.width, case.height], frames=case.frames, bytes=len(data),
                max_diff=0, source_exact=source == recon, stream_sha256=sha256(data).hexdigest(),
                reconstruction_sha256=sha256(recon).hexdigest(), source_sha256=sha256(source).hexdigest())


def check_reference(name, actual, expected):
    for field, value in expected.items():
        require(actual[field] == value, f"{name}: {field} is {actual[field]}, expected {value}")
