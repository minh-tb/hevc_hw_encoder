"""Check a live Phase 6 build against the four QPs and the original Foreman YUV."""
from concurrent.futures import ThreadPoolExecutor
import argparse
import json
import os
from pathlib import Path

from phase6_headers import check_segments, check_entries
from phase5_gate import ROOT, QPS, compile_sim, measure, sha

parser = argparse.ArgumentParser()
parser.add_argument('--name',required=True)
parser.add_argument('--jobs',type=int,default=3)
opt = parser.parse_args()
folder = Path(os.environ.get('PHASE6_BUILD',ROOT/'build_verilator/phase6'))/opt.name
exe,env = compile_sim(ROOT,folder)
ref = json.loads((ROOT/'docs/phase5_integration.json').read_text())

def check(case):
    name,qp,args = case
    b = folder/name
    row = measure(b,qp,exe,env,args.split())
    assert sha((b/'input.yuv').read_bytes()) == ref['input_sha256']
    if name.startswith('legacy'):
        assert row == ref['results']['legacy']['sweep'][QPS.index(qp)]
    if name.startswith('exact'):
        assert (b/'input.yuv').read_bytes() == (b/'hw_recon.yuv').read_bytes()
    if '+LAYOUT=' in args:
        layout = int(args.split('+LAYOUT=')[1].split()[0], 16)
        check_segments((b/'str_b_frame.bin').read_bytes(), 3, 128, 128, layout)
    if name.startswith('wpp'):
        check_entries((b/'str_b_frame.bin').read_bytes(), (b/'rtl.log').read_text(errors='replace'),
                      (b/'decoder.log').read_text(errors='replace'))
    return name

cases = [('exact',22,'+P6=2 +HASH +STALL_DPB'), ('adaptive',27,'+P6=5 +HASH')]
cases += [('independent',27,'+LAYOUT=1 +HASH +STALL_DPB'),
          ('dependent',32,'+LAYOUT=100 +P5=5f +GOP=2 +HASH +STALL_DPB'),
          ('exact_dep',22,'+LAYOUT=100 +P6=2 +HASH')]
cases += [('wpp',22,'+P6=8 +LAYOUT=0 +HASH +STALL_DPB +STALL_OUT'),
          ('wpp_dep',27,'+P6=8 +LAYOUT=100 +HASH +P5=5f +GOP=2 +STALL_DPB +STALL_OUT')]
cases += [(f'legacy{qp}',qp,'') for qp in QPS]
with ThreadPoolExecutor(opt.jobs) as pool:
    print('PASS',list(pool.map(check,cases)))
