#!/usr/bin/env python3
"""
Fast AMD Vivado xsim runner for the HEVC / H.265 Main10 Hardware Video Encoder.

Builds RTL + testbench snapshots into isolated build_xsim/<mode>/ directories,
executes xsim from the repository root (so hex inputs and .bin/.yuv outputs match
ModelSim conventions), computes timing & SHA-256 checksums, and optionally runs
the post-simulation conformance and throughput verification scripts.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Tuple


DEFAULT_VIVADO_BIN = Path(r"D:\Xilinx\2026.1\Vivado\bin")
DEFAULT_LICENSE_FILE = r"C:\Users\Admin\.Xilinx\Xilinx.lic"

PROGRESS_KEYWORDS = (
    "Starting",
    "Streaming Frame",
    "[PROFILER]",
    "[RATE_CONTROL]",
    "[FRAME_WALLCLOCK]",
    "Finished",
    "Dumping",
    "ERROR",
    "FATAL",
    "CPU time",
    "Time:",
    "[TEST",
    "[SUCCESS]",
    "[FAILURE]",
    "[PASS]",
    "[FAIL]",
)


@dataclass(frozen=True)
class ProfileConfig:
    name: str
    tb_rel: str
    top_module: str
    defines: Tuple[str, ...]
    transcript_rel: str
    outputs: Tuple[str, ...]
    num_frames: int
    snap_name: str


def _build_profiles() -> Dict[str, ProfileConfig]:
    profiles: Dict[str, ProfileConfig] = {
        "3f": ProfileConfig(
            name="3f",
            tb_rel="tb/tb_full_encoder/tb_b_frame_encoder.v",
            top_module="tb_b_frame_encoder",
            defines=("ENABLE_RC", "CFG_SAO_ENABLE", "CFG_TOTAL_FRAMES=3"),
            transcript_rel="transcript_3frames.log",
            outputs=("str_b_frame.bin", "hw_recon.yuv", "hw_recon_pre.yuv"),
            num_frames=3,
            snap_name="tb_b_frame_encoder_3f_sim",
        ),
        "synthdef": ProfileConfig(
            name="synthdef",
            tb_rel="tb/tb_full_encoder/tb_b_frame_encoder.v",
            top_module="tb_b_frame_encoder",
            defines=("SYNTHESIS", "ENABLE_RC", "CFG_SAO_ENABLE", "CFG_TOTAL_FRAMES=3"),
            transcript_rel="transcript_synthdef.log",
            outputs=("str_b_frame.bin", "hw_recon.yuv", "hw_recon_pre.yuv"),
            num_frames=3,
            snap_name="tb_b_frame_encoder_synthdef_sim",
        ),
        "15f": ProfileConfig(
            name="15f",
            tb_rel="tb/tb_full_encoder/tb_b_frame_encoder.v",
            top_module="tb_b_frame_encoder",
            defines=("CFG_15_FRAMES", "CFG_SAO_ENABLE", "CFG_TOTAL_FRAMES=15"),
            transcript_rel="transcript_15frames.log",
            outputs=("str_b_frame_15f.bin", "hw_recon_15f.yuv", "hw_recon_pre_15f.yuv"),
            num_frames=15,
            snap_name="tb_b_frame_encoder_15f_sim",
        ),
        "720p": ProfileConfig(
            name="720p",
            tb_rel="tb/tb_full_encoder/tb_b_frame_encoder.v",
            top_module="tb_b_frame_encoder",
            defines=(
                "CFG_720P",
                "DEFAULT_FRAME_WIDTH=1280",
                "DEFAULT_FRAME_HEIGHT=720",
                "CFG_SAO_ENABLE",
                "CFG_TOTAL_FRAMES=10",
                "QUIET_SIM",
            ),
            transcript_rel="transcript_720p.log",
            outputs=("str_b_frame_720p.bin", "hw_recon_720p.yuv", "hw_recon_pre_720p.yuv"),
            num_frames=10,
            snap_name="tb_b_frame_encoder_720p_sim",
        ),
        "720p_60f": ProfileConfig(
            name="720p_60f",
            tb_rel="tb/tb_full_encoder/tb_b_frame_encoder.v",
            top_module="tb_b_frame_encoder",
            defines=(
                "CFG_720P_60F",
                "DEFAULT_FRAME_WIDTH=1280",
                "DEFAULT_FRAME_HEIGHT=720",
                "CFG_SAO_ENABLE",
                "CFG_TOTAL_FRAMES=60",
                "QUIET_SIM",
            ),
            transcript_rel="transcript_720p_60f.log",
            outputs=("str_b_frame_720p_60f.bin", "hw_recon_720p_60f.yuv", "hw_recon_pre_720p_60f.yuv"),
            num_frames=60,
            snap_name="tb_b_frame_encoder_720p_60f_sim",
        ),
        "axi": ProfileConfig(
            name="axi",
            tb_rel="tb/tb_axi_top/tb_hevc_encoder_axi_top.sv",
            top_module="tb_hevc_encoder_axi_top",
            defines=(),
            transcript_rel="build_xsim/axi/transcript_axi.log",
            outputs=(),
            num_frames=0,
            snap_name="tb_hevc_encoder_axi_top_sim",
        ),
    }

    for qp in (22, 27, 32, 37):
        key = f"qp{qp}"
        profiles[key] = ProfileConfig(
            name=key,
            tb_rel="tb/tb_full_encoder/tb_b_frame_encoder.v",
            top_module="tb_b_frame_encoder",
            defines=(f"SWEEP_QP_{qp}", "CFG_SAO_ENABLE", "CFG_TOTAL_FRAMES=3"),
            transcript_rel=f"build_xsim/{key}/transcript_{key}.log",
            outputs=(f"str_b_frame_qp{qp}.bin", f"hw_recon_qp{qp}.yuv", f"hw_recon_pre_qp{qp}.yuv"),
            num_frames=3,
            snap_name=f"tb_b_frame_encoder_{key}_sim",
        )

    for pat in ("flat", "checker", "high_motion"):
        profiles[pat] = ProfileConfig(
            name=pat,
            tb_rel="tb/tb_full_encoder/tb_b_frame_encoder.v",
            top_module="tb_b_frame_encoder",
            defines=(f"PATTERN_{pat.upper()}", "CFG_SAO_ENABLE", "CFG_TOTAL_FRAMES=3"),
            transcript_rel=f"build_xsim/{pat}/transcript_{pat}.log",
            outputs=(f"str_b_frame_{pat}.bin", f"hw_recon_{pat}.yuv", f"hw_recon_pre_{pat}.yuv"),
            num_frames=3,
            snap_name=f"tb_b_frame_encoder_{pat}_sim",
        )

    return profiles


PROFILES = _build_profiles()


def get_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def _has_xsim_tools(bin_dir: Path) -> bool:
    if os.name == "nt":
        return (
            (bin_dir / "xvlog.bat").is_file()
            and (bin_dir / "xelab.bat").is_file()
            and (bin_dir / "xsim.bat").is_file()
        )
    return (
        (bin_dir / "xvlog").is_file()
        and (bin_dir / "xelab").is_file()
        and (bin_dir / "xsim").is_file()
    )


def resolve_vivado_bin(vivado_bin: Optional[str] = None) -> Path:
    candidates: List[Path] = []
    if vivado_bin:
        candidates.append(Path(vivado_bin))
    env_bin = os.environ.get("VIVADO_BIN")
    if env_bin:
        candidates.append(Path(env_bin))
    candidates.append(DEFAULT_VIVADO_BIN)
    for exe_name in ("xvlog.bat", "xvlog"):
        found = shutil.which(exe_name)
        if found:
            candidates.append(Path(found).resolve().parent)

    for cand in candidates:
        if _has_xsim_tools(cand):
            return cand

    searched = ", ".join(str(c) for c in candidates)
    raise FileNotFoundError(
        f"Vivado xsim tools (xvlog/xelab/xsim) not found. Checked: {searched}"
    )


def has_xsim(vivado_bin: Optional[str] = None) -> bool:
    try:
        resolve_vivado_bin(vivado_bin)
        return True
    except FileNotFoundError:
        return False


def build_vivado_env() -> Dict[str, str]:
    env = os.environ.copy()
    env.setdefault("XILINXD_LICENSE_FILE", DEFAULT_LICENSE_FILE)
    return env


def quote_cmd_arg(arg: str) -> str:
    """Quote args containing whitespace, quotes, or '=' so Windows .bat wrappers preserve them."""
    if any(ch in arg for ch in (" ", "\t", '"', "=")):
        escaped = arg.replace('"', '\\"')
        return f'"{escaped}"'
    return arg


def parse_rtl_files_from_tcl(tcl_path: Path, repo_root: Path) -> List[Path]:
    text = tcl_path.read_text(encoding="utf-8")
    match = re.search(r"set\s+rtl_files\s+\[list(.*?)\]", text, re.DOTALL)
    if not match:
        raise RuntimeError(f"Could not locate 'set rtl_files [list ...]' in {tcl_path}")
    rel_paths = re.findall(r'"([^"]+)"', match.group(1))
    resolved: List[Path] = []
    for rel in rel_paths:
        p = (repo_root / rel).resolve()
        if not p.is_file():
            raise FileNotFoundError(f"RTL file listed in {tcl_path} not found: {p}")
        resolved.append(p)
    return resolved


def run_tool_command(
    cmd: Sequence[str],
    cwd: Path,
    env: Dict[str, str],
    verbose: bool = False,
    stream_progress: bool = False,
) -> Tuple[int, str, float]:
    t0 = time.monotonic()
    if os.name == "nt":
        cmd_arg = " ".join(quote_cmd_arg(c) for c in cmd)
        use_shell = True
    else:
        cmd_arg = list(cmd)
        use_shell = False

    if verbose:
        display_cmd = cmd_arg if isinstance(cmd_arg, str) else " ".join(cmd_arg)
        print(f"  [CMD] ({cwd}) {display_cmd}")

    proc = subprocess.Popen(
        cmd_arg,
        cwd=str(cwd),
        env=env,
        shell=use_shell,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
    )

    lines: List[str] = []
    assert proc.stdout is not None
    for line in proc.stdout:
        lines.append(line)
        if verbose:
            print(line, end="", flush=True)
        elif stream_progress and any(tok in line for tok in PROGRESS_KEYWORDS):
            print(f"  {line}", end="", flush=True)

    rc = proc.wait()
    elapsed = time.monotonic() - t0
    return rc, "".join(lines), elapsed


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest().upper()


def _merge_defines(
    base_defines: Iterable[str],
    frames: Optional[int],
    no_sao: bool,
    extra_defines: Sequence[str],
) -> List[str]:
    defines: List[str] = []
    for d in base_defines:
        if no_sao and d == "CFG_SAO_ENABLE":
            continue
        if frames is not None and d.startswith("CFG_TOTAL_FRAMES="):
            continue
        defines.append(d)

    if frames is not None:
        defines.append(f"CFG_TOTAL_FRAMES={frames}")

    for d in extra_defines:
        key = d.split("=", 1)[0]
        defines = [existing for existing in defines if existing.split("=", 1)[0] != key]
        defines.append(d)

    return defines


def run_verification(
    profile: ProfileConfig,
    repo_root: Path,
    transcript_path: Path,
    frames_override: Optional[int],
) -> bool:
    print("\n=== Running Post-Simulation Verification ===")
    py = sys.executable
    num_frames = frames_override if frames_override is not None else profile.num_frames

    def run_step(args: Sequence[str]) -> bool:
        print(f"  [VERIFY] {' '.join(args)}")
        res = subprocess.run(list(args), cwd=str(repo_root))
        if res.returncode != 0:
            print(f"  [FAIL] Verification step failed (rc={res.returncode}): {' '.join(args)}")
            return False
        return True

    if profile.name == "3f":
        if not run_step([py, "scripts/verify_3frames_bins.py", str(transcript_path)]):
            return False
        if not run_step([
            py,
            "scripts/regression_gate.py",
            "--enable-loop-filters",
            "--num-frames",
            str(num_frames),
            "--transcript",
            str(transcript_path),
        ]):
            return False
        if not run_step([py, "scripts/profile_pipeline_throughput.py", str(transcript_path)]):
            return False
        return True

    if profile.name == "synthdef":
        return run_step([
            py,
            "scripts/regression_gate.py",
            "--enable-loop-filters",
            "--num-frames",
            str(num_frames),
            "--transcript",
            str(transcript_path),
        ])

    if profile.name == "15f":
        if not run_step([
            py,
            "scripts/regression_gate.py",
            "--bitstream",
            "str_b_frame_15f.bin",
            "--hw-yuv",
            "hw_recon_15f.yuv",
            "--dec-yuv",
            "dec_gate_15f.yuv",
            "--transcript",
            str(transcript_path),
            "--num-frames",
            str(num_frames),
            "--enable-loop-filters",
        ]):
            return False
        if not run_step([py, "scripts/profile_pipeline_throughput.py", str(transcript_path)]):
            return False
        return True
    if profile.name == "720p":
        if not run_step([
            py,
            "scripts/regression_gate.py",
            "--bitstream",
            "str_b_frame_720p.bin",
            "--hw-yuv",
            "hw_recon_720p.yuv",
            "--dec-yuv",
            "dec_gate_720p.yuv",
            "--transcript",
            str(transcript_path),
            "--width",
            "1280",
            "--height",
            "720",
            "--num-frames",
            str(num_frames),
            "--enable-loop-filters",
        ]):
            return False
        if not run_step([py, "scripts/profile_pipeline_throughput.py", str(transcript_path)]):
            return False
        return True
    if profile.name == "720p_60f":
        if not run_step([
            py,
            "scripts/regression_gate.py",
            "--bitstream",
            "str_b_frame_720p_60f.bin",
            "--hw-yuv",
            "hw_recon_720p_60f.yuv",
            "--dec-yuv",
            "dec_gate_720p_60f.yuv",
            "--transcript",
            str(transcript_path),
            "--width",
            "1280",
            "--height",
            "720",
            "--num-frames",
            str(num_frames),
            "--enable-loop-filters",
        ]):
            return False
        if not run_step([py, "scripts/profile_pipeline_throughput.py", str(transcript_path)]):
            return False
        return True

    if profile.name == "axi":
        if not transcript_path.is_file():
            print(f"  [FAIL] Missing transcript: {transcript_path}")
            return False
        log_text = transcript_path.read_text(encoding="utf-8", errors="replace")
        fail_lines = [
            ln.strip()
            for ln in log_text.splitlines()
            if "[FAIL]" in ln or "[FAILURE]" in ln or "[ERROR]" in ln
        ]
        passed_banner = "ALL 9 HEVC ENCODER AXI TOP TESTS PASSED!" in log_text
        if fail_lines or not passed_banner:
            print("  [FAIL] AXI SoC verification failed:")
            for ln in fail_lines[:10]:
                print(f"    {ln}")
            if not passed_banner:
                print("    Missing success banner in transcript.")
            return False
        print("  [PASS] AXI SoC verification confirmed (ALL 9 TESTS PASSED, 0 errors).")
        return True

    # QP sweeps & synthetic patterns
    out_bin, out_yuv = profile.outputs[0], profile.outputs[1]
    dec_yuv = f"dec_gate_{profile.name}.yuv"
    return run_step([
        py,
        "scripts/regression_gate.py",
        "--bitstream",
        out_bin,
        "--hw-yuv",
        out_yuv,
        "--dec-yuv",
        dec_yuv,
        "--transcript",
        str(transcript_path),
        "--num-frames",
        str(num_frames),
        "--enable-loop-filters",
    ])


def _stage_hex_inputs(repo_root: Path, build_dir: Path) -> None:
    """Ensure .hex input files exist in build_dir (via NTFS hardlink or copy)."""
    for hex_src in repo_root.glob("*.hex"):
        hex_dst = build_dir / hex_src.name
        if hex_dst.exists():
            src_st = hex_src.stat()
            dst_st = hex_dst.stat()
            if src_st.st_ino == dst_st.st_ino and src_st.st_dev == dst_st.st_dev:
                continue
            if src_st.st_size == dst_st.st_size and int(src_st.st_mtime) == int(dst_st.st_mtime):
                continue
            hex_dst.unlink()
        try:
            os.link(hex_src, hex_dst)
        except OSError:
            shutil.copy2(hex_src, hex_dst)


def run_xsim_profile(
    mode: str = "3f",
    frames: Optional[int] = None,
    no_sao: bool = False,
    extra_defines: Sequence[str] = (),
    skip_compile: bool = False,
    debug: str = "typical",
    mt: str = "auto",
    verify: bool = False,
    verbose: bool = False,
    vivado_bin: Optional[str] = None,
) -> Dict[str, object]:
    if mode not in PROFILES:
        raise ValueError(f"Unknown mode '{mode}'. Valid modes: {', '.join(PROFILES)}")

    profile = PROFILES[mode]
    repo_root = get_repo_root()
    bin_dir = resolve_vivado_bin(vivado_bin)
    env = build_vivado_env()

    exe_suffix = ".bat" if os.name == "nt" else ""
    xvlog_exe = str(bin_dir / f"xvlog{exe_suffix}")
    xelab_exe = str(bin_dir / f"xelab{exe_suffix}")
    xsim_exe = str(bin_dir / f"xsim{exe_suffix}")

    build_dir = repo_root / "build_xsim" / mode
    build_dir.mkdir(parents=True, exist_ok=True)
    transcript_path = (repo_root / profile.transcript_rel).resolve()
    transcript_path.parent.mkdir(parents=True, exist_ok=True)

    defines = _merge_defines(profile.defines, frames, no_sao, extra_defines)
    tcl_path = repo_root / "synth" / "synth_vivado.tcl"
    rtl_files = parse_rtl_files_from_tcl(tcl_path, repo_root)
    header_pkg = (repo_root / "rtl" / "common" / "parameter_pkg.vh").resolve()
    tb_file = (repo_root / profile.tb_rel).resolve()
    if not tb_file.is_file():
        raise FileNotFoundError(f"Testbench file not found: {tb_file}")

    rtl_common = (repo_root / "rtl" / "common").resolve()
    rtl_top = (repo_root / "rtl" / "top").resolve()

    print("================================================================================")
    print(f" Vivado xsim Simulation Runner | Mode: {mode} | Top: {profile.top_module}")
    print(f" Vivado Bin : {bin_dir}")
    print(f" Build Dir  : {build_dir}")
    print(f" Defines    : {', '.join(defines) if defines else '(none)'}")
    print(f" Transcript : {transcript_path}")
    print("================================================================================")

    xvlog_s = 0.0
    xelab_s = 0.0

    if not skip_compile:
        files_f = build_dir / "xvlog_files.f"
        all_sources = [header_pkg, *rtl_files, tb_file]
        files_f.write_text(
            "\n".join(str(p).replace("\\", "/") for p in all_sources) + "\n",
            encoding="utf-8",
        )
        xvlog_cmd: List[str] = [
            xvlog_exe,
            "-sv",
            "-i",
            str(rtl_common).replace("\\", "/"),
            "-i",
            str(rtl_top).replace("\\", "/"),
        ]
        for d in defines:
            xvlog_cmd.extend(["-d", d])
        xvlog_cmd.extend(["-f", str(files_f).replace("\\", "/")])

        print(f"[1/3] Compiling ({len(rtl_files) + 2} HDL files) with xvlog -sv...")
        rc, out, xvlog_s = run_tool_command(xvlog_cmd, build_dir, env, verbose=verbose)
        if rc != 0:
            if not verbose:
                print(out)
            raise RuntimeError(f"xvlog failed with exit code {rc}")
        print(f"      xvlog finished in {xvlog_s:.2f}s")

        xelab_cmd: List[str] = [
            xelab_exe,
            "--debug",
            debug,
            "-mt",
            mt,
            "-timescale",
            "1ns/1ps",
            profile.top_module,
            "-s",
            profile.snap_name,
        ]
        print(f"[2/3] Elaborating snapshot '{profile.snap_name}' (--debug {debug}, -mt {mt})...")
        rc, out, xelab_s = run_tool_command(xelab_cmd, build_dir, env, verbose=verbose)
        if rc != 0:
            if not verbose:
                print(out)
            raise RuntimeError(f"xelab failed with exit code {rc}")
        print(f"      xelab finished in {xelab_s:.2f}s")
    else:
        snap_dir = build_dir / "xsim.dir" / profile.snap_name
        if not snap_dir.is_dir():
            raise FileNotFoundError(
                f"--skip-compile requested, but snapshot not found: {snap_dir}"
            )
        print(f"[1/3 & 2/3] Reusing compiled snapshot: {snap_dir}")

    _stage_hex_inputs(repo_root, build_dir)
    for rel_out in profile.outputs:
        stale = build_dir / rel_out
        if stale.is_file():
            stale.unlink()

    xsim_cmd = [
        xsim_exe,
        profile.snap_name,
        "-R",
        "-onerror",
        "quit",
        "-onfinish",
        "quit",
        "-stats",
        "-log",
        str(transcript_path),
    ]

    print(f"[3/3] Running xsim simulation (cwd={build_dir})...")
    rc, out, xsim_s = run_tool_command(
        xsim_cmd,
        build_dir,
        env,
        verbose=verbose,
        stream_progress=not verbose,
    )

    if rc != 0:
        if not verbose:
            print("\n".join(out.splitlines()[-40:]))
        raise RuntimeError(f"xsim failed with exit code {rc}")

    for rel_out in profile.outputs:
        src_out = build_dir / rel_out
        dst_out = repo_root / rel_out
        if src_out.is_file():
            shutil.move(str(src_out), str(dst_out))

    total_s = xvlog_s + xelab_s + xsim_s
    print("\n--------------------------------------------------------------------------------")
    print(" XSIM TIMING & OUTPUT SUMMARY")
    print("--------------------------------------------------------------------------------")
    print(f"  xvlog compile   : {xvlog_s:7.2f} s")
    print(f"  xelab elaborate : {xelab_s:7.2f} s")
    print(f"  xsim simulate   : {xsim_s:7.2f} s")
    print(f"  Total wall-clock: {total_s:7.2f} s")

    output_info: Dict[str, Dict[str, object]] = {}
    for rel_out in profile.outputs:
        p = repo_root / rel_out
        if p.is_file():
            digest = sha256_file(p)
            size_b = p.stat().st_size
            output_info[rel_out] = {"size": size_b, "sha256": digest}
            print(f"  {rel_out:<18}: {size_b:>9,d} B | SHA-256: {digest}")
        else:
            print(f"  {rel_out:<18}: (not generated)")
    print("--------------------------------------------------------------------------------")

    verify_ok = True
    if verify:
        verify_ok = run_verification(profile, repo_root, transcript_path, frames)
        if not verify_ok:
            raise RuntimeError(f"Post-simulation verification failed for mode '{mode}'")

    return {
        "mode": mode,
        "xvlog_s": xvlog_s,
        "xelab_s": xelab_s,
        "xsim_s": xsim_s,
        "total_s": total_s,
        "transcript": str(transcript_path),
        "outputs": output_info,
        "verified": verify_ok if verify else None,
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Fast AMD Vivado xsim simulation runner for the HEVC HW encoder."
    )
    parser.add_argument(
        "mode",
        nargs="?",
        default="3f",
        choices=list(PROFILES.keys()),
        help="Simulation profile to run (default: 3f)",
    )
    parser.add_argument(
        "--frames",
        type=int,
        default=None,
        help="Override CFG_TOTAL_FRAMES=<N>",
    )
    parser.add_argument(
        "--no-sao",
        action="store_true",
        help="Omit CFG_SAO_ENABLE define",
    )
    parser.add_argument(
        "-d",
        "--define",
        action="append",
        default=[],
        metavar="MACRO[=VAL]",
        help="Additional Verilog macro define passed to xvlog (repeatable)",
    )
    parser.add_argument(
        "--skip-compile",
        action="store_true",
        help="Skip xvlog/xelab and reuse existing snapshot in build_xsim/<mode>/xsim.dir",
    )
    parser.add_argument(
        "--debug",
        choices=("off", "typical", "all"),
        default="typical",
        help="xelab debug level (default: typical; required for safe 2D unpacked-array elaboration in mc_window_fetch.v)",
    )
    parser.add_argument(
        "--mt",
        default="auto",
        help="xelab parallel compilation threads (default: auto)",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Run post-simulation HM decode, bit-exact check, and profiling",
    )
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="Print complete xvlog/xelab/xsim console output",
    )
    parser.add_argument(
        "--vivado-bin",
        default=None,
        help="Explicit path to Vivado bin directory containing xvlog/xelab/xsim",
    )
    args = parser.parse_args()

    try:
        run_xsim_profile(
            mode=args.mode,
            frames=args.frames,
            no_sao=args.no_sao,
            extra_defines=args.define,
            skip_compile=args.skip_compile,
            debug=args.debug,
            mt=args.mt,
            verify=args.verify,
            verbose=args.verbose,
            vivado_bin=args.vivado_bin,
        )
    except Exception as exc:
        print(f"\n[ERROR] {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
