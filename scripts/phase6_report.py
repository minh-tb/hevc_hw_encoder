"""Summarize the actual bitstreams, reconstructions and OOC snapshots for Phase 6."""
from argparse import ArgumentParser
from hashlib import sha256
from pathlib import Path
import json
import os
import re
from phase5_gate import ROOT
from phase6_headers import check_entries, check_segments

def stream(directory, width, height, frames, layout, framed, exact, legacy=None):
    raw = (directory/'input.yuv').read_bytes()
    bitstream = (directory/'str_b_frame.bin').read_bytes()
    hw = (directory/'hw_recon.yuv').read_bytes()
    hm = (directory/'decoded.yuv').read_bytes()
    assert len(raw) == len(hw) == len(hm) == width*height*frames*3
    assert hm == hw and (not exact or hw == raw)
    rtl = (directory/'rtl.log').read_text(errors='replace')
    dec = (directory/'decoder.log').read_text(errors='replace')
    assert 'Encoding Finished Successfully' in rtl and '(***ERROR***)' not in dec
    if legacy is None:
        assert dec.count('(OK)') == frames
    else:
        # The four disabled-feature fixtures predate picture hash SEI.
        assert len(re.findall(r'(?m)^POC\s+\d+\s+TId:',dec)) == frames
        assert sha256(raw).hexdigest() == legacy['input_sha256']
        assert sha256(bitstream).hexdigest() == legacy['stream_sha256']
        assert sha256(hw).hexdigest() == legacy['recon_sha256']
    check_segments(bitstream,frames,width,height,layout)
    if framed:
        check_entries(bitstream,rtl,dec)
    return dict(dimensions=[width,height],frames=frames,bytes=len(bitstream),
                max_diff=0, source_exact=raw==hw, stream_sha256=sha256(bitstream).hexdigest(),
                reconstruction_sha256=sha256(hw).hexdigest(), source_sha256=sha256(raw).hexdigest())

def utilization(folder):
    timing = (folder/'timing_summary_synth.rpt').read_text(errors='replace')
    hier = (folder/'utilization_hierarchical.rpt').read_text(errors='replace')
    flat = (folder/'utilization_synth.rpt').read_text(errors='replace')
    methodology = (folder/'methodology_synth.rpt').read_text(errors='replace')
    warnings = {rule:int(count) for rule,count in re.findall(
        r'(?m)^\|\s*(\S+)\s*\|\s*Warning\s*\|[^|]+\|\s*(\d+)\s*\|',methodology)}
    device = folder.name.split('-', 2)[2]
    for report in (hier, flat, timing):
        assert re.search(r'\| Design\s+: hevc_encoder_axi_top\s*\n', report), 'unexpected top'
        assert re.search(r'\| Device\s+: '+re.escape(device.rsplit('-', 2)[0]), report), 'wrong device'
    lut_row = next(line for line in flat.splitlines() if re.match(r'\| CLB LUTs\*?\s*\|',line))
    used, capacity = (int(lut_row.split('|')[i]) for i in (2, 5))
    data, path = {}, []
    for line in hier.splitlines():
        parts = [s.strip() for s in line.strip().strip('|').split('|')]
        if len(parts)!=11 or not parts[2].isdigit():
            continue
        instance,module,luts,logic,lutram,srl,ff,b36,b18,uram,dsp = parts
        level = (line.index(instance)-2)//2
        path[level:]=[instance]
        if instance=='hevc_encoder_axi_top' or int(luts)>=1000 or int(b36)+int(b18)>0:
            data['/'.join(path)]=dict(module=module,LUT=int(luts),FF=int(ff),BRAM=int(b36)+int(b18)/2,DSP=int(dsp))
    assert data.get('hevc_encoder_axi_top',{}).get('LUT') == used, 'LUT reports disagree'
    wns,tns,failed,total = re.search(r'WNS\(ns\).*TNS Failing Endpoints.*\n[ -]+\n\s*(-?\d+\.\d+)\s+(-?\d+\.\d+)\s+(\d+)\s+(\d+)',timing).groups()
    clock = float(re.search(r'(?m)^\s*clk\s+\{[^}]+\}\s+(\d+\.\d+)',timing)[1])
    assert 0<clock<=6.667 and int(total)>0 and 'checking unconstrained_internal_endpoints (0)' in timing
    return dict(lut_capacity=capacity,lut_headroom=capacity-used,
                clock_ns=clock,WNS_ns=float(wns),TNS_ns=float(tns),failing=int(failed),
                total=int(total),methodology_warnings=warnings,hierarchy=data)


def verify_build(folder, size):
    run = (folder/'run.log').read_text(errors='replace')
    if 'A license feature for Synthesis was found but is expired' in run:
        raise ValueError('Vivado synthesis license expired')
    if '[Common 17-345]' in run or '[Device 21-9575]' in run:
        raise ValueError('Vivado license does not cover target')
    log = (folder/'console.log').read_bytes()
    log = log.decode('utf-16' if log.startswith(b'\xff\xfe') else 'utf-8', errors='replace')
    assert 'Vivado Synthesis Flow Completed Successfully!' in log, 'incomplete synthesis'
    assert 'synth_design -top hevc_encoder_axi_top -part '+folder.name.split('-',2)[2]+' -mode out_of_context' in log
    assert 'ERROR:' not in log and 'multi-driven net' not in log
    dims = [int(re.search(r'Parameter FRAME_'+key+r' bound to:\s*(\d+)', log)[1])
            for key in ('WIDTH','HEIGHT')]
    assert dims == list(map(int, size.split('x'))), (folder, dims)
    for p in (ROOT/'rtl').rglob('*'):
        if p.suffix in ('.v','.vh'):
            assert p.read_bytes()==(folder/p.relative_to(ROOT)).read_bytes(),p
    assert (ROOT/'synth/hevc_encoder_top.xdc').read_bytes()==(folder/'synth/hevc_encoder_top.xdc').read_bytes()

def main():
    parser=ArgumentParser()
    parser.add_argument('--build',type=Path,default=Path(os.environ.get('PHASE6_BUILD',ROOT/'build_verilator/phase6')))
    parser.add_argument('--output',type=Path,default=ROOT/'docs/phase6_integration.json')
    opts=parser.parse_args()
    records={}
    baseline=json.loads((ROOT/'docs/phase5_integration.json').read_text())
    for row in baseline['results']['legacy']['sweep']:
        name='legacy'+str(row['qp'])
        records[name]=stream(opts.build/'gate6g'/name,128,128,3,0,False,False,
                             dict(row,input_sha256=baseline['input_sha256']))
    for name,layout,framed,exact in [
        ('exact',0,False,True),('adaptive',0,False,False),('independent',1,False,False),
        ('dependent',256,False,False),('exact_dep',256,False,True),
        ('wpp',0,True,False),('wpp_dep',256,True,False)]:
        records[name]=stream(opts.build/'gate6g'/name,128,128,3,layout,framed,exact)
    for name,w,h,n,layout,exact in [
        ('tiles',512,256,3,0x01010001,False),('grid',512,256,1,0x01010000,False),
        ('uneven',576,192,1,0x01010102,True),('wavefront',192,192,3,0,True),
        ('combined',192,192,3,0x102,True),('one_column',64,192,1,0,False)]:
        records[name]=stream(opts.build/('final_'+name),w,h,n,layout,True,exact)
    ooc={}
    failures=[]
    for size in ('128x128','512x256'):
        for device in ('xczu7ev-ffvc1156-2-e','xczu19eg-ffvb1517-2-e'):
            folder=opts.build/f'6g-{size}-{device}'
            try:
                verify_build(folder, size)
                row=utilization(folder)
            except (OSError,AssertionError,TypeError,AttributeError,ValueError,StopIteration) as exc:
                failures.append(f'{folder.name} missing or inconsistent evidence ({exc})')
                break
            ooc[folder.name]=row
            if row['lut_headroom']>=0:
                break
        else:
            failures.append(f'{size} exceeds both device LUT capacities')
    for name, row in ooc.items():
        if row['failing'] or row['WNS_ns']<0 or row['TNS_ns']<0:
            failures.append(f'{name} failed setup')
    report=dict(streams=records,synthesis=ooc,failures=failures)
    opts.output.write_text(json.dumps(report,indent=2)+'\n',encoding='utf8')
    if failures:
        raise SystemExit('\n'.join(failures))
    print(f'PASS {len(records)} streams and {len(ooc)} synthesis reports')

if __name__=='__main__':
    main()
