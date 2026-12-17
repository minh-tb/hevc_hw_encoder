"""Check a live Phase 6 build against the four QPs and the original Foreman YUV."""
from concurrent.futures import ThreadPoolExecutor
import argparse
import json
import os
from pathlib import Path

from phase5_gate import ROOT, QPS, compile_sim, measure
from stream_cases import FOREMAN
from stream_checks import check_stream, require


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--name", required=True)
    parser.add_argument("--jobs", type=int, default=3)
    opts = parser.parse_args()
    folder = Path(os.environ.get("PHASE6_BUILD", ROOT / "build_verilator/phase6")) / opts.name
    exe, env = compile_sim(ROOT, folder)
    ref = json.loads((ROOT / "docs/phase5_integration.json").read_text())

    def check(case):
        directory = folder / case.name
        row = measure(directory, case.qp, exe, env, case.plusargs())
        evidence = check_stream(directory, case)
        require(evidence["source_sha256"] == ref["input_sha256"], f"{case.name}: input changed")
        if not case.picture_hash:
            expected = ref["results"]["legacy"]["sweep"][QPS.index(case.qp)]
            require(row == expected, f"{case.name}: legacy results changed")
        return case.name

    with ThreadPoolExecutor(opts.jobs) as pool:
        print("PASS", list(pool.map(check, FOREMAN)))


if __name__ == "__main__":
    main()
