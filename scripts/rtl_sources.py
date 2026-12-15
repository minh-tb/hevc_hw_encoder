"""Read the ordered RTL inventory shared by the verification tools."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
FILELIST = Path("rtl/rtl_filelist.f")


def rtl_inventory(root=ROOT):
    """Include headers for IP parity and build dependencies, never as design units."""
    manifest = root / FILELIST
    paths = []
    names = set()
    for number, line in enumerate(manifest.read_text(encoding="utf-8-sig").splitlines(), 1):
        entry = line.partition("//")[0].strip()
        if not entry:
            continue
        if entry.startswith("+incdir+"):
            if not (root / entry[len("+incdir+"):]).is_dir():
                raise ValueError(f"{manifest}:{number}: invalid include directory {entry}")
            continue
        path = Path(entry)
        if (not path.parts or path.parts[0] != "rtl" or ".." in path.parts or path.suffix not in (".v", ".vh")
                or not (root / path).is_file()):
            raise ValueError(f"{manifest}:{number}: invalid or missing RTL file {entry}")
        if path.name.casefold() in names:
            raise ValueError(f"{manifest}:{number}: duplicate filename for flattened IP: {entry}")
        names.add(path.name.casefold())
        paths.append(root / path)

    actual = {p for p in (root / "rtl").rglob("*") if p.suffix in (".v", ".vh") and p.is_file()}
    unlisted = actual.difference(paths)
    if unlisted:
        raise ValueError(f"Missing from {manifest}: " + ", ".join(map(str, sorted(unlisted))))
    if not any(p.suffix == ".v" for p in paths):
        raise ValueError(f"No Verilog sources in {manifest}")
    return paths


def rtl_sources(root=ROOT):
    return [path for path in rtl_inventory(root) if path.suffix == ".v"]


def modelsim_sources():
    """Explicit sources avoid ModelSim reusing modules from an older library."""
    return ["rtl/common/parameter_pkg.vh", *(p.relative_to(ROOT).as_posix() for p in rtl_sources())]


def revision_sources(root):
    """Older git archives used by the BD-rate comparison predate rtl_filelist.f."""
    if root == ROOT or (root / FILELIST).exists():
        return rtl_sources(root)
    tcl = root / "synth/synth_vivado.tcl"
    match = re.search(r"set\s+rtl_files\s+\[list(.*?)\]", tcl.read_text(encoding="utf-8"), re.S)
    files = [root / name for name in re.findall(r'"([^"]+\.v)"', match[1])] if match else []
    if not files or not all(p.is_file() for p in files):
        raise ValueError(f"Missing or incomplete archived RTL list in {tcl}")
    return files


if __name__ == "__main__":
    for source in rtl_sources():
        print(source.relative_to(ROOT).as_posix())
