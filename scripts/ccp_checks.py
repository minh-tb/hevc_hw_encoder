"""Encode 4:4:4 residual-correlation patterns with CCP, then verify HM and syntax."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re

from depth_checks import run_case
from rdpcm_checks import activation as rdpcm_activation
from rtl_sources import ROOT
from stream_cases import STALLS, Stream
from stream_checks import require
from verify import ENCODER_DEFINES, compile_verilator_tb


COUNTERS = ("cb", "cr", "zero_cb", "zero_cr", "fix_cb", "fix_cr", "intra", "inter",
            "pos", "neg", "off", "inverse")
CASES = (
    # These inter ramps exercise all four quadrants of a 64x64 CU.
    ("ramp18", "ramp8", 18, False, False),
    ("ramp27", "ramp8", 27, False, False),
    ("copy", "stripe", 18, True, False),
    ("half", "half", 18, False, False),
    ("opposed", "opposed", 18, True, True),
    ("skip", "opposed", 18, False, True),
)


def activation(log):
    lines = [line for line in log.splitlines() if line.startswith("CCP ")]
    require(len(lines) == 1, "expected one CCP summary")
    match = re.fullmatch("CCP " + " ".join(k + r"=(\d+)" for k in COUNTERS), lines[0])
    require(match, "malformed CCP counters")
    c = dict(zip(COUNTERS, map(int, match.groups())))
    for plane in ("cb", "cr"):
        require(0 < c["zero_"+plane] <= c[plane], f"missing or inconsistent zero CBF {plane}")
        require(c["fix_"+plane] > 0, f"no reconstructed zero-CBF corrections on {plane}")
    require(c["intra"] and c["inter"], "CCP missing for intra or inter")
    require(c["cb"] + c["cr"] == c["intra"] + c["inter"] == c["pos"] + c["neg"] == c["inverse"],
            "CCP syntax and reconstruction counts disagree")
    return c


def check(sim, output, test):
    depth, (name, pattern, qp, bypass, rdpcm) = test
    case = Stream(name, 64, 64, 2, qp, pattern=pattern, mode=2 if bypass else 0,
                  extra=("+GOP=0", *STALLS))
    row = run_case(sim, output, depth, case, 3, rdpcm=rdpcm, ccp=True)
    folder = output / row["case"]
    log = (folder / "rtl.log").read_text(errors="replace")
    trace = (folder / "decoder.log").read_text(errors="replace").splitlines()
    for field, expected in (("sps_extension_present_flag", 1), ("pps_extension_present_flag", 1),
                            ("cross_component_prediction_enabled_flag", 1),
                            ("implicit_rdpcm_enabled_flag", int(rdpcm)),
                            ("explicit_rdpcm_enabled_flag", int(rdpcm))):
        flags = [line for line in trace if line.startswith(f"parsed {field} = ")]
        require(flags == [f"parsed {field} = {expected}"], f"{name} unexpected {field}")
    counts = activation(log)
    if rdpcm:
        require(counts["pos"] and counts["neg"], "expected both signs")
        counts.update({"rdpcm_"+key: value for key, value in rdpcm_activation(
            log, "bypass" if bypass else "skip").items()})
    return dict(rdpcm=rdpcm, **row, **counts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/ccp_gate")
    parser.add_argument("--build-jobs", type=int, default=6)
    parser.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args()
    root = args.build_dir.resolve()
    output = root / "ccp"
    output.mkdir(parents=True, exist_ok=True)
    results = output / "results.json"
    results.unlink(missing_ok=True)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    tests = [(d, case) for d in (8, 10, 12) for case in CASES]
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        rows = list(pool.map(lambda test: check(sim, output, test), tests))
    print("CCP totals", {k: sum(row[k] for row in rows) for k in COUNTERS})
    results.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
