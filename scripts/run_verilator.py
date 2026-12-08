#!/usr/bin/env python3
"""
Fast Verilator 5.x runner for the HEVC / H.265 Main10 Hardware Video Encoder.

Mirrors scripts/run_xsim.py profiles and verification workflow using native
Windows MSYS2 UCRT64 Verilator (--binary --timing) + g++ compilation.
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from run_xsim import (  # noqa: E402
    PROFILES,
    PROGRESS_KEYWORDS,
    ProfileConfig,
    _merge_defines,
    _stage_hex_inputs,
    get_repo_root,
    parse_rtl_files_from_tcl,
    run_verification,
    sha256_file,
)


DEFAULT_MSYS2_ROOT = Path(r"C:\msys64")
DEFAULT_MAX_THREADS = os.cpu_count() or 12

WARNING_FLAGS = (
    "-Wno-fatal",
    "-Wno-WIDTHEXPAND",
    "-Wno-WIDTHTRUNC",
    "-Wno-CASEINCOMPLETE",
    "-Wno-UNSIGNED",
    "-Wno-CMPCONST",
    "-Wno-UNUSED",
    "-Wno-BLKSEQ",
    "-Wno-INITIALDLY",
    "-Wno-LATCH",
    "-Wno-TIMESCALEMOD",
    "-Wno-PINCONNECTEMPTY",
    "-Wno-SYNCASYNCNET",
    "-Wno-SELRANGE",
    "-Wno-COMBDLY",
    "-Wno-STMTDLY",
    "-Wno-VARHIDDEN",
    "-Wno-MODDUP",
    "-Wno-CASEX",
    "-Wno-MULTIDRIVEN",
    "-Wno-UNOPTFLAT",
)


def resolve_verilator_tools(msys2_root: Optional[str] = None) -> Tuple[Path, Path, Path, Path, Dict[str, str]]:
    root = Path(msys2_root) if msys2_root else Path(os.environ.get("MSYS2_ROOT", str(DEFAULT_MSYS2_ROOT)))
    ucrt_bin = root / "ucrt64" / "bin"
    usr_bin = root / "usr" / "bin"

    perl_exe = usr_bin / "perl.exe"
    verilator_script = ucrt_bin / "verilator"
    gxx_exe = ucrt_bin / "g++.exe"
    make_exe = usr_bin / "make.exe"
    if not make_exe.is_file():
        make_exe = ucrt_bin / "mingw32-make.exe"

    for label, path in (
        ("perl", perl_exe),
        ("verilator", verilator_script),
        ("g++", gxx_exe),
        ("make", make_exe),
    ):
        if not path.is_file():
            raise FileNotFoundError(f"Required Verilator toolchain binary '{label}' not found at: {path}")

    env = os.environ.copy()
    env["PATH"] = f"{ucrt_bin};{usr_bin};{env.get('PATH', '')}"
    env["CXX"] = gxx_exe.as_posix()

    verilator_share = root / "ucrt64" / "share" / "verilator"
    if verilator_share.is_dir():
        env["VERILATOR_ROOT"] = verilator_share.as_posix()

    if (ucrt_bin / "ccache.exe").is_file():
        env.setdefault("OBJCACHE", "ccache")

    return perl_exe, verilator_script, ucrt_bin, usr_bin, env


def has_verilator(msys2_root: Optional[str] = None) -> bool:
    """Return True if MSYS2 UCRT64 Verilator toolchain binaries are available."""
    try:
        resolve_verilator_tools(msys2_root)
        return True
    except FileNotFoundError:
        return False


def _run_process(
    cmd: Sequence[str],
    cwd: Path,
    env: Dict[str, str],
    verbose: bool = False,
    stream_progress: bool = False,
    log_path: Optional[Path] = None,
) -> Tuple[int, str, float]:
    t0 = time.monotonic()
    if verbose:
        print(f"  [CMD] ({cwd}) {' '.join(cmd)}")

    proc = subprocess.Popen(
        list(cmd),
        cwd=str(cwd),
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
    )

    lines: List[str] = []
    log_file = log_path.open("w", encoding="utf-8", errors="replace") if log_path is not None else None
    try:
        assert proc.stdout is not None
        for line in proc.stdout:
            if log_file is not None:
                log_file.write(line)
            else:
                lines.append(line)
            if verbose:
                print(line, end="", flush=True)
            elif stream_progress and any(tok in line for tok in PROGRESS_KEYWORDS):
                print(f"  {line}", end="", flush=True)
        rc = proc.wait()
    finally:
        if log_file is not None:
            log_file.flush()
            log_file.close()

    elapsed = time.monotonic() - t0
    return rc, "".join(lines), elapsed


def _find_sim_binary(obj_dir: Path, top_module: str) -> Optional[Path]:
    for name in (f"V{top_module}.exe", f"V{top_module}"):
        cand = obj_dir / name
        if cand.is_file():
            return cand
    return None


def _transcript_path_for(repo_root: Path, profile: ProfileConfig) -> Path:
    rel = profile.transcript_rel.replace("build_xsim/", "build_verilator/")
    return (repo_root / rel).resolve()


def _parse_int_define(defines: Sequence[str], key: str, default: int) -> int:
    prefix = f"{key}="
    for d in defines:
        if d.startswith(prefix):
            return int(d.split("=", 1)[1])
    return default


def _active_hex_triplet(defines: Sequence[str]) -> Optional[Tuple[str, str, str]]:
    keys = {d.split("=", 1)[0] for d in defines}
    if "PATTERN_FLAT" in keys:
        return ("flat_y.hex", "flat_u.hex", "flat_v.hex")
    if "PATTERN_CHECKER" in keys:
        return ("checker_y.hex", "checker_u.hex", "checker_v.hex")
    if "PATTERN_HIGH_MOTION" in keys:
        return ("high_motion_y.hex", "high_motion_u.hex", "high_motion_v.hex")
    if "CFG_720P_60F" in keys:
        return ("foreman720p_60f_y.hex", "foreman720p_60f_u.hex", "foreman720p_60f_v.hex")
    if "CFG_720P" in keys:
        return ("foreman720p_10f_y.hex", "foreman720p_10f_u.hex", "foreman720p_10f_v.hex")
    if "CFG_15_FRAMES" in keys:
        return ("foreman15_y.hex", "foreman15_u.hex", "foreman15_v.hex")
    if "CFG_QCIF_176X144" in keys:
        return ("qcif176x144_y.hex", "qcif176x144_u.hex", "qcif176x144_v.hex")
    return ("foreman_y.hex", "foreman_u.hex", "foreman_v.hex")


def _stage_verilator_hex_inputs(
    repo_root: Path,
    build_dir: Path,
    profile: ProfileConfig,
    defines: Sequence[str],
    frames: Optional[int],
) -> None:
    """Stage exact frame-count .hex slices into build_dir so Verilator $readmemh never exceeds bounds."""
    if profile.tb_rel != "tb/tb_full_encoder/tb_b_frame_encoder.v":
        _stage_hex_inputs(repo_root, build_dir)
        return

    width = _parse_int_define(defines, "DEFAULT_FRAME_WIDTH", 128)
    height = _parse_int_define(defines, "DEFAULT_FRAME_HEIGHT", 128)
    total_frames = _parse_int_define(
        defines,
        "CFG_TOTAL_FRAMES",
        frames if frames is not None else (profile.num_frames if profile.num_frames > 0 else 5),
    )

    max_y = total_frames * width * height
    max_c = total_frames * (width // 2) * (height // 2)
    triplet = _active_hex_triplet(defines)
    assert triplet is not None

    targets = (
        (triplet[0], max_y),
        (triplet[1], max_c),
        (triplet[2], max_c),
    )

    for fname, limit in targets:
        src = repo_root / fname
        if not src.is_file():
            raise FileNotFoundError(f"Expected hex input file not found: {src}")
        dst = build_dir / fname

        with src.open("rb") as fb:
            first_line = fb.readline()
        line_bytes = len(first_line)
        src_size = src.stat().st_size
        exact_size_match = line_bytes in (4, 5) and src_size == limit * line_bytes

        if exact_size_match:
            if dst.exists():
                src_st = src.stat()
                dst_st = dst.stat()
                if src_st.st_ino == dst_st.st_ino and src_st.st_dev == dst_st.st_dev:
                    continue
                if src_st.st_size == dst_st.st_size and int(src_st.st_mtime) == int(dst_st.st_mtime):
                    continue
                dst.unlink()
            try:
                os.link(src, dst)
            except OSError:
                shutil.copy2(src, dst)
            continue

        if dst.exists() or dst.is_symlink():
            dst.unlink()

        count = 0
        exceeded = False
        with src.open("r", encoding="ascii", errors="replace") as f, dst.open("w", encoding="ascii") as out_f:
            for line in f:
                if not line.strip():
                    continue
                if count >= limit:
                    exceeded = True
                    break
                out_f.write(line)
                count += 1

        if not exceeded:
            dst.unlink()
            try:
                os.link(src, dst)
            except OSError:
                shutil.copy2(src, dst)


def run_verilator_profile(
    mode: str = "3f",
    frames: Optional[int] = None,
    no_sao: bool = False,
    extra_defines: Sequence[str] = (),
    skip_compile: bool = False,
    threads: int = DEFAULT_MAX_THREADS,
    build_jobs: int = DEFAULT_MAX_THREADS,
    cflags: str = "-O3 -march=native",
    verify: bool = False,
    verbose: bool = False,
    msys2_root: Optional[str] = None,
) -> Dict[str, object]:
    if mode not in PROFILES:
        raise ValueError(f"Unknown mode '{mode}'. Valid modes: {', '.join(PROFILES)}")

    profile = PROFILES[mode]
    repo_root = get_repo_root()
    perl_exe, verilator_script, ucrt_bin, _usr_bin, env = resolve_verilator_tools(msys2_root)

    build_dir = repo_root / "build_verilator" / mode
    obj_dir = build_dir / "obj_dir"
    build_dir.mkdir(parents=True, exist_ok=True)
    transcript_path = _transcript_path_for(repo_root, profile)
    transcript_path.parent.mkdir(parents=True, exist_ok=True)

    defines = _merge_defines(profile.defines, frames, no_sao, extra_defines)
    tcl_path = repo_root / "synth" / "synth_vivado.tcl"
    rtl_files = parse_rtl_files_from_tcl(tcl_path, repo_root)
    tb_file = (repo_root / profile.tb_rel).resolve()
    if not tb_file.is_file():
        raise FileNotFoundError(f"Testbench file not found: {tb_file}")

    rtl_common = (repo_root / "rtl" / "common").resolve()
    rtl_top = (repo_root / "rtl" / "top").resolve()

    print("================================================================================")
    print(f" Verilator Simulation Runner | Mode: {mode} | Top: {profile.top_module}")
    print(f" Toolchain  : {ucrt_bin}")
    print(f" Build Dir  : {build_dir}")
    print(f" Defines    : {', '.join(defines) if defines else '(none)'}")
    print(f" Threads/Job: --threads {threads}, -j {build_jobs}, CFLAGS='{cflags}'")
    print(f" Transcript : {transcript_path}")
    print("================================================================================")

    build_s = 0.0
    if not skip_compile:
        verilator_cmd: List[str] = [
            str(perl_exe),
            verilator_script.as_posix(),
            "--binary",
            "--timing",
            "--sv",
            "--timescale",
            "1ns/1ps",
            "-O3",
            "--x-assign",
            "0",
            "--x-initial",
            "0",
            "--threads",
            str(threads),
            "-j",
            str(build_jobs),
            "--output-split",
            "20000",
            "--output-split-cfuncs",
            "2000",
        ]
        for tok in cflags.split():
            verilator_cmd.extend(["-CFLAGS", tok])
        verilator_cmd.extend([
            "-LDFLAGS",
            "-Wl,--stack,16777216",
            *WARNING_FLAGS,
            f"-I{rtl_common.as_posix()}",
            f"-I{rtl_top.as_posix()}",
        ])
        for d in defines:
            verilator_cmd.append(f"-D{d}")
        verilator_cmd.extend([
            "--top-module",
            profile.top_module,
            "--Mdir",
            obj_dir.as_posix(),
        ])
        verilator_cmd.extend(p.as_posix() for p in rtl_files)
        verilator_cmd.append(tb_file.as_posix())

        print(f"[1/2] Verilating & building ({len(rtl_files) + 1} HDL files, --threads {threads}, -j {build_jobs})...")
        rc, out, build_s = _run_process(verilator_cmd, build_dir, env, verbose=verbose)
        if rc != 0:
            if not verbose:
                print(out)
            raise RuntimeError(f"verilator build failed with exit code {rc}")
        unopt_lines = [ln for ln in out.splitlines() if "UNOPTFLAT" in ln]
        if unopt_lines:
            print(f"      [NOTE] {len(unopt_lines)} UNOPTFLAT warning(s) reported during Verilation")
        print(f"      verilator + g++ build finished in {build_s:.2f}s")
    else:
        print(f"[1/2] Reusing compiled binary in {obj_dir}")

    sim_exe = _find_sim_binary(obj_dir, profile.top_module)
    if sim_exe is None:
        raise FileNotFoundError(f"Compiled Verilator binary not found in {obj_dir}")

    _stage_verilator_hex_inputs(repo_root, build_dir, profile, defines, frames)
    for rel_out in profile.outputs:
        stale = build_dir / rel_out
        if stale.is_file():
            stale.unlink()

    print(f"[2/2] Running {sim_exe.name} (cwd={build_dir})...")
    rc, _out, sim_s = _run_process(
        [str(sim_exe)],
        build_dir,
        env,
        verbose=verbose,
        stream_progress=not verbose,
        log_path=transcript_path,
    )
    if rc != 0:
        if not verbose and transcript_path.is_file():
            tail = transcript_path.read_text(encoding="utf-8", errors="replace").splitlines()[-40:]
            print("\n".join(tail))
        raise RuntimeError(f"Verilator simulation failed with exit code {rc}")

    for rel_out in profile.outputs:
        src_out = build_dir / rel_out
        dst_out = repo_root / rel_out
        if src_out.is_file():
            shutil.move(str(src_out), str(dst_out))

    total_s = build_s + sim_s
    print("\n--------------------------------------------------------------------------------")
    print(" VERILATOR TIMING & OUTPUT SUMMARY")
    print("--------------------------------------------------------------------------------")
    print(f"  verilator+g++ build: {build_s:7.2f} s")
    print(f"  sim execute        : {sim_s:7.2f} s")
    print(f"  Total wall-clock   : {total_s:7.2f} s")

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
        "build_s": build_s,
        "sim_s": sim_s,
        "total_s": total_s,
        "transcript": str(transcript_path),
        "outputs": output_info,
        "verified": verify_ok if verify else None,
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Fast Verilator 5.x simulation runner for the HEVC HW encoder."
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
        help="Additional Verilog macro define passed to Verilator (repeatable)",
    )
    parser.add_argument(
        "--skip-compile",
        action="store_true",
        help="Skip Verilation/C++ build and reuse existing binary in build_verilator/<mode>/obj_dir",
    )
    parser.add_argument(
        "--threads",
        type=int,
        default=DEFAULT_MAX_THREADS,
        help=f"Verilator simulation runtime threads (default: {DEFAULT_MAX_THREADS})",
    )
    parser.add_argument(
        "--build-jobs",
        type=int,
        default=DEFAULT_MAX_THREADS,
        help=f"Parallel C++ build jobs passed to Verilator -j (default: {DEFAULT_MAX_THREADS})",
    )
    parser.add_argument(
        "--cflags",
        type=str,
        default="-O3 -march=native",
        help="C++ compiler optimization flags (default: '-O3 -march=native')",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Run post-simulation HM decode, bit-exact check, and profiling",
    )
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="Print complete Verilator/g++/simulation console output",
    )
    parser.add_argument(
        "--msys2-root",
        type=str,
        default=None,
        help=f"Explicit MSYS2 installation root (default: {DEFAULT_MSYS2_ROOT})",
    )

    args = parser.parse_args()
    try:
        run_verilator_profile(
            mode=args.mode,
            frames=args.frames,
            no_sao=args.no_sao,
            extra_defines=args.define,
            skip_compile=args.skip_compile,
            threads=args.threads,
            build_jobs=args.build_jobs,
            cflags=args.cflags,
            verify=args.verify,
            verbose=args.verbose,
            msys2_root=args.msys2_root,
        )
    except Exception as exc:
        print(f"\n[ERROR] {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
