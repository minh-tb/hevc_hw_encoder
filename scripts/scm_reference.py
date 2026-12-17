"""Build a pinned SCM outside the checkout and generate decoded SCC reference traces."""
import argparse
from array import array
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile

from rtl_sources import ROOT

TAG = "HM-16.21+SCM-8.8"
COMMIT = "f9f83a027b4bc33b60ebac4ed72a00d3fe2a6d93"
# Instrument only the decoder in an exported copy. Count each list hit per PU.
CU_TRACE = r"""
  TComDataCU *leaf = m_ppcCU[uiDepth];
  if (leaf->isIntra(0)) {
    if (leaf->getPaletteModeFlag(0))
      fprintf(stderr, "SCC PLT %d\n", leaf->getSlice()->getPOC());
  } else {
    for (UInt part=0; part<leaf->getNumPartitions(); ++part) {
      UInt addr; Int width, height;
      leaf->getPartIndexAndSize(part, addr, width, height);
      for (Int list=0; list<2; ++list) {
        if (!(leaf->getInterDir(addr) & (1<<list))) continue;
        RefPicList lx = RefPicList(list);
        Int idx = leaf->getCUMvField(lx)->getRefIdx(addr);
        if (idx >= 0 && leaf->getSlice()->getRefPic(lx, idx)->getPOC() == leaf->getSlice()->getPOC())
          fprintf(stderr, "SCC IBC %d\n", leaf->getSlice()->getPOC());
      }
    }
  }
"""


def instrument(directory):
    cu = directory / "TDecCu.cpp"
    text = cu.read_text(encoding="utf8")
    marker = "  switch( m_ppcCU[uiDepth]->getPredictionMode(0) )"
    if text.count(marker) != 1:
        raise ValueError("Unexpected SCM reconstruction entry point")
    cu.write_text(text.replace(marker, CU_TRACE + marker), encoding="utf8")
    cabac = directory / "TDecBinCoderCABAC.cpp"
    text = cabac.read_text(encoding="utf8")
    # The two early returns delegate to decodeAlignedBinsEP, which logs the bins itself.
    for method, kind, length, value in (
        ("decodeBin", "C", "1", "ruiBin"),
        ("decodeBinEP", "E", "1", "ruiBin"),
        ("decodeBinsEP", "E", "numBins", "ruiBin"),
        ("decodeAlignedBinsEP", "E", "numBins", "ruiBins"),
        ("decodeBinTrm", "T", "1", "ruiBin"),
    ):
        start = text.index("\n{", text.index("TDecBinCABAC::" + method + "(")) + 2
        end = text.index("\n}", start)
        ctx = "2*rcCtxModel.getState()+rcCtxModel.getMps()" if kind == "C" else "0"
        pre = f"\n  const unsigned traceCount = {length}, traceState = {ctx};"
        post = (f'\n  fprintf(stderr, "CAB {kind} %u %u %u\\n", traceCount, '
                f'unsigned({value}), traceState);')
        text = text[:start] + pre + text[start:end] + post + text[end:]
    cabac.write_text(text, encoding="utf8")


def build(folder, jobs):
    source = folder / "source"
    if source.exists():
        raise ValueError("Use a fresh reference directory for --build")
    git = ["git", "-C", ROOT / "HM"]
    revision = subprocess.check_output([*git, "rev-parse", TAG + "^{commit}"], text=True).strip()
    if revision != COMMIT:
        raise ValueError(f"Unexpected {TAG} revision {revision}")
    archive = folder / "scm.tar"
    subprocess.run([*git, "archive", "--format=tar", "-o", archive, revision], check=True)
    with tarfile.open(archive) as files:
        files.extractall(source, filter="data")
    instrument(source / "source/Lib/TLibDecoder")
    obj = folder / "build"
    # Older SCM uses -Werror on GCC. Keep compiler diagnostics visible on GCC 14.
    warnings = ("deprecated-copy array-bounds stringop-overflow maybe-uninitialized "
                "uninitialized dangling-pointer format-overflow class-memaccess stringop-overread")
    flags = "-DRExt__HIGH_BIT_DEPTH_SUPPORT=1 " + " ".join("-Wno-error=" + w for w in warnings.split())
    subprocess.run(["cmake", "-S", source, "-B", obj, "-G", "MinGW Makefiles",
                    "-DCMAKE_POLICY_VERSION_MINIMUM=3.5", "-DCMAKE_BUILD_TYPE=Release",
                    "-DCMAKE_CXX_FLAGS=" + flags], check=True)
    subprocess.run(["cmake", "--build", obj, "--parallel", str(jobs), "--target",
                    "TAppDecoder", "TAppEncoder"], check=True)
    (folder / "revision").write_text(revision)


def screen(frames, chroma, depth):
    """Repeated textured tiles and sharp four-colour regions, translated per frame."""
    samples = array("B" if depth == 8 else "H")
    for frame in range(frames):
        for plane in range(1 if chroma == 400 else 3):
            scale = 2 if chroma == 420 and plane else 1
            for y in range(0, 128, scale):
                for x in range(0, 128, scale):
                    u, v = (x + 4 * frame) % 32, y % 32
                    if y < 64:
                        value = 16 + 56 * ((u // 3 ^ v // 5 ^ plane) & 3)
                    else:
                        value = 16 + ((37*u + 91*v + 3*u*v + 83*plane) % 220)
                    samples.append(value << (depth - 8))
    if sys.byteorder != "little" and depth > 8:
        samples.byteswap()
    return samples.tobytes()


def trace_counts(log):
    result = dict(ibc=0, palette=0, regular=0, bypass=0, trm=0)
    for line in log.splitlines():
        if line.startswith("SCC "):
            _, mode, poc = line.split()
            int(poc)
            result[{"IBC": "ibc", "PLT": "palette"}[mode]] += 1
        if line.startswith("CAB "):
            _, kind, width, val, state = line.split()
            width, val, state = int(width), int(val), int(state)
            # SCM calls decodeBinsEP with a zero width for a one-value alphabet.
            if kind == "E" and (width, val, state) == (0, 0, 0):
                continue
            if not (1 <= width <= (32 if kind == "E" else 1) and 0 <= val < (1 << width)
                    and 0 <= state <= (127 if kind == "C" else 0)):
                raise ValueError(f"Malformed CABAC event {line}")
            result[{"C": "regular", "E": "bypass", "T": "trm"}[kind]] += width
    if not all(result[k] for k in ("regular", "bypass", "trm")):
        raise ValueError("Incomplete CABAC trace")
    return result


def compare(recon, decoded, size):
    if len(recon) != size or len(decoded) != size:
        raise ValueError(f"Expected {size} bytes, got {len(recon)} and {len(decoded)}")
    if recon != decoded:
        raise ValueError("Decoder reconstruction differs from encoder")


def fixture(folder, encoder, decoder, config, chroma, depth, frames, *, stock=None):
    name = f"{config}_{chroma}_{depth}"
    case = folder / name
    case.mkdir(exist_ok=True)
    raw = screen(frames, chroma, depth)
    (case / "input.yuv").write_bytes(raw)
    for item in ("out.bin", "recon.yuv", "decoded.yuv"):
        (case / item).unlink(missing_ok=True)
    cfg = folder / f"source/cfg/encoder_{config}_main_scc.cfg"
    cmd = [encoder, "-c", cfg, "-i", "input.yuv", "-b", "out.bin", "-o", "recon.yuv",
           "-wdt", "128", "-hgt", "128", "-fr", "30", "-f", str(frames), "-q", "27",
           f"--InputChromaFormat={chroma}", f"--InputBitDepth={depth}", f"--InternalBitDepth={depth}",
           f"--OutputBitDepth={depth}", "--SEIDecodedPictureHash=1", "--ColourTransform=0"]
    with (case / "encoder.log").open("wb") as out:
        subprocess.run(cmd, cwd=case, stdout=out, stderr=out, check=True)
    with (case / "decoder.log").open("wb") as out, (case / "bins.txt").open("wb") as trace:
        subprocess.run([decoder, "-b", "out.bin", "-o", "decoded.yuv", "-d", str(depth)],
                       cwd=case, stdout=out, stderr=trace, check=True)
    decoded = (case / "decoded.yuv").read_bytes()
    compare((case / "recon.yuv").read_bytes(), decoded, len(raw))
    log = (case / "decoder.log").read_text()
    if len(re.findall(r"^POC\s+.*\(OK\)", log, re.M)) != frames:
        raise ValueError(f"Missing picture checksums for {name}")
    if stock:
        check = case / "independent.yuv"
        check.unlink(missing_ok=True)
        with (case / "independent.log").open("wb") as out:
            subprocess.run([stock, "-b", "out.bin", "-o", check.name, "-d", str(depth)],
                           cwd=case, stdout=out, stderr=out, check=True)
        compare(decoded, check.read_bytes(), len(raw))
    counts = trace_counts((case / "bins.txt").read_text())
    if not counts["ibc"] or not counts["palette"]:
        raise ValueError(f"No SCC activation in {name}: {counts}")
    print("PASS", name, frames, "pictures", len(decoded), "bytes max_diff=0", counts, flush=True)
    hashes = {n: sha256((case / n).read_bytes()).hexdigest()
              for n in ("input.yuv", "out.bin", "decoded.yuv", "bins.txt")}
    return dict(name=name, frames=frames, bytes=len(decoded), sha256=hashes, **counts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--jobs", type=int, default=6)
    parser.add_argument("--build", action="store_true")
    parser.add_argument("--stock", type=Path, help="Cross-check with an uninstrumented SCM decoder")
    parser.add_argument("--check", type=Path, help="Compare all activations and SHA-256s against the reference")
    args = parser.parse_args()
    folder = args.directory.resolve()
    if folder.is_relative_to(ROOT) or args.jobs <= 0:
        parser.error("Choose a directory outside the checkout and a positive job count")
    folder.mkdir(parents=True, exist_ok=True)
    if args.build:
        build(folder, args.jobs)
    if (folder / "revision").read_text() != COMMIT:
        raise ValueError("Unexpected SCM version")
    encoder, = (folder / "source/bin").rglob("TAppEncoder.exe")
    decoder, = (folder / "source/bin").rglob("TAppDecoder.exe")
    report = folder / "reference.json"
    if args.check and args.check.resolve() == report:
        parser.error("Use an independent reference file for --check")
    report.unlink(missing_ok=True)
    cases = [("intra", chroma, depth, 1) for chroma in (400, 420, 444) for depth in (8, 10)]
    cases.extend([("lowdelay", 420, 10, 5), ("randomaccess", 444, 8, 17)])
    stock = args.stock.resolve() if args.stock else None
    results = [fixture(folder, encoder, decoder, *case, stock=stock) for case in cases]
    evidence = dict(commit=COMMIT, cases=results)
    if args.check and evidence != json.loads(args.check.read_text()):
        raise ValueError(f"SCM output differs from {args.check}")
    report.write_text(json.dumps(evidence, indent=2) + "\n")


if __name__ == "__main__":
    main()
