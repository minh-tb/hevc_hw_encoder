"""Check RExt tools across hierarchical prediction, segment and entropy boundaries."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re

from ccp_checks import activation as ccp_activation
from depth_checks import run_case
from hm_monochrome import decoder
from phase6_headers import check_segments, check_entries
from rdpcm_checks import activation as rdpcm_activation
from rtl_sources import ROOT
from stream_cases import Stream, STALLS
from stream_checks import check_decoder, check_encode, require
from verify import ENCODER_DEFINES, TAPP_DEC, compile_verilator_tb


def cases():
    items = []

    def add(chroma, depth, name, width, height, layout, lossless):
        wpp = 0 if layout >> 16 else 8
        mode = wpp | (2 if lossless else 0)
        flags = "+P5=1b" if lossless else "+P5=5f"
        pattern = "opposed" if chroma == 3 else "stripe"
        case = Stream(f"{name}_{('400','420','422','444')[chroma]}",
                      width, height, 3, 18, pattern, mode, layout, (flags, "+GOP=2", *STALLS))
        items.append((chroma, depth, case))

    for fmt in range(4):
        add(fmt, 8, "wpp", 128, 128, 0, False)
        add(fmt, 10, "dependent", 128, 128, 0x100, False)
        add(fmt, 12, "dependent", 128, 128, 0x100, True)
    for fmt in (2, 3):
        add(fmt, 10 if fmt == 2 else 12, "partial", 136, 136, 2, False)
        add(fmt, 12 if fmt == 2 else 8, "tiles", 256, 128, 0x01000000, True)
    return items


def watchdog_defines(case):
    # The two-reference B search uses four serial list pairs. Only the
    # partial-frame fixtures need more than the normal 2M cycles per pair.
    return ("CTU_WATCHDOG_LIMIT=4000000",) if (case.width, case.height) == (136, 136) else ()


def check_progress(log, case):
    count = ((case.width + 63)//64) * ((case.height + 63)//64)
    records = re.findall(r"^\[PROFILER\] Frame (\d+) CTU (\d+): Total=(\d+) cycles", log, re.M)
    expected = [(poc, idx) for poc in (0, 2, 1) for idx in range(count)]
    require([(int(p), int(i)) for p, i, _ in records] == expected, f"{case.name} CTU coverage")
    require("[STALL_WATCHDOG]" not in log, f"{case.name} stalled")
    limit = 16_000_000 if watchdog_defines(case) else 8_000_000
    for poc, idx, cycles in records:
        budget = limit if poc == "1" else 2_000_000
        require(0 < int(cycles) <= budget, f"{case.name} picture {poc} CTU {idx} over budget")
    return max(int(v) for _, _, v in records)


def check_trace(trace, case, chroma):
    """Cross-check the selected coding tools against the decoder's parsed syntax."""
    pictures = re.findall(r"^POC\s+(\d+)\s+TId:\s*(\d+)\s+\(\s*([IPB])-SLICE", trace, re.M)
    require(pictures == [("0", "0", "I"), ("2", "0", "P"), ("1", "1", "B")],
            f"{case.name} unexpected picture order or temporal IDs {pictures}")
    fields = re.findall(r"^parsed (\w+) = (\d+)$", trace, re.M)
    dependent = bool(case.layout & 0xff00)
    flags = {
        "sps_extension_present_flag": 1,
        "implicit_rdpcm_enabled_flag": 1,
        "explicit_rdpcm_enabled_flag": 1,
        "extended_precision_processing_flag": 0,
        "weighted_pred_flag": 1,
        "weighted_bipred_flag": 1,
        "dependent_slice_segments_enabled_flag": int(dependent),
        "entropy_coding_sync_enabled_flag": int(bool(case.mode & 8)),
        "tiles_enabled_flag": int(bool(case.layout >> 16)),
        "pps_extension_present_flag": int(chroma == 3),
    }
    for key, value in flags.items():
        require([v for k, v in fields if k == key] == [str(value)], f"{case.name} {key}")
    ccp = [v for k, v in fields if k == "cross_component_prediction_enabled_flag"]
    require(ccp == (["1"] if chroma == 3 else []), f"{case.name} CCP syntax")
    counts = [int(v) for k, v in fields if k == "num_entry_point_offsets"]
    require(counts and max(counts) == (0 if dependent else 1), f"{case.name} entry counts {counts}")


def verify_case(folder, chroma, depth, case, result):
    data, log = check_encode(folder)
    peak_cycles = check_progress(log, case)
    entries = check_decoder(folder, case.frames, collect_entries=True)
    with (folder / "decoder.log").open(errors="replace") as src:
        trace = "".join(line for line in src if line.startswith(("POC", "parsed ")))
    check_trace(trace, case, chroma)
    check_segments(data, case.frames, case.width, case.height, case.layout)
    check_entries(data, log, entries)
    counts = rdpcm_activation(log, "bypass" if case.exact else "skip")
    if chroma == 2:
        require(result["dual_422"] > 0, "missing paired 4:2:2 transforms")
    ccp = {}
    if chroma == 3:
        ccp = ccp_activation(log)
        require(ccp["pos"] and ccp["neg"], "missing signed CCP alphas")
    else:
        require(not re.search(r"^CCP ", log, re.M), "unexpected CCP activation")
    return dict(**result, width=case.width, height=case.height, chroma_idc=chroma,
                layout=case.layout, mode=case.mode, peak_ctu_cycles=peak_cycles, rdpcm=counts, ccp=ccp)


def run(root, jobs, build_jobs):
    require(__debug__, "Header assertions require Python without -O")
    folder = root / "rext"
    folder.mkdir(parents=True, exist_ok=True)
    report = folder / "results.json"
    report.unlink(missing_ok=True)
    mono = decoder(root, build_jobs)
    models = {}
    for options in dict.fromkeys(watchdog_defines(case) for _, _, case in cases()):
        build = root / ("partial_model" if options else "v2/phase7_1080p")
        models[options] = compile_verilator_tb(
            build, "tb/tb_full_encoder/tb_b_frame_encoder.v", "tb_b_frame_encoder",
            (*ENCODER_DEFINES, "EXTENDED_PROFILE", *options), 1, build_jobs, True)

    def encode(item):
        chroma, depth, case = item
        sim = models[watchdog_defines(case)]
        result = run_case(sim, folder, depth, case, chroma, TAPP_DEC if chroma else mono,
                          rdpcm=True, ccp=chroma == 3)
        return verify_case(folder / result["case"], chroma, depth, case, result)

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        # Start the more expensive pictures first. Publish in fixed case order.
        order = sorted(cases(), key=lambda t: t[2].width * t[2].height, reverse=True)
        done = {row["case"]: row for row in pool.map(encode, order)}
    rows = [done[f"{s.name}_{depth}"] for _, depth, s in cases()]
    report.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")
    print(f"PASS {len(rows)} RExt streams, {sum(r['frames'] for r in rows)} frames, "
          f"{sum(r['planar_bytes'] for r in rows)} bytes, max_diff=0")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build_verilator/integration_gate")
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--build-jobs", type=int, default=6)
    args = parser.parse_args()
    run(args.build_dir.resolve(), args.jobs, args.build_jobs)
