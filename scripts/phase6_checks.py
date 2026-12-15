"""Phase 6 tests, reference checks, and optional IP mirror update."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import os

from rtl_sources import ROOT, rtl_inventory
from unit_runner import run_units
from stream_checks import check_hm_version

BUILD = Path(os.environ.get("PHASE6_BUILD", ROOT / "build_verilator/phase6"))


def mirror(write):
    files = rtl_inventory()
    for version in (1, 2):
        check_sources(files, ROOT / f"ip_repo/hevc_encoder_v{version}_0/src", write)


def check_sources(files, directory, write):
    names = {p.name for p in files}
    extra = {p.name for p in directory.glob('*') if p.suffix in ('.v', '.vh')} - names
    if extra:
        raise ValueError(f"Stale IP: {extra}")
    for p in files:
        dst = directory / p.name
        data = p.read_bytes()
        if write and (not dst.exists() or dst.read_bytes() != data):
            dst.write_bytes(data)
            print("Synced", p.name)
        if sha256(data).digest() != sha256(dst.read_bytes()).digest():
            raise ValueError(f"SHA-256 mismatch: {p}")
    print(f"PASS {len(files)} RTL/header SHA-256 pairs in {directory.parent.name}")


def units():
    directory = Path("tb/tb_cabac")
    cases = ("records", "dense", "restart", "rice", "pcm", "padding", "entries", "tiles", "budget", "ram")
    tests = {case: directory / f"tb_phase6_{case}.sv" for case in cases}
    tests["leaf"] = directory / "tb_cu_bypass_pcm_policy.sv"
    run_units(tests, BUILD)


def reference(name):
    ref = json.loads((ROOT/'docs/phase5_integration.json').read_text())
    folder = ROOT/'build_verilator/phase5'/name
    actual = json.loads((folder/'results.json').read_text())
    if ref != actual:
        raise ValueError(f"Results changed in {folder}")
    count = 0
    for group, result in ref['results'].items():
        for row in result['sweep']:
            work = folder/(group+str(row['qp']))
            check_hm_version(work)
            for f, key in [('input.yuv','input_sha256'), ('hw_recon.yuv','recon_sha256'),
                           ('decoded.yuv','recon_sha256'), ('str_b_frame.bin','stream_sha256')]:
                if sha256((work/f).read_bytes()).hexdigest() != (ref if key=='input_sha256' else row)[key]:
                    raise ValueError(f"SHA-256 mismatch: {work/f}")
            count += 1
    print(f'PASS {name} {count} input/stream/RTL/HM comparisons')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--sync', action='store_true', help='Update the IP mirror before checking')
    parser.add_argument('--units', action='store_true')
    parser.add_argument('--reference', nargs='+', default=[])
    args = parser.parse_args()
    if args.units:
        units()
    for run in args.reference:
        reference(run)
    mirror(args.sync)
