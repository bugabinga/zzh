"""Pack the clients CI tested: release.py VERSION CLIENTS ZIG_LIB OUTPUT."""

import gzip
import hashlib
import io
import re
import sys
import tarfile
import zipfile
from pathlib import Path

from live import ROOT


def notices(lib):
    # Every client embeds the macOS and BSD helpers, hence their startup code.
    seen = {(lib / "libc/freebsd/COPYRIGHT").read_bytes().strip(): None}
    for system in ("freebsd", "netbsd", "openbsd"):
        for path in sorted((lib / "libc" / system / "lib/csu").rglob("*")):
            if path.is_file():
                for comment in re.findall(rb"/\*.*?\*/", path.read_bytes(), re.DOTALL):
                    if b"Copyright" in comment:
                        seen[comment] = None
    assert len(seen) > 10, "BSD notices moved; check the Zig library layout"
    return b"\n\n".join(seen) + b"\n"


def tar(files):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data in files.items():
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            entry.mode = 0o755 if name == "zzh" else 0o644
            archive.addfile(entry, io.BytesIO(data))
    return gzip.compress(raw.getvalue(), mtime=0)


def zipped(files):
    raw = io.BytesIO()
    with zipfile.ZipFile(raw, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, data in files.items():
            archive.writestr(zipfile.ZipInfo(name), data, zipfile.ZIP_DEFLATED)
    return raw.getvalue()


def main(version, clients, lib, output):
    lib, output = Path(lib), Path(output)
    assert f'.version = "{version}"' in (ROOT / "build.zig.zon").read_text(), version
    licenses = {
        "LICENSE": (ROOT / "LICENSE").read_bytes(),
        "LICENSE.zig": (lib.parent / "LICENSE").read_bytes(),
        "LICENSE.bsd": notices(lib),
        "LICENSE.ghostty": (ROOT / "LICENSE.ghostty").read_bytes(),
    }
    paths = sorted(Path(clients).iterdir())
    assert len(paths) == 28, paths
    output.mkdir()
    sums = []
    for path in paths:
        cpu, system = path.stem.split("-")
        name = f"zzh-{version}-{system}-{cpu}"
        if system == "windows":
            mingw = {"LICENSE.mingw": (lib / "libc/mingw/COPYING").read_bytes()}
            name += ".zip"
            data = zipped({"zzh.exe": path.read_bytes(), **licenses, **mingw})
        else:
            name += ".tar.gz"
            data = tar({"zzh": path.read_bytes(), **licenses})
        (output / name).write_bytes(data)
        sums.append(f"{hashlib.sha256(data).hexdigest()}  {name}\n")
    (output / "SHA256SUMS").write_text("".join(sums))
    print(len(paths), "archives for", version)


if __name__ == "__main__":
    main(*sys.argv[1:])
