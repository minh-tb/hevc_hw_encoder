"""Compile a small Main10 fixture, check the actual AXI DPB dump against HM and source."""
import argparse
import os
from pathlib import Path
from array import array
from phase6_headers import check_segments,check_entries
from phase5_gate import ROOT, BIN, run, compile_sim

parser = argparse.ArgumentParser()
parser.add_argument('--name', default='exact')
parser.add_argument('--frames', type=int, default=3)
parser.add_argument('--width', type=int, default=64)
parser.add_argument('--height', type=int, default=64)
parser.add_argument('--mode', type=int, default=2)
parser.add_argument('--layout', default='0')
parser.add_argument('--qp', type=int, default=22)
parser.add_argument('--fast', action='store_true')
parser.add_argument('--pattern', choices=['ramp','edges','noise','zero','split'], default='ramp')
parser.add_argument('--args', nargs='*', default=[])
parser.add_argument('--mixed', action='store_true')
opt = parser.parse_args()
b = Path(os.environ.get('PHASE6_BUILD', ROOT/'build_verilator/phase6'))/opt.name
w,h = opt.width,opt.height
defines = [f'DEFAULT_FRAME_WIDTH={w}',f'DEFAULT_FRAME_HEIGHT={h}']
if opt.mixed:
    assert opt.mode==1
    defines.extend(['TEST_MIXED_TQ','CFG_AQ_EN=1'])
if opt.fast:
    defines.append('CFG_RT_FAST_MODE')
exe,env = compile_sim(ROOT,b,opt.frames,defines)
source = array('H')
import random
rng = random.Random(61)
planes = [[],[],[]]
for poc in range(opt.frames):
    for c,s in enumerate([1,2,2]):
        for y in range(h//s):
            for x in range(w//s):
                v = (180+3*x+2*y if c==0 else 440+x-y+c*19) + (poc*7)%80
                if opt.pattern=='edges':
                    v = 1023*((x//8+y//8+poc+c)%2)
                if opt.pattern=='noise' or (opt.pattern=='split' and (x*s < w//2)):
                    v = rng.randrange(1024)
                if opt.pattern=='zero':
                    v = 0
                planes[c].append(v&1023)
                source.append(v&1023)
for plane,values in zip('yuv',planes):
    (b/f'foreman_{plane}.hex').write_text(''.join(f'{v:03x}\n' for v in values))
(b/'input.yuv').write_bytes(source.tobytes())
for name in ('str_b_frame.bin','hw_recon.yuv','decoded.yuv'):
    (b/name).unlink(missing_ok=True)
run(b,[exe,f'+QP={opt.qp}','+HASH',f'+P6={opt.mode:x}',f'+LAYOUT={opt.layout}',*opt.args],'rtl.log',env)
log = (b/'rtl.log').read_text(errors='replace')
assert 'Encoding Finished Successfully' in log
pcm_count=log.count('P6_CU pcm=1')
bypass_count=log.count('P6_CU pcm=0 bypass=1')
normal_count=log.count('P6_CU pcm=0 bypass=0')
print('PCM, bypass, ordinary',pcm_count,bypass_count,normal_count)
if opt.pattern=='split' and opt.mode&3==2:
    assert pcm_count and bypass_count
check_segments((b/'str_b_frame.bin').read_bytes(),opt.frames,w,h,int(opt.layout,16))
run(b,[BIN/'TAppDecoder.exe','-b','str_b_frame.bin','-o','decoded.yuv','-d','10'],'decoder.log')
if opt.mode&8 or int(opt.layout,16)>>16:
    check_entries((b/'str_b_frame.bin').read_bytes(),log,(b/'decoder.log').read_text(errors='replace'))
rtl = array('H',(b/'hw_recon.yuv').read_bytes())
hm = array('H',(b/'decoded.yuv').read_bytes())
assert len(rtl)==len(hm)==len(source), (len(rtl),len(hm),len(source))
for name,reference in [('HM',hm),('source',source)]:
    diff = max(abs(x-y) for x,y in zip(rtl,reference))
    print(name,'max_diff',diff,'samples',len(rtl))
    if name=='HM' or opt.mode&3==2:
        assert not diff, next((i,x,y) for i,(x,y) in enumerate(zip(rtl,reference)) if x!=y)
if opt.mixed:
    at = hits = lossy = 0
    for poc in range(opt.frames):
        for s in (1,2,2):
            for y in range(h//s):
                for x in range(w//s):
                    if ((x*s//32)^(y*s//32)^poc)&1:
                        assert source[at]==rtl[at],(poc,x,y,s,source[at],rtl[at])
                        hits+=1
                    elif source[at]!=rtl[at]:
                        lossy+=1
                    at+=1
    assert hits and lossy
    print('Exact samples',hits,'lossy differences',lossy)
assert (b/'decoder.log').read_text(errors='replace').count('(OK)')==opt.frames
print('PASS',opt.name,(b/'str_b_frame.bin').stat().st_size,'bytes')
