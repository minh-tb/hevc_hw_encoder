#!/usr/bin/env python3
"""Run Main10 directed tests and runtime-resolution simulations, or recheck saved outputs."""
from __future__ import annotations

import argparse
from array import array
from concurrent.futures import ThreadPoolExecutor
import hashlib
from itertools import islice
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
from typing import Dict, Optional, Sequence, Tuple

import run_verilator as rv
from rtl_sources import ROOT, rtl_inventory
from stream_cases import STREAMS, Stream
from stream_checks import (check_decoder, check_encode, check_reference, check_stream,
                           compare_reconstruction, read_yuv, require)


TAPP_DEC = ROOT / "HM/bin/mgwmake/gcc-mingw-14.2/x86_64/release/TAppDecoder.exe"
REFERENCE = ROOT / "docs/phase6_integration.json"
ENCODER_DEFINES = ("DEFAULT_FRAME_WIDTH=1920", "DEFAULT_FRAME_HEIGHT=1080",
                   "CFG_TOTAL_FRAMES=15", "CFG_SAO_ENABLE", "QUIET_SIM")
# Case, real-time mode, input HEX prefix, reference YUV (empty for HEX-only footage).
VIDEOS = (
    (Stream("foreman_128p_15f_maxeff", 128, 128, 15, 27), False, "foreman15", ""),
    (Stream("foreman_720p_10f_rtfast", 1280, 720, 10, 27), True, "foreman720p_10f", "orig_720p_1280x720_10b.yuv"),
    (Stream("foreman_720p_2f_maxeff", 1280, 720, 2, 27), False, "foreman720p_10f", "orig_720p_1280x720_10b.yuv"),
)
# A single AXI simulation changes resolution between sequences without a reset.
AXI_CASES = (STREAMS["grid"], STREAMS["legacy27"], STREAMS["one_column"],
             Stream("crop", 136, 136, 3, 27, pattern="ramp"))


def run_cmd(cwd: Path, cmd: Sequence[str], log_path: Path, env: Optional[Dict[str, str]] = None) -> float:
    t0 = time.monotonic()
    with log_path.open("wb") as f:
        p = subprocess.run([str(c) for c in cmd], cwd=str(cwd), env=env, stdout=f, stderr=subprocess.STDOUT)
    dt = time.monotonic() - t0
    if p.returncode != 0:
        with log_path.open("rb") as output:
            output.seek(max(0, log_path.stat().st_size - 3000))
            tail = output.read().decode(errors="replace")
        raise RuntimeError(f"Command failed (rc={p.returncode}) in {cwd}: {cmd}\n{tail}")
    return dt


def compile_verilator_tb(
    build_dir: Path,
    tb_rel: str,
    top_module: str,
    defines: Sequence[str],
    threads: int = 12,
    build_jobs: int = 12,
    skip_compile: bool = False,
) -> Tuple[Path, Dict[str, str]]:
    build_dir.mkdir(parents=True, exist_ok=True)
    obj_dir = build_dir / "obj_dir"
    perl, veri, _, _, env = rv.resolve_verilator_tools()

    files = rtl_inventory()
    rtl_files = [p for p in files if p.suffix == ".v"]
    tb_file = ROOT / tb_rel
    cmd = rv.verilator_command(perl, veri, ROOT, obj_dir, rtl_files, tb_file, top_module,
                               defines, threads, build_jobs)
    # Hash the actual design, headers and command. A failed build must invalidate reuse.
    key = hashlib.sha256(json.dumps(cmd).encode())
    for path in [*files, tb_file]:
        key.update(hashlib.sha256(path.read_bytes()).digest())
    stamp = build_dir / "build.sha256"
    exe = rv._find_sim_binary(obj_dir, top_module)
    if skip_compile and exe and stamp.is_file() and stamp.read_text() == key.hexdigest():
        print(f"[BUILD] Reusing {exe}")
        return exe, env
    stamp.unlink(missing_ok=True)
    print(f"[BUILD] Compiling {top_module} ({len(rtl_files) + 1} files, --threads {threads}, defines={defines})...")
    dt = run_cmd(build_dir, cmd, build_dir / "compile.log", env=env)
    exe = rv._find_sim_binary(obj_dir, top_module)
    if exe is None:
        raise FileNotFoundError(f"Compiled binary missing in {obj_dir}")
    stamp.write_text(key.hexdigest(), encoding="ascii")
    print(f"[BUILD] Ready in {dt:.2f}s -> {exe}")
    return exe, env


def decode(directory, bitstream):
    (directory / "decoded.yuv").unlink(missing_ok=True)
    run_cmd(directory, [TAPP_DEC, "-b", bitstream, "-o", "decoded.yuv", "-d", "10"],
            directory / "decoder.log")


def encode(sim, directory, case, fast, prefix):
    exe, env = sim
    for name in ("str_b_frame.bin", "hw_recon.yuv", "hw_recon_pre.yuv", "decoded.yuv", "decoder.log"):
        (directory / name).unlink(missing_ok=True)
    cmd = [exe, f"+ACTIVE_W={case.width}", f"+ACTIVE_H={case.height}", f"+FRAMES={case.frames}",
           f"+QP={case.qp}", f"+RT_FAST={int(fast)}",
           *(f"+HEX_{c.upper()}={prefix}_{c}.hex" for c in "yuv"),
           "+OUT_BIN=str_b_frame.bin", "+OUT_YUV=hw_recon.yuv", "+OUT_PRE_YUV=hw_recon_pre.yuv",
           *case.plusargs()]
    elapsed = run_cmd(directory, cmd, directory / "rtl.log", env)
    decode(directory, "str_b_frame.bin")
    return round(elapsed, 2)


def run_stream(case, folder, sim, reference):
    directory = folder / "streams" / case.name
    print(f"[{'RUN' if sim else 'SAVED'}] {case.name}", flush=True)
    elapsed = None
    if sim:
        directory.mkdir(parents=True, exist_ok=True)
        case.stage(directory)
        elapsed = encode(sim, directory, case, bool(case.pattern), "input")
    row = check_stream(directory, case)
    check_reference(case.name, row, reference[case.name])
    print(f"PASS {case.name}  {row['bytes']} bytes  SHA-256 matched  max_diff=0", flush=True)
    return dict(row, name=case.name, dims=f"{case.width}x{case.height}",
                sha12=row["stream_sha256"][:12], time_s=elapsed)


def stage_video(directory, case, prefix, reference):
    # The 15-frame fixture is longer than the short Foreman YUV in the repository.
    sizes = [case.width * case.height // divisor for divisor in (1, 4, 4)]
    planes = []
    for c, count in zip("yuv", sizes):
        source = ROOT / f"{prefix}_{c}.hex"
        dest = directory / f"in_{c}.hex"
        if not dest.is_file() or not dest.samefile(source):
            dest.unlink(missing_ok=True)
            try:
                os.link(source, dest)
            except OSError:
                shutil.copyfile(source, dest)
        if not reference:
            with source.open("r", encoding="ascii") as f:
                values = array("H", (int(v, 16) for v in islice(f, case.frames * count)))
            require(len(values) == case.frames * count, f"{source}: truncated input")
            planes.append(values)
    if not reference:
        with (directory / "input_full.yuv").open("wb") as out:
            for frame in range(case.frames):
                for plane, count in zip(planes, sizes):
                    plane[frame * count:(frame + 1) * count].tofile(out)


def run_video(video, folder, sim):
    from calc_psnr_ssim import evaluate_yuv_sequence

    case, fast, prefix, reference = video
    directory = folder / "full_video" / case.name
    print(f"[{'RUN' if sim else 'SAVED'}] {case.name}", flush=True)
    elapsed = None
    if sim:
        directory.mkdir(parents=True, exist_ok=True)
        stage_video(directory, case, prefix, reference)
        elapsed = encode(sim, directory, case, fast, "in")
    data, _ = check_encode(directory)
    check_decoder(directory, case.frames)
    compare_reconstruction(directory, case.width, case.height, case.frames)
    source = ROOT / reference if reference else directory / "input_full.yuv"
    scores = evaluate_yuv_sequence(source, directory / "hw_recon.yuv", case.width, case.height,
                                   case.frames, bit_depth=10)
    require(scores["frames_evaluated"] == case.frames, f"{case.name}: incomplete PSNR measurement")
    row = dict(name=case.name, dims=f"{case.width}x{case.height}", frames=case.frames, rt_fast=int(fast),
               bytes=len(data), bitrate_kbps=round(len(data) * 8 * 30 / (case.frames * 1000), 2),
               max_diff=0, sim_s=elapsed)
    for plane in ("y", "u", "v", "yuv"):
        row[f"psnr_{plane}"] = round(scores[f"psnr_{plane}_avg"], 3)
    print(f"PASS {case.name}  {row['bitrate_kbps']} kbps  Y={row['psnr_y']} dB  max_diff=0")
    return row


def profile_defines(opts):
    return ("EXTENDED_PROFILE",) if opts.extended else ()


def run_axi(folder, opts, reference):
    if not opts.check_existing:
        exe, env = compile_verilator_tb(folder, "tb/tb_full_encoder/tb_runtime_resolution_axi.sv",
                                       "tb_runtime_resolution_axi", ("QUIET_SIM", *profile_defines(opts)),
                                       opts.threads, opts.build_jobs, opts.skip_compile)
        for index, case in enumerate(AXI_CASES, 1):
            directory = folder / f"seq{index}"
            directory.mkdir(parents=True, exist_ok=True)
            for name in ("out.bin", "decoded.yuv", "decoder.log"):
                (directory / name).unlink(missing_ok=True)
            case.stage(directory, "in")
        print("[RUN] AXI resolution changes", flush=True)
        run_cmd(folder, [exe], folder / "rtl.log", env)
    log = (folder / "rtl.log").read_text(errors="replace")
    require("[SUCCESS] ALL RUNTIME RESOLUTION AXI TESTS PASSED!" in log, f"{folder}: AXI test incomplete")

    rows = []
    for index, case in enumerate(AXI_CASES, 1):
        directory = folder / f"seq{index}"
        data = (directory / "out.bin").read_bytes()
        require(data, f"{directory}: empty bitstream")
        if not opts.check_existing:
            decode(directory, "out.bin")
        check_decoder(directory, case.frames, case.picture_hash)
        crop = 4 if case.name == "crop" else 0
        w, h = case.width - crop, case.height - crop
        decoded = read_yuv(directory / "decoded.yuv", w, h, case.frames)
        source = read_yuv(directory / "in.yuv", case.width, case.height, case.frames)
        row = dict(name=case.name, dimensions=[w, h], frames=case.frames, bytes=len(data),
                   stream_sha256=hashlib.sha256(data).hexdigest(), source_sha256=hashlib.sha256(source).hexdigest(),
                   reconstruction_sha256=hashlib.sha256(decoded).hexdigest())
        # The AXI bench only exports a bitstream. The cropped case has no Phase 6 baseline.
        if not crop:
            check_reference(case.name, row, {k: reference[case.name][k] for k in row if k != "name"})
        rows.append(row)
        print(f"PASS AXI sequence {index}  {case.name}  {w}x{h}  {case.frames} frames")
    return rows


def positive(value):
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("expected a positive integer")
    return number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--extended", action="store_true", help="Exercise v2 at its Main10 reset format")
    parser.add_argument("--list", action="store_true", help="list case names without running any tools")
    parser.add_argument("--units", action="store_true", help="run Icarus directed tests and IP SHA-256 comparison")
    parser.add_argument("--streams", action="store_true", help="run the complete Main10 conformance set")
    parser.add_argument("--case", action="append", choices=STREAMS, help="select a conformance stream (repeatable)")
    parser.add_argument("--full-video", action="store_true", help="run Foreman quality measurements")
    parser.add_argument("--axi-res", action="store_true", help="run back-to-back AXI resolution changes")
    parser.add_argument("--all", action="store_true", help="all three runtime groups (default)")
    parser.add_argument("--build-dir", type=Path, default=Path(os.environ.get("HEVC_VERIFY_BUILD_DIR", ROOT / "build_verilator")),
                        help="parent of build and result folders (HEVC_VERIFY_BUILD_DIR)")
    parser.add_argument("--jobs", type=positive, default=os.environ.get("HEVC_VERIFY_JOBS", "1"),
                        help="parallel conformance streams (HEVC_VERIFY_JOBS)")
    parser.add_argument("--threads", type=positive, default=os.environ.get("HEVC_SIM_THREADS"),
                        help="Verilator threads per simulation (HEVC_SIM_THREADS)")
    parser.add_argument("--build-jobs", type=positive, default=min(12, os.cpu_count() or 1), help="parallel C++ compiler jobs")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--skip-compile", action="store_true", help="reuse a matching build when possible")
    mode.add_argument("--check-existing", action="store_true", help="check saved outputs only, without writing any files")
    opts = parser.parse_args()
    if opts.list:
        for case in STREAMS.values():
            print(f"{case.name:14} {case.width}x{case.height}  {case.frames} frames  QP {case.qp}")
        print("Full video:", ", ".join(case.name for case, *_ in VIDEOS))
        print("AXI:", ", ".join(case.name for case in AXI_CASES))
        return
    if opts.units and opts.check_existing:
        parser.error("--units requires a fresh run")
    if opts.case and (opts.streams or opts.all):
        parser.error("use --case to select a subset or --streams for the entire set")
    if opts.all or not any((opts.units, opts.case, opts.streams, opts.full_video, opts.axi_res)):
        opts.streams = opts.full_video = opts.axi_res = True
    opts.threads = opts.threads or max(1, min(12, os.cpu_count() or 1) // opts.jobs)
    build = opts.build_dir.resolve()
    if opts.units:
        for script, args, variable, folder in (
            ("phase5_units.py", [], "PHASE5_BUILD", "phase5"),
            ("phase6_checks.py", ["--units"], "PHASE6_BUILD", "phase6"),
        ):
            subprocess.run([sys.executable, "-B", ROOT / "scripts" / script, *args], check=True,
                           env={**os.environ, variable: str(build / folder)}, cwd=ROOT)
        if not any((opts.case, opts.streams, opts.full_video, opts.axi_res)):
            return

    if opts.check_existing:
        print("[SAVED] Checking existing outputs only. No simulation or HM decode will run.")
    folder = build / "phase7_1080p"
    cases = list(STREAMS.values()) if opts.streams else [STREAMS[n] for n in dict.fromkeys(opts.case or [])]
    reference = json.loads(REFERENCE.read_text(encoding="utf-8"))["streams"] if cases or opts.axi_res else {}
    if opts.streams:
        require(STREAMS.keys() == reference.keys(), "Case names differ from the Phase 6 reference")
    sim = None
    if not opts.check_existing and not TAPP_DEC.is_file():
        raise FileNotFoundError(f"HM 18.0 decoder missing: {TAPP_DEC}")
    if not opts.check_existing and (cases or opts.full_video):
        sim = compile_verilator_tb(folder, "tb/tb_full_encoder/tb_b_frame_encoder.v", "tb_b_frame_encoder",
                                   (*ENCODER_DEFINES, *profile_defines(opts)), opts.threads, opts.build_jobs, opts.skip_compile)
    report = {}
    if cases:
        with ThreadPoolExecutor(opts.jobs) as pool:
            report["streams"] = list(pool.map(lambda c: run_stream(c, folder, sim, reference), cases))
    if opts.full_video:
        report["full_video"] = [run_video(video, folder, sim) for video in VIDEOS]
    if opts.axi_res:
        report["axi_res"] = run_axi(build / "phase7_axi_res", opts, reference)
    if not opts.check_existing:
        folder.mkdir(parents=True, exist_ok=True)
        output = folder / ("selected_report.json" if opts.case else "phase7_report.json")
        output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(f"Report saved to {output}")
    print("PASS", "saved results" if opts.check_existing else "fresh runs", {k: len(v) for k, v in report.items()})


if __name__ == "__main__":
    main()
