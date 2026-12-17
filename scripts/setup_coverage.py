"""Reconcile every failing endpoint with Vivado's setup summary and enforce 150 MHz."""
import argparse
from collections import defaultdict
import csv
from decimal import Decimal
import math
from pathlib import Path
import re

from check_phase5_timing import check


def validate_endpoints(rows, wns, tns, count, *, characterize=False):
    endpoints = set()
    slacks = []
    for slack, source, destination in rows:
        slack = float(slack)
        if (not source or not destination or destination in endpoints
                or not math.isfinite(slack) or slack >= 0):
            raise ValueError(f"Invalid or duplicate negative endpoint {destination}")
        endpoints.add(destination)
        slacks.append(slack)
    if len(slacks) != count:
        raise ValueError(f"Expected {count} failing endpoints, got {len(slacks)}")
    # Summary and individual paths may each be rounded to the nearest ps.
    if (abs(math.fsum(slacks) - tns) > 0.000501 * (1 + count)
            or (count and abs(min(slacks) - wns) > 0.001)):
        raise ValueError("Endpoint slack disagrees with WNS or TNS")
    if not characterize and (wns < 0 or tns != 0 or count):
        raise ValueError("150 MHz setup closure failed")


def register_fmax(text):
    slack = re.search(r"Slack\s+\((?:MET|VIOLATED)\)\s*:\s*(-?[\d.]+)ns", text)
    cycle = re.search(r"Requirement:\s+([\d.]+)ns\s+\(clk rise@([\d.]+)ns - clk rise@([\d.]+)ns\)", text)
    if text.count("rising edge-triggered cell") != 2 or text.count("clocked by clk ") != 2:
        raise ValueError("Expected a clk register-to-register path")
    if not cycle or not slack:
        raise ValueError("Missing register path or clock requirement")
    period, stop, start = map(Decimal, cycle.groups())
    if period != Decimal("6.667") or stop - start != period or period <= Decimal(slack[1]):
        raise ValueError("Expected a one-cycle 150 MHz register path")
    return 1000 / float(period - Decimal(slack[1]))


def coverage(folder, *, extended=False, characterize=False):
    summary = folder / "setup_summary.rpt"
    wns, tns, count = check(summary, extended=extended, characterize=characterize)
    with (folder / "setup_endpoints.tsv").open(newline="") as file:
        reader = csv.reader(file, delimiter="\t")
        if next(reader) != ["slack_ns", "source", "destination"]:
            raise ValueError("Unexpected Vivado endpoint table")
        rows = list(reader)
    validate_endpoints(rows, wns, tns, count, characterize=characterize)
    groups = defaultdict(list)
    for slack, source, destination in rows:
        groups["/".join(destination.split("/")[:4])].append((float(slack), source))
    for hierarchy, paths in sorted(groups.items(), key=lambda x: min(x[1])):
        slack, source = min(paths)
        print(f"{len(paths):5d} WNS={slack:.3f} ns {hierarchy} from {source}")
    fmax = register_fmax((folder / "register_path.rpt").read_text(errors="replace"))
    print(f"Reconciled {count} endpoints, register path OOC estimate {fmax:.3f} MHz")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--extended", action="store_true")
    parser.add_argument("--characterize", action="store_true", help="Allow a failing reference snapshot")
    options = parser.parse_args()
    coverage(options.folder, extended=options.extended, characterize=options.characterize)
