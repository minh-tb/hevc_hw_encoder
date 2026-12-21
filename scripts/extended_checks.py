"""Directed format and layout tests, source hygiene and v1/v2 reset parity."""
import argparse
import csv
import json
import re
import shutil
import tempfile
from pathlib import Path
from types import SimpleNamespace

from check_hm_12bit import probe
from phase6_checks import mirror, reference
from rtl_sources import ROOT, rtl_sources
from stream_cases import STREAMS
from unit_runner import run, check
from verify import REFERENCE, run_axi, run_stream


def check_design():
    sources = rtl_sources()
    for path in sources:
        text = re.sub(r"//[^\n]*|/\*.*?\*/", "", path.read_text(encoding="utf-8-sig"), flags=re.S)
        modules = re.findall(r"^\s*module\s+(\w+)", text, re.M)
        if modules != [path.stem]:
            raise ValueError(f"{path}: expected a single matching module, got {modules}")
        name = re.search(r"\b(?:\w+_)?phase_?\d+\w*", text, re.I)
        if name:
            raise ValueError(f"{path}: development identifier {name.group()}")
    print(f"PASS {len(sources)} modules with matching filenames")
    mirror(False)


def directed(build):
    build.mkdir(parents=True, exist_ok=True)
    sources = [path.relative_to(ROOT) for path in rtl_sources()]
    both = ("EXTENDED=0", "EXTENDED=1")
    lanes = ("W=10", "W=12")
    depths = ("W=8", "W=10", "W=12")
    formats = tuple(f"{mode},FORMAT={fmt}" for fmt in range(4) for mode in depths)
    benches = {
        "tb_cabac/tb_pcm_sample_count": (None,),
        "tb_full_encoder/tb_mono_control": (None,),
        "tb_full_encoder/tb_mono_slice": (None, "IBC=1"),
        "tb_cabac/tb_palette_flag": (None,),
        "tb_cabac/tb_mono_pred": (None,),
        "tb_axi_top/tb_video_format": (None,),
        "tb_frame_store/tb_ibc_probe": (None,),
        "tb_intra_pred/tb_palette_escape": (None,),
        "tb_intra_pred/tb_palette_predictor": (None,),
        "tb_intra_pred/tb_palette_dictionary": (None,),
        "tb_intra_pred/tb_palette_trial": (None,),
        "tb_cabac/tb_palette_header": (None,),
        "tb_inloop_filters/tb_sample_protection": (None,),
        "tb_cabac/tb_palette_binarizer": (None,),
        "tb_cabac/tb_syntax_palette": (None,),
        "tb_intra_pred/tb_palette_cost": (None,),
        "tb_inter_pred/tb_ibc_vector": (None,),
        "tb_inter_pred/tb_ibc_prediction": (None,),
        "tb_inter_pred/tb_ibc_amvp": (None,),
        "tb_inter_pred/tb_ibc_trial": (None,),
        "tb_inter_pred/tb_ibc_temporal": (None,),
        "tb_inter_pred/tb_ibc_deblock": (None,),
        "tb_inter_pred/tb_ibc_lists": (None,),
        "tb_inter_pred/tb_bipred_restriction": (None,),
        "tb_inter_pred/tb_ibc_ref_idx": (None,),
        "tb_frame_store/tb_axi_word_arbiter": (None,),
        "tb_frame_store/tb_ibc_directory": (None,),
        "tb_frame_store/tb_ibc_surface": (None,),
        "tb_frame_store/tb_frame_read_lanes": (*lanes, "W=12,FORMAT=2", "W=12,FORMAT=3"),
        "tb_mc_window_fetch/tb_mc_chroma_window": (None,),
        "tb_full_encoder/tb_chroma_motion": (None,),
        "tb_full_encoder/tb_source_reorder": both,
        "tb_full_encoder/tb_intra_reference_reset": (None,),
        "tb_full_encoder/tb_intra_reference_tail": both,
        "tb_cabac/tb_phase6_entries": both,
        "tb_cabac/tb_phase6_records": lanes,
        "tb_cabac/tb_packed_records": (None,),
        "tb_cabac/tb_chroma_cbf": (None,),
        "tb_cabac/tb_coeff_planes": (None,),
        "tb_transform/tb_chroma_transform_walk": (None,),
        "tb_cabac/tb_phase6_dense": ("FULL_CHROMA=1",),
        "tb_cabac/tb_phase6_pcm": formats,
        "tb_cabac/tb_phase6_budget": formats,
        "tb_cabac/tb_cu_bypass_pcm_policy": formats,
        "tb_cabac/tb_pcm_planes": (None,),
        "tb_full_encoder/tb_chroma_control": (None,),
        "tb_full_encoder/tb_chroma_schedule": (None,),
        "tb_full_encoder/tb_chroma_samples": (None,),
        "tb_full_encoder/tb_chroma_angles": (None,),
        "tb_cabac/tb_chroma_pred": (None,),
        "tb_intra_pred_top/tb_chroma_filter": (None,),
        "tb_cabac/tb_depth_headers": tuple(
            f"FORMAT={f},RDPCM={r}" for f in range(4) for r in (0, 1)) + tuple(
            f"FORMAT=3,CCP=1,RDPCM={r},TS={t}" for r in (0, 1) for t in (0, 1)) + tuple(
            f"FORMAT={f},RDPCM={r},IBC={s & 1},PALETTE={s >> 1},CCP={ccp},TS={ts}"
            for f in (0, 1, 3) for r in (0, 1) for s in (1, 2, 3)
            for ccp in range(2 if f == 3 else 1) for ts in range(2 if ccp else 1)),
        "tb_transform/tb_ccp_luma_store": (None,),
        "tb_transform/tb_ccp_residual": (None,),
        "tb_cabac/tb_ccp_syntax": (None,),
        "tb_cabac/tb_rdpcm_syntax": (None,),
        "tb_ctx_model_store/tb_rdpcm_contexts": (None,),
        "tb_transform/tb_rdpcm_select": (None,),
        "tb_transform/tb_rdpcm_pair": (None,),
        "tb_transform/tb_rdpcm_skip": (None,),
        "tb_transform/tb_transpose_ram": (None,),
        "tb_dct_top/tb_dct_transpose": (None,),
        "tb_hpel_filter_luma/tb_fme_luma_filter": (None,),
        "tb_inter_pred/tb_fme_search": (None,),
        "tb_full_encoder/tb_wp_frame": (None,),
        "tb_dct_top/tb_rdpcm_dct": (None,),
        "tb_full_encoder/tb_chroma_groups": (None,),
        "tb_frame_store/tb_depth_checksum": tuple(f"FORMAT={f}" for f in range(4)),
        "tb_quant/tb_quant_parameters": (None,),
        "tb_quant/tb_depth_quant": (None,),
        "tb_transform/tb_depth_transform": (None,),
        "tb_recon_unit/tb_recon_writes": (None,),
        "tb_recon_unit/tb_depth_recon": (None,),
        "tb_intra_pred_top/tb_depth_intra": ("BYPASS_RDPCM=0", "BYPASS_RDPCM=1"),
        "tb_intra_rmd/tb_depth_satd": (None,),
        "tb_deblock/tb_depth_deblock": (None,),
        "tb_sao_top/tb_depth_sao": (None, "MONO=1", "FORMAT=2", "FORMAT=3"),
        "tb_deblock/tb_chroma_edges": (None,),
        "tb_mc_unit/tb_depth_cache": lanes,
        "tb_mc_unit/tb_depth_interpolation": (None,),
        "tb_mc_unit/tb_depth_sad": (None,),
        "tb_full_encoder/tb_phase5_weight": depths,
    }
    for path, modes in benches.items():
        bench = Path("tb") / f"{path}.sv"
        for mode in modes:
            params = [] if mode is None else [f"-P{bench.stem}.{p}" for p in mode.split(",")]
            name = bench.stem if mode is None else f"{bench.stem}_{mode.replace('=', '').replace(',', '_')}"
            exe = build / f"{name}.vvp"
            run(["iverilog", "-g2012", "-Irtl/common", "-Irtl/top", "-s", bench.stem,
                 *params, "-o", exe, *sources, bench])
            check(build / f"{name}.log", run(["vvp", exe]))
    # These testbenches use SystemVerilog features requiring ModelSim.
    ms_tests = [
        ("tb_intra_rmd/tb_intra_rmd_35mode", (10, 12), "ALL 5 TESTS PASSED"),
        ("tb_sao_top/tb_inloop_full_eo_merge", (8, 10, 12), "PASS full-frame"),
        ("tb_db_filter_chroma/tb_db_filter_chroma", (None,), "PASSED (5004 tests)"),
        ("tb_db_filter_luma/tb_db_filter_luma", (None,), "ALL 10000 TESTS PASSED"),
        ("tb_deblock/tb_deblock", (None,), "Cross-CTU boundary filtering verified"),
        ("tb_inloop_filters/tb_inloop_filters", (None,), "ALL 1 CTUs PASSED"),
        ("tb_mc_unit/tb_mc_unit", (None,), "ALL 10000 TESTS PASSED"),
    ]
    fixtures = {
        "tb_db_filter_luma": ("db_luma_tv.txt",),
        "tb_deblock": ("deblock_in.dat", "deblock_out_golden.dat"),
        "tb_inloop_filters": ("deblock_in.dat", "deblock_out_golden.dat", "sao_out_golden.dat"),
        "tb_mc_unit": ("mc_tv.txt",),
    }
    with tempfile.TemporaryDirectory(dir=build) as temp:
        run(["vlib", "work"], cwd=temp)
        run(["vlog", "-sv", f"+incdir+{ROOT / 'rtl/common'}",
             *rtl_sources(), *(ROOT / f"tb/{path}.sv" for path, _, _ in ms_tests)], cwd=temp)
        for path, widths, marker in ms_tests:
            name = Path(path).name
            for fixture in fixtures.get(name, ()):
                shutil.copyfile(ROOT / "tb" / Path(path).parent / fixture, Path(temp) / fixture)
            modes = [(w, 1) for w in widths]
            if name == "tb_inloop_full_eo_merge":
                modes.extend((w, fmt) for fmt in (0, 2, 3) for w in widths)
            for width, fmt in modes:
                args = [] if width is None else [f"-gW={width}"]
                label = name if width is None else f"{name}_W{width}"
                if fmt == 0:
                    args.append("-gMONO=1")
                    label += "_MONO1"
                elif fmt > 1:
                    args.append(f"-gFORMAT={fmt}")
                    label += f"_FORMAT{fmt}"
                output = run(["vsim", "-c", "-quiet", "-do", "run -all; quit -f",
                              *args, name], cwd=temp)
                check(build / f"{label}.log", output)
                if marker not in output:
                    raise RuntimeError(f"Incomplete simulation of {label}")
    with tempfile.TemporaryDirectory() as tmp:
        probe(Path(tmp))


def check_profile(folder, top, extended):
    # Reject a v1 run accidentally repeated in the v2 output directory.
    metadata = folder / "obj_dir" / f"V{top}__verFiles.dat"
    command = next((line for line in metadata.read_text(encoding="utf-8").splitlines()
                    if line.startswith("C ")), "")
    if not command or ("-DEXTENDED_PROFILE" in command.split()) != extended:
        raise ValueError(f"Wrong or missing compiled profile in {metadata}")


def check_baseline(streams, axi, baseline=ROOT / "docs/phase7a_main10.csv"):
    # The cropped AXI sequence has no Phase 6 golden. Pin both wrappers to
    # the same archived bytes so identical regressions cannot pass parity.
    with baseline.open(newline="", encoding="utf-8-sig") as f:
        rows = [r for r in csv.DictReader(f) if r["suite"] != "legacy"]
    expected = {(r["suite"], r["case"]): r for r in rows}
    if len(expected) != len(rows):
        raise ValueError("Duplicate Main10 baseline case")
    for suite, results in (("streams", streams), ("axi_res", axi)):
        for actual in results:
            key = suite, actual["name"]
            row = expected.pop(key, None)
            if row is None:
                raise ValueError(f"Unexpected or duplicate Main10 result {key}")
            for field in ("source_sha256", "stream_sha256", "reconstruction_sha256"):
                if not row[field] or actual[field] != row[field]:
                    raise ValueError(f"{key} changed {field}")
            if actual["bytes"] != int(row["stream_bytes"]):
                raise ValueError(f"{key} changed coded length")
    if expected:
        raise ValueError(f"Missing Main10 results {list(expected)}")


def compare(build):
    reports = []
    for profile in ("v1", "v2"):
        # Rehash every input, output, decoder and RTL reconstruction, even
        # when a previous invocation has already emitted a summary.
        folder = build / profile
        for location in (build / "legacy" / profile, folder / "phase7_1080p"):
            check_profile(location, "tb_b_frame_encoder", profile == "v2")
        check_profile(folder / "phase7_axi_res", "tb_runtime_resolution_axi", profile == "v2")
        reference(build / "legacy" / profile)
        expected = json.loads(REFERENCE.read_text(encoding="utf-8"))["streams"]
        streams = [run_stream(case, folder / "phase7_1080p", None, expected)
                   for case in STREAMS.values()]
        axi = run_axi(folder / "phase7_axi_res", SimpleNamespace(check_existing=True), expected)
        if len(streams) != 17 or len(axi) != 4:
            raise ValueError(f"Incomplete reset regression: {profile}")
        check_baseline(streams, axi)
        reports.append((streams, axi))
    if reports[0] != reports[1]:
        raise ValueError("v1 and v2 Main10 hashes differ")
    print("PASS v1/v2 Main10 parity, 19 legacy + 17 conformance + 4 AXI sequences")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/extended_gate")
    parser.add_argument("--compare", action="store_true", help="Check both sets of saved HM runs")
    args = parser.parse_args()
    check_design()
    if args.compare:
        compare(args.build_dir.resolve())
    else:
        directed(args.build_dir.resolve() / "directed")


if __name__ == "__main__":
    main()
