"""Validate a 1080p full-wrapper Vivado OOC snapshot and summarize resource use."""
import argparse
import json
from pathlib import Path
import re

from check_phase5_timing import check as check_setup
from rtl_sources import ROOT, rtl_inventory


def metric(text, name):
    row = re.search(r"(?m)^\|\s*" + re.escape(name) + r"\*?\s*\|(.+)$", text)
    if not row:
        raise ValueError(f"Missing utilization data for {name}")
    fields = row[1].split("|")
    return float(fields[0]), int(fields[3])


def check(snapshot, reference=False, *, extended=False):
    top = "hevc_encoder_v2_axi_top" if extended else "hevc_encoder_axi_top"
    reports = snapshot / "synth/vivado_output"
    raw = (snapshot / "console.txt").read_bytes()
    log = raw.decode("utf-16" if raw.startswith(b"\xff\xfe") else "utf-8-sig", errors="replace")
    command = f"synth_design -top {top} -part xczu7ev-ffvc1156-2-e -mode out_of_context"
    if command not in log or "Vivado Synthesis Flow Completed Successfully!" not in log:
        raise ValueError("Incomplete or incorrect wrapper OOC run")
    if re.search(r"(?mi)^\s*(?:ERROR|CRITICAL WARNING):|multi-driven net|\[Device 21-9575\]", log):
        raise ValueError("Synthesis error, critical warning, multiple drivers or license rejection")
    if re.search(r"\[Synth (?:8-11241|8-3848)\]", log):
        raise ValueError("Undeclared or undriven synthesis net")
    for key, expected in (("WIDTH", 1920), ("HEIGHT", 1080)):
        value = re.search(rf"Parameter FRAME_{key} bound to:\s*(\d+)", log)
        if not value or int(value[1]) != expected:
            raise ValueError(f"Unexpected FRAME_{key}")
    if not reference:
        for path in [*rtl_inventory(), ROOT / "rtl/rtl_filelist.f", ROOT / "synth/hevc_encoder_top.xdc",
                     ROOT / "synth/synth_vivado.tcl", ROOT / "synth/rtl_sources.tcl"]:
            if path.read_bytes() != (snapshot / path.relative_to(ROOT)).read_bytes():
                raise ValueError(f"Out-of-date snapshot of {path}")
    flat = (reports / "utilization_synth.rpt").read_text(errors="replace")
    hier = (reports / "utilization_hierarchical.rpt").read_text(errors="replace")
    timing_path = reports / "timing_summary_synth.rpt"
    timing = timing_path.read_text(errors="replace")
    for report in (flat, hier, timing):
        if not re.search(rf"\| Design\s+: {top}\s*\n", report) or "xczu7ev-ffvc1156" not in report:
            raise ValueError("Report for unexpected device or top")
    resources = {}
    for name in ("CLB LUTs", "CLB Registers", "Register as Latch", "Block RAM Tile", "URAM", "DSPs"):
        used, capacity = metric(flat, name)
        resources[name] = {"used": used, "capacity": capacity, "free": capacity - used}
    print(json.dumps(resources, indent=2))
    for row in hier.splitlines():
        cells = [field.strip() for field in row.strip().strip("|").split("|")]
        if len(cells) == 11 and cells[9].isdigit() and (int(cells[9]) or "cabac_record_buffer" in cells[1]):
            print(f"{cells[0]} {cells[1]} BRAM36={cells[7]} BRAM18={cells[8]} URAM={cells[9]}")
    if resources["Register as Latch"]["used"]:
        raise ValueError("Latch inferred")
    if any(value["free"] < 0 for value in resources.values()):
        if not extended:
            raise ValueError("Main10 device capacity exceeded")
        print("v2 exceeds the target device capacity")
    check_setup(timing_path, extended=extended, characterize=reference and extended)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("--reference", action="store_true", help="Check historical reports without enforcing current RTL or v2 timing")
    parser.add_argument("--extended", action="store_true", help="Check the v2 wrapper at 150 MHz")
    args = parser.parse_args()
    check(args.snapshot, args.reference, extended=args.extended)
