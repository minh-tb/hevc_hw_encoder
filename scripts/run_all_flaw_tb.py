#!/usr/bin/env python3
"""
scripts/run_all_flaw_tb.py
HEVC / H.265 Main10 Hardware Video Encoder - Algorithmic Flaw Testbench Regression Runner

Compiles and executes all 14 dual-state ModelSim testbenches in headless batch mode.
Reports dual-state verification status:
  - Buggy Mode: Confirms reproduction of flaw (assert & fail / deviation reported)
  - Remediated Mode: Confirms bit-exact normative conformance (assert & pass)
"""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess
import time

MODELSIM_DIR = os.environ.get("MODELSIM_DIR", r"C:\altera\13.0sp1\modelsim_ase\win32aloem")
VLIB = os.path.join(MODELSIM_DIR, "vlib.exe")
VLOG = os.path.join(MODELSIM_DIR, "vlog.exe")
VSIM = os.path.join(MODELSIM_DIR, "vsim.exe")

REPO_ROOT = Path(__file__).resolve().parents[1]

TEST_CASES = [
    {
        "id": "D-01",
        "name": "tb_flaw_amvp",
        "subsys": "Inter / AMVP",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/inter",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "rtl/inter/mvp_predictor.v",
                     "tb/tb_flaw_amvp/tb_flaw_amvp.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_amvp", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-01 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION", "+incdir+rtl/common", "+incdir+rtl/inter",
                      "rtl/common/parameter_pkg.vh", "rtl/inter/mvp_predictor.v",
                      "tb/tb_flaw_amvp/tb_flaw_amvp.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_amvp", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED: AMVP CONFORMANCE VERIFIED",
    },
    {
        "id": "D-13",
        "name": "tb_flaw_hpel",
        "subsys": "Inter / MC",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/inter",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "rtl/inter/hpel_filter_luma.v",
                     "rtl/inter/hpel_filter_chroma.v", "tb/tb_flaw_hpel/tb_flaw_hpel_ports.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_hpel_ports", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-13 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION", "+incdir+rtl/common", "+incdir+rtl/inter",
                      "rtl/common/parameter_pkg.vh", "rtl/inter/hpel_filter_luma.v",
                      "rtl/inter/hpel_filter_chroma.v", "tb/tb_flaw_hpel/tb_flaw_hpel_ports.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_hpel_ports", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED: SUB-PEL FILTER PORTS PROPERLY CONNECTED",
    },
    {
        "id": "D-02",
        "name": "tb_flaw_dst7",
        "subsys": "Transform",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "rtl/transform/transpose_ram_32x32.v",
                     "rtl/transform/transform_1d_core.v", "tb/flaw_baseline_rtl/dct_top.v",
                     "tb/tb_flaw_dst7/tb_flaw_dst7.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_dst7", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-02 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION", "+incdir+rtl/common",
                      "rtl/common/parameter_pkg.vh", "rtl/transform/transpose_ram_32x32.v",
                      "rtl/transform/transform_1d_core.v", "rtl/transform/dct_top.v",
                      "tb/tb_flaw_dst7/tb_flaw_dst7.sv"],
        "remed_sim": [VSIM, "-c", "+REMEDIATED", "work.tb_flaw_dst7", "-do", "run -all; quit -f"],
        "remed_marker": "ALL 4 TESTS PASSED SPECIFICATION",
    },
    {
        "id": "D-14",
        "name": "tb_flaw_mdcs",
        "subsys": "Transform / Entropy",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "rtl/top/address_generator.v",
                     "tb/tb_flaw_mdcs/tb_flaw_mdcs.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_mdcs", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-14 / D-04 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+incdir+rtl/common",
                      "rtl/common/parameter_pkg.vh", "rtl/top/address_generator.v",
                      "tb/tb_flaw_mdcs/tb_flaw_mdcs.sv"],
        "remed_sim": [VSIM, "-c", "+REMEDIATED", "work.tb_flaw_mdcs", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED SPECIFICATION",
    },
    {
        "id": "D-07",
        "name": "tb_flaw_deblock",
        "subsys": "In-Loop / Deblock",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/inloop_filters",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "rtl/inloop_filters/db_filter_luma.v",
                     "tb/flaw_baseline_rtl/db_filter_chroma.v", "rtl/inloop_filters/boundary_strength.v",
                     "tb/flaw_baseline_rtl/deblock_top.v", "tb/tb_flaw_deblock/tb_flaw_deblock_stages.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_deblock_stages", "-do", "run -all; quit -f"],
        "buggy_marker": "FAILED: Deblocking edge stage truncation detected",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+incdir+rtl/common", "+incdir+rtl/inloop_filters",
                      "rtl/common/parameter_pkg.vh", "rtl/inloop_filters/db_filter_luma.v",
                      "rtl/inloop_filters/db_filter_chroma.v", "rtl/inloop_filters/boundary_strength.v",
                      "rtl/inloop_filters/deblock_top.v", "tb/tb_flaw_deblock/tb_flaw_deblock_stages.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_deblock_stages", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED: All 8 CTU raster edges visited and filtered successfully",
    },
    {
        "id": "D-06",
        "name": "tb_flaw_chroma_tc",
        "subsys": "In-Loop / Deblock",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/inloop_filters",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "tb/flaw_baseline_rtl/db_filter_chroma.v",
                     "tb/tb_flaw_chroma_tc/tb_flaw_chroma_tc.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_chroma_tc", "-do", "run -all; quit -f"],
        "buggy_marker": "FAILED: Chroma t_C table mapping flaw detected",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+incdir+rtl/common", "+incdir+rtl/inloop_filters",
                      "rtl/common/parameter_pkg.vh", "rtl/inloop_filters/db_filter_chroma.v",
                      "tb/tb_flaw_chroma_tc/tb_flaw_chroma_tc.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_chroma_tc", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED: Full Table 8-19 and Main10 scaling verified",
    },
    {
        "id": "D-09",
        "name": "tb_flaw_sao",
        "subsys": "In-Loop / SAO",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/inloop_filters",
                     "+incdir+rtl/entropy", "tb/flaw_baseline_rtl/parameter_pkg.vh", "tb/flaw_baseline_rtl/sao_stats.v",
                     "rtl/inloop_filters/sao_edge_offset.v", "rtl/inloop_filters/sao_band_offset.v",
                     "rtl/entropy/syntax_sao.v", "tb/tb_flaw_sao/tb_flaw_sao_integration.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_sao_integration", "-do", "run -all; quit -f"],
        "buggy_marker": "FAILED: SAO integration flaw detected",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION", "+incdir+rtl/common", "+incdir+rtl/inloop_filters",
                      "+incdir+rtl/entropy", "rtl/common/parameter_pkg.vh", "rtl/inloop_filters/sao_stats.v",
                      "rtl/inloop_filters/sao_edge_offset.v", "rtl/inloop_filters/sao_band_offset.v",
                      "rtl/entropy/syntax_sao.v", "tb/tb_flaw_sao/tb_flaw_sao_integration.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_sao_integration", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED: SAO integration verified",
    },
    {
        "id": "D-04",
        "name": "tb_flaw_intra_rmd",
        "subsys": "Intra / RMD",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/intra",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "rtl/common/hadamard_satd_4x4.v",
                     "tb/flaw_baseline_rtl/intra_rmd.v", "tb/tb_flaw_intra_rmd/tb_flaw_intra_rmd.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_intra_rmd", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-04 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION", "+incdir+rtl/common", "+incdir+rtl/intra",
                      "rtl/common/parameter_pkg.vh", "rtl/common/hadamard_satd_4x4.v",
                      "rtl/intra/intra_rmd.v", "tb/tb_flaw_intra_rmd/tb_flaw_intra_rmd.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_intra_rmd", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED",
    },
    {
        "id": "D-08",
        "name": "tb_flaw_planar_overflow",
        "subsys": "Intra / Planar",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/intra",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "tb/tb_flaw_planar_overflow/tb_flaw_planar_overflow.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_planar_overflow", "-do", "run -all; quit -f"],
        "buggy_marker": "FAILED: 2 Accumulator Overflow",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION_PATCH", "+incdir+rtl/common", "+incdir+rtl/intra",
                      "rtl/common/parameter_pkg.vh", "rtl/common/hadamard_satd_4x4.v",
                      "rtl/intra/intra_rmd.v", "rtl/intra/intra_planar.v",
                      "tb/tb_flaw_planar_overflow/tb_flaw_planar_overflow.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_planar_overflow", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED",
    },
    {
        "id": "D-03",
        "name": "tb_flaw_syntax_coeff_cg",
        "subsys": "Entropy / Coeff",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/entropy",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "tb/flaw_baseline_rtl/syntax_coeff.v",
                     "tb/tb_flaw_syntax_coeff_cg/tb_flaw_syntax_coeff_cg.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_syntax_coeff_cg", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-03 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+incdir+rtl/common", "+incdir+rtl/entropy",
                      "rtl/common/parameter_pkg.vh", "rtl/entropy/syntax_coeff.v",
                      "tb/tb_flaw_syntax_coeff_cg/tb_flaw_syntax_coeff_cg.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_syntax_coeff_cg", "-do", "run -all; quit -f"],
        "remed_marker": "ALL 9 TESTS PASSED SPECIFICATION",
    },
    {
        "id": "D-11",
        "name": "tb_flaw_cabac_init",
        "subsys": "Entropy / CABAC",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/entropy",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "tb/flaw_baseline_rtl/ctx_model_store.v",
                     "tb/tb_flaw_cabac_init/tb_flaw_cabac_init.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_cabac_init", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-11 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+TEST_CONFORMANCE", "+incdir+rtl/common", "+incdir+rtl/entropy",
                      "rtl/common/parameter_pkg.vh", "rtl/entropy/ctx_model_store.v",
                      "tb/tb_flaw_cabac_init/tb_flaw_cabac_init.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_cabac_init", "-do", "run -all; quit -f"],
        "remed_marker": "ALL 186 CONTEXT MODELS PASSED TABLE 9-39 BIT-ACCURATELY",
    },
    {
        "id": "D-10",
        "name": "tb_flaw_range_coder",
        "subsys": "Entropy / RangeCoder",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/entropy",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "tb/flaw_baseline_rtl/range_coder.v",
                     "tb/tb_flaw_range_coder/tb_flaw_range_coder.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_range_coder", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-10 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+incdir+rtl/common", "+incdir+rtl/entropy",
                      "rtl/common/parameter_pkg.vh", "rtl/entropy/range_coder.v",
                      "tb/tb_flaw_range_coder/tb_flaw_range_coder.sv"],
        "remed_sim": [VSIM, "-c", "work.tb_flaw_range_coder", "-do", "run -all; quit -f"],
        "remed_marker": "ALL RANGE CODER TESTS PASSED",
    },
    {
        "id": "D-05",
        "name": "tb_flaw_cu_split",
        "subsys": "Partitioning",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/partition",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "rtl/common/hevc_interfaces.vh",
                     "tb/flaw_baseline_rtl/lambda_calc.v", "rtl/partition/rate_estimator.v",
                     "rtl/partition/ctu_partitioner.v", "rtl/partition/pu_cu_splitter.v",
                     "tb/flaw_baseline_rtl/mode_decision.v",
                     "tb/tb_flaw_cu_split/tb_flaw_cu_split.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_cu_split", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-05 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION", "+incdir+rtl/common", "+incdir+rtl/partition",
                      "rtl/common/parameter_pkg.vh", "rtl/common/hevc_interfaces.vh",
                      "rtl/rate_control/lambda_calc.v", "rtl/partition/rate_estimator.v",
                      "rtl/partition/ctu_partitioner.v", "rtl/partition/pu_cu_splitter.v",
                      "rtl/partition/mode_decision.v",
                      "tb/tb_flaw_cu_split/tb_flaw_cu_split.sv"],
        "remed_sim": [VSIM, "-c", "+REMEDIATED", "work.tb_flaw_cu_split", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED SPECIFICATION",
    },
    {
        "id": "D-12",
        "name": "tb_flaw_lambda_rc",
        "subsys": "Rate Control",
        "vlog_cmd": [VLOG, "-sv", "-work", "work", "+define+NO_REMEDIATION", "+incdir+tb/flaw_baseline_rtl", "+incdir+rtl/common", "+incdir+rtl/rate_control",
                     "tb/flaw_baseline_rtl/parameter_pkg.vh", "tb/flaw_baseline_rtl/lambda_calc.v",
                     "tb/flaw_baseline_rtl/rate_controller.v", "tb/tb_flaw_lambda_rc/tb_flaw_lambda_rc.sv"],
        "buggy_sim": [VSIM, "-c", "work.tb_flaw_lambda_rc", "-do", "run -all; quit -f"],
        "buggy_marker": "FLAW D-12 CONFIRMED",
        "remed_cmd": [VLOG, "-sv", "-work", "work", "+define+REMEDIATION", "+incdir+rtl/common", "+incdir+rtl/rate_control",
                      "rtl/common/parameter_pkg.vh", "rtl/rate_control/lambda_calc.v",
                      "rtl/rate_control/rate_controller.v", "tb/tb_flaw_lambda_rc/tb_flaw_lambda_rc.sv"],
        "remed_sim": [VSIM, "-c", "+REMEDIATED", "work.tb_flaw_lambda_rc", "-do", "run -all; quit -f"],
        "remed_marker": "ALL TESTS PASSED SPECIFICATION",
    },
]

def compile_argument(arg):
    """Resolve only the source paths. ModelSim runs inside a private work library."""
    if arg.startswith("+incdir+"):
        return "+incdir+" + (REPO_ROOT / arg[len("+incdir+"):]).as_posix()
    if arg.startswith(("tb/", "rtl/")):
        return (REPO_ROOT / arg).as_posix()
    return arg


def run_mode(case, mode, folder):
    command = list(case["vlog_cmd" if mode == "buggy" else "remed_cmd"])
    if mode == "buggy" and "+define+NO_REMEDIATION" not in command:
        command.insert(4, "+define+NO_REMEDIATION")
    for step, args in (("compile", [compile_argument(a) for a in command]),
                       ("simulation", case[mode + "_sim"])):
        proc = subprocess.run(args, cwd=folder, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace")
        if proc.returncode:
            print(f"{case['id']} {mode} {step} exited with {proc.returncode}\n{proc.stdout[-1800:]}")
            return "FAIL"
    marker = case[mode + "_marker"]
    if not marker or marker not in proc.stdout:
        print(f"{case['id']} {mode} missing {marker!r}\n{proc.stdout[-1800:]}")
        return "UNCONFIRMED" if mode == "buggy" else "FAIL"
    return "PROVEN (FAIL)" if mode == "buggy" else "PASS (100%)"


def main():
    start = time.monotonic()
    results = []
    with TemporaryDirectory(prefix="hevc_flaw_") as tmp:
        folders = {}
        for mode in ("buggy", "remed"):
            folder = Path(tmp) / mode
            folder.mkdir()
            subprocess.run([VLIB, "work"], cwd=folder, check=True)
            folders[mode] = folder
        for case in TEST_CASES:
            print(f"[{case['id']}] {case['name']} ({case['subsys']})", flush=True)
            buggy = run_mode(case, "buggy", folders["buggy"])
            live = run_mode(case, "remed", folders["remed"])
            results.append((case["id"], case["subsys"], case["name"], buggy, live))

    print(f"\nREGRESSION SUMMARY ({time.monotonic()-start:.1f}s)")
    print(f"{'Flaw ID':<8} | {'Subsystem':<22} | {'Testbench':<24} | {'Buggy Mode':<16} | Remediated Mode")
    for ident, subsystem, name, buggy, live in results:
        print(f"{ident:<8} | {subsystem:<22} | {name:<24} | {buggy:<16} | {live}")
    return 0 if results and all(row[-2:] == ("PROVEN (FAIL)", "PASS (100%)") for row in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
