"""Phase 6 tests, reference checks, and optional IP mirror update."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT/'build_verilator/phase6'
IP = ROOT/'ip_repo/hevc_encoder_v1_0/src'


def mirror(write):
    files = [p for p in (ROOT/'rtl').rglob('*') if p.suffix in ('.v', '.vh')]
    names = {p.name for p in files}
    if len(files) != len(names):
        raise ValueError("Ambiguous flattened IP filename")
    extra = {p.name for p in IP.glob('*') if p.suffix in ('.v', '.vh')} - names
    if extra:
        raise ValueError(f"Stale IP: {extra}")
    for p in files:
        dst = IP/p.name
        data = p.read_bytes()
        if write and (not dst.exists() or dst.read_bytes() != data):
            dst.write_bytes(data)
            print("Synced", p.name)
        if sha256(data).digest() != sha256(dst.read_bytes()).digest():
            raise ValueError(f"SHA-256 mismatch: {p}")
    print(f"PASS {len(files)} RTL/header SHA-256 pairs")


def units():
    BUILD.mkdir(exist_ok=True, parents=True)
    for case in ('records', 'dense', 'restart', 'rice', 'pcm', 'padding', 'entries', 'leaf', 'tiles', 'budget', 'ram'):
        top = 'tb_phase6_'+case
        exe = BUILD/(case+'.vvp')
        subprocess.run(['iverilog', '-g2012', '-Irtl/common', '-s', top, '-o', exe,
                        *sorted((ROOT/'rtl/entropy').glob('*.v')), 'rtl/input_output/nal_writer.v',
                        'rtl/top/hevc_encoder_top.v', 'rtl/top/decoder_inloop_filters.v',
                        f'tb/tb_cabac/{top}.sv'], cwd=ROOT, check=True)
        out = subprocess.check_output(['vvp', exe], cwd=ROOT, text=True, errors='replace')
        (BUILD/(case+'.log')).write_text(out, encoding='utf8')
        if 'PASS' not in out or 'ERROR:' in out or 'FATAL:' in out:
            raise RuntimeError(out[-500:])
        print(next(line for line in out.splitlines() if 'PASS' in line))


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
