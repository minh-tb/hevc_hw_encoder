"""Freeze or check Main10 stream hashes and per-frame core cycles for both wrappers."""
import argparse
import csv
from hashlib import sha256
import json
from pathlib import Path
import tempfile
import re

from rtl_sources import ROOT
from stream_cases import STREAMS
from stream_checks import check_decoder
from verify import AXI_CASES, run_cmd

REFERENCE = ROOT / "docs/phase7a_main10.csv"


def frame_cycles(log, expected):
    # Both benches use #5 half-periods, with timestamps in ps. Exclude source loading.
    events = re.findall(r"^Time=(\d+): \[(CTU_RASTER|HEVC_TOP)\] "
                        r"(Frame started\.|sync_frame_done_pulse asserted!)", log, re.M)
    if len(events) != 2 * expected:
        raise ValueError(f"Expected {expected} complete frames, got {len(events)} events")
    counts = []
    for first, last in zip(events[::2], events[1::2]):
        cycles, remainder = divmod(int(last[0]) - int(first[0]), 10000)
        if (cycles < 1 or remainder or first[1] != "CTU_RASTER" or last[1] != "HEVC_TOP"):
            raise ValueError(f"Malformed frame interval {first} -> {last}")
        counts.append(cycles)
    return counts


def decode_again(workspace, payload, decoded, depth, frames, picture_hash=True):
    if workspace is None:
        return
    folder, decoder, scm = workspace
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        path = Path(tmp)
        run_cmd(path, [decoder, "-b", payload.resolve(), "-o", "decoded.yuv", "-d", depth],
                path / "decoder.log")
        check_decoder(path, frames, picture_hash, scm=scm)
        if (path / "decoded.yuv").read_bytes() != decoded:
            raise ValueError(f"Re-decode mismatch with {decoder}: {payload}")


def collect(build, workspace=None):
    with REFERENCE.open(encoding="utf-8-sig") as f:
        golden = list(csv.DictReader(f))
    if len(golden) != 40:
        raise ValueError("Incomplete Main10 reference")
    rows = []
    for profile in ("v1", "v2"):
        axi = build / profile / "phase7_axi_res"
        log = (axi / "rtl.log").read_text(errors="replace")
        if "[SUCCESS] ALL RUNTIME RESOLUTION AXI TESTS PASSED!" not in log:
            raise ValueError("Incomplete AXI run")
        intervals = frame_cycles(log, sum(c.frames for c in AXI_CASES))
        index = 0
        for item in golden:
            suite, case = item["suite"], item["case"]
            if suite == "axi_res":
                seq = AXI_CASES[index]
                index += 1
                if seq.name != case:
                    raise ValueError("AXI order changed")
                folder = axi / f"seq{index}"
                cycles = intervals[:seq.frames]
                intervals = intervals[seq.frames:]
                bitstream = folder / "out.bin"
            else:
                if suite == "legacy":
                    folder, frames = build / "legacy" / profile / case, 3
                elif suite == "streams":
                    folder = build / profile / "phase7_1080p/streams" / case
                    frames = STREAMS[case].frames
                else:
                    raise ValueError(f"Unknown suite {suite}")
                cycles = frame_cycles((folder / "rtl.log").read_text(errors="replace"), frames)
                bitstream = folder / "str_b_frame.bin"
            for path, key in ((bitstream, "stream_sha256"), (folder / "decoded.yuv", "reconstruction_sha256")):
                if sha256(path.read_bytes()).hexdigest() != item[key]:
                    raise ValueError(f"Changed output {path}")
            if suite != "axi_res" and (folder / "hw_recon.yuv").read_bytes() != (folder / "decoded.yuv").read_bytes():
                raise ValueError(f"HM reconstruction mismatch for {folder}")
            decode_again(workspace, bitstream, (folder / "decoded.yuv").read_bytes(), 10, len(cycles), False)
            rows.append(dict(profile=profile, suite=suite, case=case, cycles=cycles,
                             stream=item["stream_sha256"], recon=item["reconstruction_sha256"]))
        if intervals or index != len(AXI_CASES):
            raise ValueError("Incomplete AXI coverage")
    return rows


def format_rows(build, prior_integration=None, workspace=None):
    """Validate the saved RExt matrix directly against the checked-in 7B–7I digests."""
    from depth_checks import crop_case, crop_planar

    switches = build / "switch_matrix"
    intervals = frame_cycles((switches / "rtl.log").read_text(errors="replace"), 164)
    suites = (("b_depth", "depth", 15), ("c_mono", "mono", 18), ("d_chroma", "", 42),
              ("e_rdpcm", "rdpcm", 29), ("f_ccp", "ccp", 18), ("g_switches", "switch_matrix", 164),
              ("h_integration", "rext", 16), ("i_ceiling", "ceiling", 6))
    rows = []
    for name, suite, count in suites:
        with (ROOT / f"docs/phase7{name}.csv").open(encoding="utf-8-sig") as file:
            golden = list(csv.DictReader(file))
        if len(golden) != count:
            raise ValueError(f"Incomplete phase7{name} reference")
        for item in golden:
            case = item.get("case")
            profile = "v2"
            parent = build / suite
            if name == "d_chroma":
                parent /= item["chroma"]
            if suite == "rdpcm":
                parent /= item["sampling"]
            if suite == "switch_matrix":
                case = "seq" + item["sequence"]
            if suite == "ceiling":
                parent /= f'{item["width"]}x{item["height"]}'
                profile = case[:2]
            if suite == "rext" and prior_integration and not case.startswith("partial_"):
                # The 7I archive reran the two partial-CTU cases after its reference fix.
                parent = prior_integration / "rext"
            folder = parent / case
            wrapper = suite in ("switch_matrix", "ceiling")
            binary = folder / ("out.bin" if wrapper else "str_b_frame.bin")
            decoded = (folder / "decoded.yuv").read_bytes()
            if (len(decoded) != int(item["planar_bytes"])
                    or sha256(binary.read_bytes()).hexdigest() != item["stream_sha256"]
                    or sha256(decoded).hexdigest() != item["recon_sha256"]):
                raise ValueError(f"Stream or reconstructed pixels changed in {folder}")
            if not wrapper:
                recon = (folder / "hw_recon.yuv").read_bytes()
                if case.startswith("crop_"):
                    chroma = {"mono": 0, "422": 2, "444": 3}[parent.name]
                    shape = crop_case(chroma)
                    recon = crop_planar(recon, 1 if item["depth"] == "8" else 2,
                                        shape.width, shape.height, 6 if chroma == 2 else 3, 5, chroma)
                if recon != decoded:
                    raise ValueError(f"RTL/HM pixel mismatch in {folder}")
            if suite == "switch_matrix":
                cycles = [intervals[int(item["sequence"]) - 1]]
            else:
                cycles = frame_cycles((folder / "rtl.log").read_text(errors="replace"),
                                      int(item.get("frames", 1)))
            depth = int(item["depth"]) if "depth" in item else (12 if case.endswith("_0b") else 10)
            decode_again(workspace, binary, decoded, depth, len(cycles))
            rows.append(dict(profile=profile, suite=name, case=parent.name + "/" + case,
                             cycles=cycles, stream=item["stream_sha256"], recon=item["recon_sha256"]))
        print(f"PASS {name} {count} streams")
    return rows


def compare_rows(reference, candidate, *, rebaseline_v2=False):
    if len(reference) != len(candidate) or not reference:
        raise ValueError("Different or missing regression cases")
    for before, after in zip(reference, candidate):
        expected = before.copy()
        if rebaseline_v2 and before["profile"] == "v2":
            if len(before["cycles"]) != len(after["cycles"]):
                raise ValueError("Changed v2 frame count")
            expected["cycles"] = after["cycles"]
        if expected != after:
            raise ValueError(f"Regression: {before} -> {after}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build", type=Path)
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--save", type=Path)
    parser.add_argument("--rebaseline-v2", action="store_true", help="8B only, allow v2 latency changes")
    parser.add_argument("--formats", action="store_true", help="Also check 7B–7I and capture per-frame cycles")
    parser.add_argument("--prior-integration", type=Path, help="7H archive for the initial 7I capture only")
    decoders = parser.add_mutually_exclusive_group()
    decoders.add_argument("--redecode", type=Path,
                          help="Build a separate monochrome-safe HM decoder here and re-decode every stream")
    decoders.add_argument("--scm-decoder", type=Path,
                          help="Re-decode every stream independently with this stock HM-16.21+SCM-8.8 executable")
    args = parser.parse_args()
    if args.prior_integration and (not args.formats or args.reference):
        parser.error("Use --prior-integration for the initial --formats capture only")
    if not (args.reference or args.save) or (args.rebaseline_v2 and not args.reference):
        parser.error("Provide --reference for comparison, or --save for initial capture")
    workspace = None
    if args.redecode:
        from hm_monochrome import decoder
        folder = args.redecode.resolve()
        if folder.is_relative_to(ROOT):
            parser.error("Use a decoder directory outside the checkout")
        folder.mkdir(parents=True, exist_ok=True)
        workspace = (folder, decoder(folder, 3), False)
    elif args.scm_decoder:
        if not args.scm_decoder.is_file():
            parser.error("Expected the path to the SCM decoder executable")
        workspace = (None, args.scm_decoder.resolve(), True)
    rows = collect(args.build, workspace)
    if args.formats:
        rows.extend(format_rows(args.build, args.prior_integration, workspace))
    if args.reference:
        baseline = json.loads(args.reference.read_text())
        if not args.formats:
            baseline = [r for r in baseline if r["suite"] in {"legacy", "streams", "axi_res"}]
        compare_rows(baseline, rows, rebaseline_v2=args.rebaseline_v2)
    if args.save:
        with args.save.open("x", encoding="utf8") as out:
            out.write("[\n" + ",\n".join(json.dumps(row) for row in rows) + "\n]\n")
    if workspace:
        print(f"PASS byte-exact re-decode with {workspace[1]}")
    print(f"PASS {len(rows)} runs, {sum(len(r['cycles']) for r in rows)} frame intervals")


if __name__ == "__main__":
    main()
