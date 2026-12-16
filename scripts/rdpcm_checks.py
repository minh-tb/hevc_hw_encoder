"""Check committed implicit and explicit RDPCM blocks against HM for all v2 formats."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re

from depth_checks import run_case
from hm_monochrome import decoder
from rtl_sources import ROOT
from stream_cases import STALLS, Stream
from stream_checks import require
from verify import ENCODER_DEFINES, TAPP_DEC, compile_verilator_tb


COUNTERS = ("intra_bypass", "intra_ts", "inter_bypass", "inter_ts", "hor", "ver",
            "sizes", "off", "dirs", "trials", "wins")
FORMATS = ("400", "420", "422", "444")
STRIPES = tuple(Stream(name, 64, 64, 2, 18, pattern="stripe", mode=mode, extra=("+GOP=0", *STALLS))
                for name, mode in (("skip", 0), ("bypass", 2)))


def activation(log, kind):
    """Validate final coded blocks separately from forward-transform trials."""
    lines = [line for line in log.splitlines() if line.startswith("RDPCM ")]
    require(len(lines) == 1, f"{kind} expected one RDPCM summary")
    match = re.fullmatch("RDPCM " + " ".join(
        key + (r"=([0-9a-fA-F])" if key == "sizes" else r"=(\d+)") for key in COUNTERS), lines[0])
    require(match, f"{kind} malformed RDPCM counters")
    c = {k: int(v, 16 if k == "sizes" else 10) for k, v in zip(COUNTERS, match.groups())}
    require(c["hor"] + c["ver"] == sum(c[k] for k in COUNTERS[:4]) > 0, "RDPCM block count")
    require(c["dirs"] == c["inter_bypass"] + c["inter_ts"], "explicit direction count")
    require(c["trials"] >= c["wins"] >= c["intra_ts"] + c["inter_ts"], "TS selection")
    if kind == "skip":
        require(c["intra_ts"] and c["inter_ts"] and not (c["intra_bypass"] or c["inter_bypass"]
                                                        or c["sizes"]), "implicit and explicit TS")
    else:
        require(c["intra_bypass"] and not (c["intra_ts"] or c["inter_ts"]), "implicit bypass")
        if kind == "bypass":
            require(c["inter_bypass"], "explicit bypass")
        else:
            require(c["sizes"] & {"medium": 4, "fine": 8}[kind], "large implicit transform")
    return c


def check(sim, output, mono_decoder, test):
    chroma, depth, case = test
    folder = output / FORMATS[chroma]
    enabled = case.name != "fine_off"
    result = run_case(sim, folder, depth, case, chroma, mono_decoder if not chroma else TAPP_DEC,
                      rdpcm=enabled)
    path = folder / result["case"]
    trace = (path / "decoder.log").read_text(errors="replace").splitlines()
    require(f"parsed sps_extension_present_flag = {int(enabled)}" in trace, "wrong SPS extension")
    for syntax in ("implicit_rdpcm_enabled_flag", "explicit_rdpcm_enabled_flag"):
        flags = [line for line in trace if line.startswith(f"parsed {syntax} = ")]
        require(flags == ([f"parsed {syntax} = 1"] if enabled else []), f"unexpected {syntax}")
    log = (path / "rtl.log").read_text(errors="replace")
    if enabled:
        result.update(activation(log, case.name))
    else:
        require(not any(line.startswith("RDPCM ") for line in log.splitlines()), "unexpected RDPCM")
    return dict(sampling=FORMATS[chroma], rdpcm=enabled, **result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/rdpcm_gate")
    parser.add_argument("--build-jobs", type=int, default=6)
    parser.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args()
    root = args.build_dir.resolve()
    output = root / "rdpcm"
    output.mkdir(parents=True, exist_ok=True)
    results = output / "results.json"
    results.unlink(missing_ok=True)
    mono_decoder = decoder(root, args.build_jobs)
    sim = compile_verilator_tb(root / "v2/phase7_1080p", "tb/tb_full_encoder/tb_b_frame_encoder.v",
                               "tb_b_frame_encoder", (*ENCODER_DEFINES, "EXTENDED_PROFILE"),
                               1, args.build_jobs, True)
    tests = [(fmt, depth, case) for fmt in range(4) for depth in (8, 10, 12) for case in STRIPES]
    # Exercise chroma groups 16..63 and both large implicit sizes. Keep a tool-off control.
    for depth, name in ((8, "fine"), (10, "fine"), (12, "fine"), (10, "medium"), (10, "fine_off")):
        pattern = "fine" if name == "fine_off" else name
        tests.append((3, depth, Stream(name, 64, 64, 1, 22, pattern=pattern, mode=2, extra=("+GOP=0",))))
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        rows = list(pool.map(lambda test: check(sim, output, mono_decoder, test), tests))
    sizes = 0
    for row in rows:
        sizes |= row.get("sizes", 0)
    require(sizes == 15, "missing implicit bypass size")
    print("Committed RDPCM blocks", {k: sum(row.get(k, 0) for row in rows) for k in COUNTERS[:6]})
    results.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
