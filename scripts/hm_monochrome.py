"""Build the local HM decoder with a component-safe pre-filter debug dump."""
from pathlib import Path
import shutil

from rtl_sources import ROOT
from verify import TAPP_DEC, run_cmd


def decoder(build, jobs):
    """Leave the installed decoder and all HM decoding code untouched."""
    source = ROOT / "HM"
    dump = Path("source/Lib/TLibDecoder/TDecGop.cpp")
    original = (source / dump).read_bytes()
    marker = b'rec_before_filter.yuv'
    if marker not in original:
        return TAPP_DEC
    loop = b'for (Int comp = 0; comp < 3; comp++)'
    guard = b'for (UInt comp = 0; comp < picYuv->getNumberValidComponents(); comp++)'
    if guard in original:
        return TAPP_DEC
    if original.count(loop) != 1 or original.index(loop) < original.index(marker):
        raise ValueError("Check the local HM pre-filter dump before running monochrome")
    build.mkdir(parents=True, exist_ok=True)
    stage = build / "hm_src"
    for name in ("source", "cmake", "compat"):
        shutil.copytree(source / name, stage / name, dirs_exist_ok=True)
    shutil.copy2(source / "CMakeLists.txt", stage)
    (stage / dump).write_bytes(original.replace(loop, guard))
    obj = build / "hm_obj"
    run_cmd(build, ["cmake", "-S", stage, "-B", obj, "-G", "MinGW Makefiles",
                    "-DCMAKE_BUILD_TYPE=Release"], build / "hm_configure.log")
    run_cmd(build, ["cmake", "--build", obj, "--target", "TAppDecoder", "--parallel", jobs],
            build / "hm_build.log")
    matches = list(stage.rglob("TAppDecoder.exe"))
    if len(matches) != 1:
        raise FileNotFoundError(f"Expected one HM decoder, found {matches}")
    return matches[0]
