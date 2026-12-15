"""Directed format and layout tests, source hygiene and v1/v2 reset parity."""
import argparse
import json
import re
import tempfile
from pathlib import Path
from types import SimpleNamespace

from check_hm_12bit import probe
from phase6_checks import mirror, reference
from rtl_sources import ROOT, rtl_sources
from stream_cases import STREAMS
from unit_runner import run, check
from verify import REFERENCE, run_axi, run_stream


def check_design():
    sources = rtl_sources()
    for path in sources:
        text = re.sub(r"//[^\n]*|/\*.*?\*/", "", path.read_text(encoding="utf-8-sig"), flags=re.S)
        modules = re.findall(r"^\s*module\s+(\w+)", text, re.M)
        if modules != [path.stem]:
            raise ValueError(f"{path}: expected a single matching module, got {modules}")
        name = re.search(r"\b(?:\w+_)?phase_?\d+\w*", text, re.I)
        if name:
            raise ValueError(f"{path}: development identifier {name.group()}")
    print(f"PASS {len(sources)} modules with matching filenames")
    mirror(False)


def directed(build):
    build.mkdir(parents=True, exist_ok=True)
    sources = [path.relative_to(ROOT) for path in rtl_sources()]
    benches = {
        Path("tb/tb_axi_top/tb_video_format.sv"): [None],
        Path("tb/tb_frame_store/tb_frame_read_lanes.sv"): [None],
        Path("tb/tb_full_encoder/tb_source_reorder.sv"): [0, 1],
        Path("tb/tb_cabac/tb_phase6_entries.sv"): [0, 1],
    }
    for bench, modes in benches.items():
        for mode in modes:
            params = [] if mode is None else [f"-P{bench.stem}.EXTENDED={mode}"]
            name = bench.stem if mode is None else f"{bench.stem}_v{mode + 1}"
            exe = build / f"{name}.vvp"
            run(["iverilog", "-g2012", "-Irtl/common", "-Irtl/top", "-s", bench.stem,
                 *params, "-o", exe, *sources, bench])
            check(build / f"{name}.log", run(["vvp", exe]))
    with tempfile.TemporaryDirectory() as tmp:
        probe(Path(tmp))


def check_profile(folder, top, extended):
    # Reject a v1 run accidentally repeated in the v2 output directory.
    metadata = folder / "obj_dir" / f"V{top}__verFiles.dat"
    command = next((line for line in metadata.read_text(encoding="utf-8").splitlines()
                    if line.startswith("C ")), "")
    if not command or ("-DEXTENDED_PROFILE" in command.split()) != extended:
        raise ValueError(f"Wrong or missing compiled profile in {metadata}")


def compare(build):
    reports = []
    for profile in ("v1", "v2"):
        # Rehash every input, output, decoder and RTL reconstruction, even
        # when a previous invocation has already emitted a summary.
        folder = build / profile
        for location in (build / "legacy" / profile, folder / "phase7_1080p"):
            check_profile(location, "tb_b_frame_encoder", profile == "v2")
        check_profile(folder / "phase7_axi_res", "tb_runtime_resolution_axi", profile == "v2")
        reference(build / "legacy" / profile)
        expected = json.loads(REFERENCE.read_text(encoding="utf-8"))["streams"]
        streams = [run_stream(case, folder / "phase7_1080p", None, expected)
                   for case in STREAMS.values()]
        axi = run_axi(folder / "phase7_axi_res", SimpleNamespace(check_existing=True), expected)
        if len(streams) != 17 or len(axi) != 4:
            raise ValueError(f"Incomplete reset regression: {profile}")
        reports.append((streams, axi))
    if reports[0] != reports[1]:
        raise ValueError("v1 and v2 Main10 hashes differ")
    print("PASS v1/v2 Main10 parity, 19 legacy + 17 conformance + 4 AXI sequences")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/extended_gate")
    parser.add_argument("--compare", action="store_true", help="Check both sets of saved HM runs")
    args = parser.parse_args()
    check_design()
    if args.compare:
        compare(args.build_dir.resolve())
    else:
        directed(args.build_dir.resolve() / "directed")


if __name__ == "__main__":
    main()
