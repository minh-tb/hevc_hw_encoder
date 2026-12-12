"""Isolated bit-exact gate. Compile once per revision, drive the runtime QP port."""
from pathlib import Path
import argparse, array, hashlib, io, json, subprocess, tarfile
import run_verilator as v
from calc_psnr_ssim import evaluate_yuv_sequence
from calc_bd_rate import bd_rate, bd_psnr

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'build_verilator/phase5'
HM = next(p for p in [ROOT/'HM', Path('D:/UIT_Doc/hevc_hw_encoder/HM')] if p.is_dir())
BIN = HM/'bin/mgwmake/gcc-mingw-14.2/x86_64/release'
QPS = (22,27,32,37)
def sha(data):
    return hashlib.sha256(data).hexdigest()

def run(path, cmd, log, env=None):
    with (path/log).open('wb') as f:
        p = subprocess.run(cmd, cwd=path, env=env, stdout=f, stderr=f)
    if p.returncode:
        print((path/log).read_text(errors='replace')[-2000:])
        p.check_returncode()

def sources(ref):
    if ref == 'live':
        return ROOT
    src = BUILD/ref/'src'
    src.mkdir(parents=True,exist_ok=True)
    tar = subprocess.check_output(['git','archive',ref,'rtl','synth/synth_vivado.tcl',
                                    'tb/tb_full_encoder/tb_b_frame_encoder.v'],cwd=ROOT)
    with tarfile.open(fileobj=io.BytesIO(tar)) as files:
        files.extractall(src,filter='data')
    return src

def compile_sim(src,b,frames=3,defines=()):
    b.mkdir(parents=True,exist_ok=True)
    perl,veri,_,_,env = v.resolve_verilator_tools()
    rtl = v.parse_rtl_files_from_tcl(src/'synth/synth_vivado.tcl',src)
    tb = src/'tb/tb_full_encoder/tb_b_frame_encoder.v'
    # Old testbenches use compile-time QPs only. Drive the DUT's runtime CSR instead.
    s=tb.read_text(encoding='utf8').replace('.cfg_sei_hash_enable(TB_SEI_HASH_EN)', '.cfg_sei_hash_enable(TB_SEI_HASH_EN || $test$plusargs("HASH"))').replace('.cfg_base_qp(TB_BASE_QP)', '.cfg_base_qp(sim_qp)')
    s=s.replace('    // Instantiate Top-Level', '''    reg [5:0] sim_qp;
    initial if (!$value$plusargs("QP=%d",sim_qp)) sim_qp=TB_BASE_QP;
    // Instantiate Top-Level''')
    if b.name=='ablation':
        s=s.replace('    // Instantiate Top-Level', '''    initial if ($test$plusargs("NO64"))
        force uut.bup_cu64_best_cost = 32'hffffffff;
    always @(negedge clk) begin
        if ($test$plusargs("OLDPART")) begin
            if (uut.spu_cu_size_r==8) force uut.eff_inter_rect_en = 0;
            else release uut.eff_inter_rect_en;
            if (uut.spu_cu_size_r==16) begin
                force uut.spu_run_h_amp=0;
                force uut.spu_run_v_amp=0;
            end else begin
                release uut.spu_run_h_amp;
                release uut.spu_run_v_amp;
            end
        end
    end
    // Instantiate Top-Level''')
    (b/tb.name).write_text(s,encoding='utf8')
    run(b,[perl,veri.as_posix(),'--binary','--timing','--sv','--timescale','1ns/1ps',
        '-O3','--x-assign','0','--x-initial','0','--threads','1','-j','10',
        '--output-split','20000','--output-split-cfuncs','2000','-CFLAGS','-O2',
        '-CFLAGS','-march=native','-LDFLAGS','-Wl,--stack,16777216',*v.WARNING_FLAGS,
        '-I'+(src/'rtl/common').as_posix(),'-I'+(src/'rtl/top').as_posix(),
        '-DCFG_SAO_ENABLE',f'-DCFG_TOTAL_FRAMES={frames}',*['-D'+d for d in defines],
        '--top-module','tb_b_frame_encoder','--Mdir',(b/'obj_dir').as_posix(),
        *[s.as_posix() for s in rtl],tb.name],'compile.log',env)
    return v._find_sim_binary(b/'obj_dir','tb_b_frame_encoder'),env

def stage(b):
    planes=[]
    for c,count in zip('yuv',(16384,4096,4096)):
        name='foreman_'+c+'.hex'
        lines=(ROOT/name).read_text().split()[:count*3]
        (b/name).write_text('\n'.join(lines)+'\n')
        planes.append(array.array('H',(int(x,16) for x in lines)))
    yuv=b''.join(a[f*n:(f+1)*n].tobytes() for f in range(3)
                 for a,n in zip(planes,[16384,4096,4096]))
    assert yuv==(ROOT/'orig_foreman_128x128_10b.yuv').read_bytes()[:147456]
    (b/'input.yuv').write_bytes(yuv)
    return sha(yuv)

def measure(b,qp,exe,env,extra=()):
    b.mkdir(parents=True,exist_ok=True)
    digest=stage(b)
    for name in ('str_b_frame.bin','hw_recon.yuv','decoded.yuv','hm.bin','hm.yuv'):
        (b/name).unlink(missing_ok=True)
    if exe:
        run(b,[exe,f'+QP={qp}',*extra],'rtl.log',env)
        assert 'Encoding Finished Successfully' in (b/'rtl.log').read_text(errors='replace')
        bit,rec=b/'str_b_frame.bin',b/'hw_recon.yuv'
    else:
        bit,rec=b/'hm.bin',b/'hm.yuv'
        run(b,[BIN/'TAppEncoder.exe','-c',HM/'cfg/encoder_lowdelay_main10.cfg',
               '-i','input.yuv','-b',bit.name,'-o',rec.name,'-wdt','128','-hgt','128',
               '-f','3','-fr','30','-q',str(qp),'--InternalBitDepth=10',
               '--OutputBitDepth=10','--InputBitDepth=10'],'encoder.log')
    run(b,[BIN/'TAppDecoder.exe','-b',bit.name,'-o','decoded.yuv','-d','10'],'decoder.log')
    if '+HASH' in extra:
        assert (b/'decoder.log').read_text(errors='replace').count('(OK)')==3
    a=array.array('H',rec.read_bytes())
    h=array.array('H',(b/'decoded.yuv').read_bytes())
    assert len(a)==len(h)==73728 and bit.stat().st_size
    diff=max(abs(x-y) for x,y in zip(a,h))
    assert diff==0,(b,diff)
    psnr=evaluate_yuv_sequence(b/'input.yuv',rec,128,128,3,bit_depth=10)
    result=dict(qp=qp,bytes=bit.stat().st_size,bitrate_kbps=bit.stat().st_size*8/100,
        psnr_y=psnr['psnr_y_avg'],psnr_yuv=psnr['psnr_yuv_avg'],max_diff=diff,
        stream_sha256=sha(bit.read_bytes()),recon_sha256=sha(rec.read_bytes()))
    print(b.name,qp,result['bytes'],result['psnr_y'],'max_diff',diff,flush=True)
    return result

def metrics(hm,hw):
    r,q=([x[key] for x in hm] for key in ['bitrate_kbps','psnr_y'])
    a,b=([x[key] for x in hw] for key in ['bitrate_kbps','psnr_y'])
    return dict(bd_rate_pct=round(bd_rate(r,q,a,b),4),bd_psnr_db=round(bd_psnr(r,q,a,b),4))

if __name__=='__main__':
    ap=argparse.ArgumentParser()
    ap.add_argument('--baseline',action='store_true')
    ap.add_argument('--ablation',action='store_true')
    ap.add_argument('--name',default='live')
    ap.add_argument('--args',nargs='*',default=[])
    ns=ap.parse_args()
    BUILD.mkdir(parents=True,exist_ok=True)
    if ns.baseline:
        out=dict(input_sha256=stage(BUILD),frames=3,width=128,height=128,fps=30,
                 hm_config_sha256=sha((HM/'cfg/encoder_lowdelay_main10.cfg').read_bytes()))
        out['hm']=[measure(BUILD/f'hm{q}',q,None,None) for q in QPS]
        for ref in ('dd8e488','5832af8'):
            print('Building',ref,flush=True)
            exe,env=compile_sim(sources(ref),BUILD/ref)
            results=[measure(BUILD/ref/f'qp{q}',q,exe,env) for q in QPS]
            out[ref]=dict(sweep=results,**metrics(out['hm'],results))
            print(ref,metrics(out['hm'],results),flush=True)
            (BUILD/'baseline.json').write_text(json.dumps(out,indent=2)+'\n')
        if ns.ablation:
            b=BUILD/'ablation'
            exe,env=compile_sim(BUILD/'dd8e488'/'src',b)
            for name,args in [('no64',['+NO64']),('oldpart',['+OLDPART']),('both',['+NO64','+OLDPART'])]:
                rows=[measure(b/f'{name}{q}',q,exe,env,args) for q in QPS]
                out[name]=dict(sweep=rows,**metrics(out['hm'],rows))
            (BUILD/'baseline.json').write_text(json.dumps(out,indent=2)+'\n')
    else:
        b=BUILD/ns.name
        exe,env=compile_sim(ROOT,b)
        import concurrent.futures
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            legacy=pool.submit(measure,b/'legacy',22,exe,env)
            if ns.args:
                feature=pool.submit(measure,b/'feature',22,exe,env,ns.args)
                feature.result()
            r=legacy.result()
        golden=json.loads((ROOT/'docs/phase5_baseline.json').read_text())['dd8e488']['sweep'][0]
        assert r==golden,(r,golden)
