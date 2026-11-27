#!/usr/bin/env python3
"""Package the Homebrew OTP libcrypto dependency, or reject unknown native links."""

import os
from pathlib import Path
import shutil
import subprocess
import sys

SYSTEM = ("/usr/lib/", "/System/Library/")


def run(*args):
    return subprocess.check_output(args, text=True)


MACHO_MAGICS = (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf")
LOAD_COMMANDS = {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LAZY_LOAD_DYLIB", "LC_LOAD_UPWARD_DYLIB"}


def dylib_commands(path):
    # otool -L prints LC_ID_DYLIB alongside dependencies. Read load commands
    # so a cdylib's own Cargo build path is not mistaken for a runtime link.
    with path.open("rb") as f:
        if f.read(4) not in MACHO_MAGICS:
            return [], []
    ids, dependencies = [], []
    command = None
    for line in run("/usr/bin/otool", "-l", str(path)).splitlines():
        line = line.strip()
        if line.startswith("cmd "):
            command = line.removeprefix("cmd ")
        elif line.startswith("name ") and (command == "LC_ID_DYLIB" or command in LOAD_COMMANDS):
            name = line.removeprefix("name ").rsplit(" (offset ", 1)[0]
            (ids if command == "LC_ID_DYLIB" else dependencies).append(name)
    return sorted(set(ids)), sorted(set(dependencies))


def bundle(root):
    candidates = [p for p in root.rglob("*") if p.is_file() and (p.suffix in (".so", ".dylib") or p.parent.name == "bin")]
    rewrites = []
    id_rewrites = []
    crypto = set()
    for binary in candidates:
        ids, dependencies = dylib_commands(binary)
        portable_id = f"@loader_path/{binary.name}"
        if ids and ids != [portable_id]:
            id_rewrites.append((binary, portable_id))
        for dependency in dependencies:
            if dependency.startswith(SYSTEM):
                continue
            if Path(dependency).is_absolute() and Path(dependency).name.startswith("libcrypto.") and Path(dependency).suffix == ".dylib":
                crypto.add(Path(dependency))
                rewrites.append((binary, dependency))
            else:
                raise SystemExit(f"Unsupported native dependency in {binary.name}: {dependency}")
    for binary, portable_id in id_rewrites:
        binary.chmod(binary.stat().st_mode | 0o200)
        run("/usr/bin/install_name_tool", "-id", portable_id, str(binary))
        run("/usr/bin/codesign", "--force", "--sign", "-", str(binary))
    if not crypto:
        return  # OTP built with a statically linked crypto library.
    if len(crypto) != 1:
        raise SystemExit("Bundle requires exactly one dynamically linked libcrypto")
    source = crypto.pop()
    if any(not link.startswith(SYSTEM) for link in dylib_commands(source)[1]):
        raise SystemExit("libcrypto has external native dependencies")
    prefix = source.resolve().parent.parent
    license_path = next((prefix / name for name in ["LICENSE.txt", "LICENSE"] if (prefix / name).is_file()), None)
    if license_path is None:
        raise SystemExit(f"Cannot find the libcrypto license under {prefix}")
    native = root / "native"
    native.mkdir()
    library = native / source.name
    shutil.copyfile(source, library)
    shutil.copyfile(license_path, native / "OpenSSL-LICENSE.txt")
    run("/usr/bin/install_name_tool", "-id", f"@loader_path/{library.name}", str(library))
    run("/usr/bin/codesign", "--force", "--sign", "-", str(library))
    for binary, old in rewrites:
        binary.chmod(binary.stat().st_mode | 0o200)
        relative = os.path.relpath(library, binary.parent)
        run("/usr/bin/install_name_tool", "-change", old, f"@loader_path/{relative}", str(binary))
        run("/usr/bin/codesign", "--force", "--sign", "-", str(binary))
    print(f"Bundled {library.name}; native links no longer point at the build machine's OpenSSL")


if __name__ == "__main__":
    bundle(Path(sys.argv[1]))
