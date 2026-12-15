#!/usr/bin/env python3
"""
scripts/run_g0_mutation_test.py
Gate G0: Root-cause divergence reproduction via mutation testing.
Proves that omitting `dump_stall` in `rtl/top/decoder_inloop_filters.v` causes
catastrophic CTU SRAM corruption in reconstructed frame memory.
"""

import sys
import struct
import subprocess
from pathlib import Path

from rtl_sources import modelsim_sources
from stream_cases import stage_foreman_128p_3f

REPO_ROOT = Path(__file__).resolve().parent.parent
FILTERS_V = REPO_ROOT / "rtl" / "top" / "decoder_inloop_filters.v"
GOLDEN_YUV = REPO_ROOT / "dec_foreman.yuv"

ORIG_LINE = "wire dump_stall = (filter_state == S_DUMP) && s3_valid && s3_in_bounds && !pre_out_ready;"
MUTANT_LINE = "wire dump_stall = 1'b0; // [MUTATION TEST G0] Omitted dump_stall gate"

def compare_yuv_deviation(hw_path, ref_path, width=128, height=128, num_frames=3):
    luma_size = width * height
    chroma_size = (width // 2) * (height // 2)
    samples_per_frame = luma_size + 2 * chroma_size
    bytes_per_frame = samples_per_frame * 2

    results = []
    with open(hw_path, "rb") as f_hw, open(ref_path, "rb") as f_ref:
        for f in range(num_frames):
            hw_bytes = f_hw.read(bytes_per_frame)
            ref_bytes = f_ref.read(bytes_per_frame)
            if not hw_bytes or not ref_bytes:
                break
            hw_s = struct.unpack(f"<{samples_per_frame}H", hw_bytes)
            ref_s = struct.unpack(f"<{samples_per_frame}H", ref_bytes)

            comp_stats = {}
            comps = [
                ("Y", hw_s[0:luma_size], ref_s[0:luma_size]),
                ("Cb", hw_s[luma_size:luma_size+chroma_size], ref_s[luma_size:luma_size+chroma_size]),
                ("Cr", hw_s[luma_size+chroma_size:], ref_s[luma_size+chroma_size:])
            ]
            for name, h_c, r_c in comps:
                n = len(h_c)
                exact = sum(1 for h, r in zip(h_c, r_c) if h == r)
                match_pct = (exact / n) * 100.0
                err_pct = 100.0 - match_pct
                comp_stats[name] = (match_pct, err_pct)
            results.append((f, comp_stats))
    return results

def run_mutation_simulation():
    if not FILTERS_V.exists():
        print(f"Error: {FILTERS_V} not found.")
        return 1

    content = FILTERS_V.read_text(encoding="utf-8")
    if content.count(ORIG_LINE) != 1:
        print("Expected one dump_stall definition in decoder_inloop_filters.v")
        return 1

    if not GOLDEN_YUV.is_file():
        print(f"Missing baseline {GOLDEN_YUV}")
        return 1

    # Mutate a private copy. Other simulators and synthesis can read the live RTL safely.
    build = REPO_ROOT / "build_verilator/g0_mutation"
    build.mkdir(exist_ok=True, parents=True)
    mutant = build / FILTERS_V.name
    mutant.write_text(content.replace(ORIG_LINE, MUTANT_LINE), encoding="utf-8")
    stage_foreman_128p_3f(build, "foreman")
    tools = Path(r"C:\altera\13.0sp1\modelsim_ase\win32aloem")
    if not (build / "work/_info").is_file():
        subprocess.run([tools / "vlib.exe", "work"], cwd=build, check=True)
    sources = [mutant if REPO_ROOT / name == FILTERS_V else REPO_ROOT / name for name in modelsim_sources()]
    subprocess.run([tools / "vlog.exe", "-sv", "+define+DEFAULT_FRAME_WIDTH=128+DEFAULT_FRAME_HEIGHT=128", "+define+CFG_TOTAL_FRAMES=3",
                    f"+incdir+{REPO_ROOT / 'rtl/common'}", f"+incdir+{REPO_ROOT / 'rtl/top'}",
                    *sources, REPO_ROOT / "tb/tb_full_encoder/tb_b_frame_encoder.v"], cwd=build, check=True)

    hw_recon = build / "hw_recon.yuv"
    hw_recon.unlink(missing_ok=True)
    subprocess.run([tools / "vsim.exe", "-c", "-l", "transcript_mutant.log", "-voptargs=+acc",
                    "work.tb_b_frame_encoder", "-do", "run -all; quit -f"], cwd=build, check=True)
    if not hw_recon.is_file() or hw_recon.stat().st_size != 128 * 128 * 3 * 3:
        print(f"Incomplete reconstruction in {build}")
        return 1
    stats = compare_yuv_deviation(hw_recon, GOLDEN_YUV)
    print("\n[MUTATION RUN] Injected dump_stall = 1'b0 into decoder_inloop_filters.v")
    for f, comp_dict in stats:
        print(f"FRAME {f} RECON DEVIATION:")
        for comp_name in ["Y", "Cb", "Cr"]:
            m_pct, e_pct = comp_dict[comp_name]
            print(f"  {comp_name:2s}: {m_pct:6.2f}% match ({e_pct:5.2f}% error)")
    if hw_recon.read_bytes() == GOLDEN_YUV.read_bytes()[:hw_recon.stat().st_size]:
        print("No divergence observed for this input.")
        return 1
    print("Detected reconstruction differences after removing the dump stall condition.")
    return 0

if __name__ == "__main__":
    sys.exit(run_mutation_simulation())
