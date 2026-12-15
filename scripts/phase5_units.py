"""Directed tests for Phase 5. Use --xsim after building the Tier 2 UVM library."""
from argparse import ArgumentParser
import os
from pathlib import Path
import shutil

from rtl_sources import ROOT
from unit_runner import check, run, run_units

BUILD = Path(os.environ.get("PHASE5_BUILD", ROOT / "build_verilator/phase5")) / "units"
BENCHES = (
    "tb/tb_deblock/tb_phase5_motion_store.sv",
    "tb/tb_deblock/tb_bs_bipred_offsets.sv",
    "tb/tb_mvp_predictor/tb_phase5_temporal.sv",
    "tb/tb_mvp_predictor/tb_phase5_pipeline.sv",
    "tb/tb_mvp_predictor/tb_phase5_rotation.sv",
    "tb/tb_gop_controller/tb_phase5_wrap.sv",
    "tb/tb_full_encoder/tb_phase5_weight.sv",
    "tb/tb_quant/tb_phase5_quant_stalls.sv",
    "tb/tb_full_encoder/tb_phase5_scaling.sv",
)
TESTS = {Path(bench).stem: Path(bench) for bench in BENCHES}


def upload_test():
    work = ROOT / "uvm/uvm_axi_top/build_xsim"
    if not work.is_dir():
        raise FileNotFoundError("Run uvm/run_uvm_suite.py --simulator xsim --all first")
    tools = [shutil.which(name + ".bat") for name in ("xvlog", "xelab", "xsim")]
    if not all(tools):
        raise FileNotFoundError("Add the Vivado bin directory to PATH for XSim")
    xvlog, xelab, xsim = tools
    source = ROOT / "tb/tb_axi_top/tb_phase5_upload.sv"
    run([xvlog, "-sv", source, "-log", "upload_compile.log"], work)
    run([xelab, "-L", "uvm", "-timescale", "1ns/1ps", "tb_phase5_upload",
         "-s", "upload_sim", "-log", "upload_elab.log"], work)
    out = run([xsim, "upload_sim", "-runall", "-log", "upload_run.log"], work)
    check(BUILD / "tb_phase5_upload.log", out)


if __name__ == '__main__':
    parser = ArgumentParser()
    parser.add_argument('--xsim', action='store_true', help='Also run the XSim upload test')
    parser.add_argument('--upload-only', action='store_true', help='Use an existing Tier 2 XSim build')
    args = parser.parse_args()
    if not args.upload_only:
        run_units(TESTS, BUILD)
    if args.xsim or args.upload_only:
        BUILD.mkdir(parents=True, exist_ok=True)
        upload_test()
