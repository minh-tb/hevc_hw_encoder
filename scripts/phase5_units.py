"""Directed tests for Phase 5. Use --xsim after building the Tier 2 UVM library."""
from argparse import ArgumentParser
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT/'build_verilator/phase5/units'
TESTS = {
    'deblock/tb_phase5_motion_store': ['top/decoder_inloop_filters'],
    'deblock/tb_bs_bipred_offsets': ['inloop_filters/boundary_strength', 'inloop_filters/db_filter_luma',
                                     'inloop_filters/db_filter_chroma'],
    'mvp_predictor/tb_phase5_temporal': ['inter/mvp_predictor'],
    'mvp_predictor/tb_phase5_pipeline': ['inter/mvp_predictor'],
    'mvp_predictor/tb_phase5_rotation': ['inter/mvp_predictor'],
    'gop_controller/tb_phase5_wrap': ['top/gop_controller', 'top/slice_controller',
                                      'entropy/param_set_writer', 'entropy/rbsp_bit_packer'],
    'full_encoder/tb_phase5_weight': ['inter/sad_4x4'],
    'quant/tb_phase5_quant_stalls': ['quant/fwd_quant', 'quant/inv_quant'],
    'full_encoder/tb_phase5_scaling': ['quant/fwd_quant', 'quant/inv_quant'],
}


def run(command, cwd=ROOT):
    p = subprocess.run(command, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, errors='replace')
    if p.returncode:
        raise RuntimeError(p.stdout[-2000:])
    return p.stdout


def check(name, out):
    (BUILD/(name+'.log')).write_text(out, encoding='utf8')
    matches = [line for line in out.splitlines() if 'PASS' in line]
    if not matches or any(token in out for token in ['FAIL', 'FATAL:', 'ERROR:']):
        raise AssertionError((name, out[-1000:]))
    print(name, matches[-1])


def upload_test():
    work = ROOT/'uvm/uvm_axi_top/build_xsim'
    source = ROOT/'tb/tb_axi_top/tb_phase5_upload.sv'
    run([shutil.which('xvlog.bat'), '-sv', source, '-log', 'upload_compile.log'], work)
    run([shutil.which('xelab.bat'), '-L', 'uvm', '-timescale', '1ns/1ps',
         'tb_phase5_upload', '-s', 'upload_sim', '-log', 'upload_elab.log'], work)
    check('tb_phase5_upload', run([shutil.which('xsim.bat'), 'upload_sim', '-runall',
                                  '-log', 'upload_run.log'], work))


if __name__ == '__main__':
    parser = ArgumentParser()
    parser.add_argument('--xsim', action='store_true')
    args = parser.parse_args()
    BUILD.mkdir(parents=True, exist_ok=True)
    for test, modules in TESTS.items():
        name = test.split('/')[-1]
        vvp = BUILD/(name+'.vvp')
        run(['iverilog', '-g2012', '-Irtl/common', '-s', name, '-o', vvp,
             *[f'rtl/{m}.v' for m in modules], f'tb/tb_{test}.sv'])
        check(name, run(['vvp', vvp]))
    if args.xsim:
        upload_test()
