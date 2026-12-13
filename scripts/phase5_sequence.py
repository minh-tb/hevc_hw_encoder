"""Small-CTU integration gate including DPB recycling and long-term anchors."""
import argparse
from phase5_gate import ROOT, BUILD, BIN, run, compile_sim
from phase5_headers import check as check_headers

parser=argparse.ArgumentParser()
parser.add_argument('--name',default='sequence')
parser.add_argument('--frames',type=int,default=33)
parser.add_argument('--args',nargs='*',default=['+GOP=2','+P5=7'])
opt=parser.parse_args()
b=BUILD/opt.name
exe,env=compile_sim(ROOT,b,opt.frames,['DEFAULT_FRAME_WIDTH=64','DEFAULT_FRAME_HEIGHT=64','CFG_RT_FAST_MODE'])
for plane,n in zip('yuv',[64,32,32]):
    # Slow ramp plus changing DC to exercise reordering even at zero displacement.
    with (b/f'foreman_{plane}.hex').open('w') as f:
        for poc in range(opt.frames):
            for y in range(n):
                for x in range(n):
                    v=(180+3*x+2*y if plane=='y' else 440+x-y) + (poc*7)%80
                    f.write(f'{v:03x}\n')
for name in ('str_b_frame.bin','hw_recon.yuv','decoded.yuv'):
    (b/name).unlink(missing_ok=True)
run(b,[exe,'+QP=22','+HASH',*opt.args],'rtl.log',env)
assert 'Encoding Finished Successfully' in (b/'rtl.log').read_text(errors='replace')
run(b,[BIN/'TAppDecoder.exe','-b','str_b_frame.bin','-o','decoded.yuv','-d','10'],'decoder.log')
assert (b/'decoder.log').read_text(errors='replace').count('(OK)')==opt.frames
a=(b/'hw_recon.yuv').read_bytes()
assert len(a)==opt.frames*12288 and a==(b/'decoded.yuv').read_bytes()
if {'+P5=5f','+GOP=2','+ZERO_L1'} <= set(opt.args) and (opt.frames-1)%16==0:
    headers=check_headers(b/'str_b_frame.bin',opt.frames,22,ramp=True)
    if opt.frames==257:
        assert headers['wraps']==[dict(poc=256,anchor=224,msb_present=1,cycle=1)]
    print(headers)
print(opt.frames,'frames max_diff 0, all HM hashes verified')
