"""Common directed-test compiler and simulator checks."""
import re
import subprocess

from rtl_sources import ROOT, rtl_sources


def run(command, cwd=ROOT):
    p = subprocess.run(command, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, errors='replace')
    if p.returncode:
        raise RuntimeError(f"{command[0]} exited with {p.returncode}\n{p.stdout[-2000:]}")
    return p.stdout


def check(log, out):
    log.write_text(out, encoding="utf8")
    matches = [line for line in out.splitlines() if re.search(r"\bPASS(?:ED)?\b", line)]
    if not matches or re.search(r"\b(?:FAIL(?:ED|URE)?\b|FATAL:|ERROR:)", out, re.IGNORECASE):
        raise RuntimeError(f"{log}: missing PASS or simulator failure\n{out[-1000:]}")
    print(log.stem, matches[-1])


def run_units(tests, build):
    build.mkdir(parents=True, exist_ok=True)
    sources = [p.relative_to(ROOT) for p in rtl_sources()]
    for name, bench in tests.items():
        exe = build / f"{name}.vvp"
        run(["iverilog", "-g2012", "-Irtl/common", "-Irtl/top", "-s", bench.stem,
             "-o", exe, *sources, bench])
        check(build / f"{name}.log", run(["vvp", exe]))
    print(f"PASS {len(tests)} directed tests in {build}")
