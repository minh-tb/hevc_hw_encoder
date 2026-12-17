"""Check the top-level setup constraint and endpoint counts in a Vivado timing summary."""
from pathlib import Path
import argparse
import re


def check(report):
    text = report.read_text(errors="replace")
    clock = re.search(r"(?m)^\s*clk\s+\{[^}]+\}\s+(\d+\.\d+)", text)
    setup = re.search(r"WNS\(ns\).*TNS Failing Endpoints.*\n[ -]+\n\s*(-?\d+\.\d+)\s+(-?\d+\.\d+)\s+(\d+)\s+(\d+)", text)
    if not clock or not setup or "hevc_encoder_axi_top" not in text:
        raise SystemExit("Missing top, clock or setup summary")
    period = float(clock[1])
    wns, tns = map(float, setup.group(1, 2))
    failing, total = map(int, setup.group(3, 4))
    print(f"Clock {period} ns, WNS {wns:.3f} ns, TNS {tns:.3f} ns, {failing}/{total} failing endpoints")
    if period > 6.667 or not total or wns < 0 or tns < 0 or failing:
        raise SystemExit("FAIL 150 MHz OOC setup")
    if not re.search(r"checking unconstrained_internal_endpoints \(0\)", text):
        raise SystemExit("Internal endpoint coverage is incomplete")
    print("PASS 150 MHz OOC setup")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("report", type=Path)
    check(parser.parse_args().report)
