"""Exercise committed IBC surface traffic on repeated lossless pictures."""
import argparse
from array import array
import json
from pathlib import Path
import re

from rtl_sources import ROOT
from scc_checks import encode
from stream_cases import STALLS, Stream
from stream_checks import require
from verify import ENCODER_DEFINES, compile_verilator_tb


# One CTU per independent region forces all eligible reads to be local.
# The same content in dependent segments has a legal cross-CTU candidate.
CASES = (
    ("disabled", 0x05, 128, 64, "exact", 0, False),
    ("duplicate", 0x45, 128, 64, "exact", 0, True),
    ("tiles", 0x47, 128, 128, "exact", 0x01010000, False),
    ("partial", 0x40, 136, 72, "exact", 0, True),
    ("dependent", 0x41, 64, 128, "exact", 0x100, True),
    ("independent", 0x43, 64, 128, "exact", 1, False),
    ("stripes", 0x45, 192, 64, "stripe", 0, True),
)


def check_counts(log, expected, remote):
    rows = re.findall(r"^IBC surface writes=(\d+) reads=(\d+) local=(\d+) matches=(\d+)$", log, re.M)
    require(len(rows) == int(expected > 0), "missing, repeated or unexpected IBC count")
    writes, reads, local, matches = map(int, rows[0]) if rows else (0, 0, 0, 0)
    require(writes == expected, f"wrong surface coverage {writes} != {expected}")
    require((reads > 0) == remote, f"unexpected DDR read count {reads}")
    require((local > 0) == bool(expected) and (matches > 0) == bool(expected),
            "inactive forwarding or probe comparison")
    return dict(writes=writes, reads=reads, local=local, matches=matches)


def run_case(sim, decoder, build, setting):
    name, code, width, height, pattern, layout, remote = setting
    case = Stream(pattern, width, height, 1, 22, pattern=pattern, layout=layout, mode=2, extra=STALLS)
    folder = build / name
    row = encode(sim, decoder, folder, code, case)
    log = (folder / "rtl.log").read_text(errors="replace")
    # Compare the complete pre-filter planes against the original input.
    source = array("H" if code & 4 else "B")
    for p in ("yuv" if code & 3 else "y"):
        with (folder / f"in_{p}.hex").open() as f:
            source.extend(int(line, 16) for line in f)
    require(source.tobytes() == (folder / "hw_recon_pre.yuv").read_bytes()
            == (folder / "decoded.yuv").read_bytes(), f"{name} lossless plane mismatch")
    require(len(source) % 16 == 0, "partial DDR word")
    counts = check_counts(log, len(source)//16 if code & 64 else 0, remote)
    print(f"PASS {name} {counts} bytes={row['planar_bytes']} max_diff=0", flush=True)
    return dict(case=name, **counts, **row)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--scm-decoder", type=Path, required=True)
    parser.add_argument("--build-jobs", type=int, default=2)
    args = parser.parse_args()
    root = args.build_dir.resolve()
    decoder = args.scm_decoder.resolve()
    require(not root.is_relative_to(ROOT) and decoder.is_file(), "use external builds with stock SCM")
    build = root / "ibc_surface"
    build.mkdir(parents=True, exist_ok=True)
    report = build / "results.json"
    report.unlink(missing_ok=True)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    rows = [run_case(sim, decoder, build, item) for item in CASES]
    require(rows[0]["recon_sha256"] == rows[1]["recon_sha256"], "IBC changed an exact picture")
    report.write_text(json.dumps(rows, indent=2) + "\n")
    print(f"PASS {len(rows)} IBC storage cases, max_diff=0")


if __name__ == "__main__":
    main()
