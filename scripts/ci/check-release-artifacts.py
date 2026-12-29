#!/usr/bin/env python3
"""Check release artifact-set/container provenance and notices; not signatures or DMGs."""

import argparse
import json
from pathlib import Path
import plistlib
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from xml.parsers.expat import ExpatError

TARGETS = ("darwin-arm64", "linux-arm64", "linux-x86_64")
NOTICE_TARGETS = dict(zip(TARGETS, ("aarch64-apple-darwin", "aarch64-unknown-linux-gnu",
                                  "x86_64-unknown-linux-gnu")))
NOTICE_VERIFIER = Path(__file__).resolve().parents[1] / "package-code-mode-notices.py"
MAX_METADATA_BYTES = 1024 * 1024
MAX_NOTICE_FILE_BYTES = 3_000_000  # Same per-file bound as the notice verifier.
MAX_NOTICE_BYTES = 32 * 1024 * 1024
MAX_NOTICE_MEMBERS = 4096
MAX_CONTAINER_MEMBERS = 100_000


def safe_name(raw: str, directory: bool) -> str:
    name = raw.removesuffix("/") if directory else raw
    if (not name or "\\" in name or "\0" in name or
            any(part in ("", ".", "..") or ":" in part for part in name.split("/"))):
        raise ValueError(f"Unsafe container path: {raw!r}")
    return name


def check_manifest(raw: bytes, name: str, version: str, target: str, commit: str) -> None:
    manifest = json.loads(raw)
    if not isinstance(manifest, dict):
        raise ValueError(f"Invalid build manifest: {name}")
    for field, expected in (("version", version), ("target", target),
                            ("git_commit", commit), ("git_tag", f"v{version}")):
        if manifest.get(field) != expected:
            raise ValueError(f"{name}: {field}={manifest.get(field)!r}, expected {expected!r}")


def appledouble(data: bytes) -> bool:
    """Recognize bounded metadata-only sidecars emitted by macOS ditto ZIPs."""
    if len(data) < 26 or len(data) > 65536:
        return False
    magic, version, _home, count = struct.unpack(">II16sH", data[:26])
    if (magic, version) != (0x00051607, 0x00020000) or count not in (1, 2):
        return False
    end = 26 + 12 * count
    if len(data) < end:
        return False
    entries = [struct.unpack(">III", data[26 + 12*i:38 + 12*i]) for i in range(count)]
    if len({entry[0] for entry in entries}) != count:
        return False
    for kind, offset, size in entries:
        if kind not in (2, 9) or offset < end or offset + size > len(data):
            return False
        if kind == 2 and size != 0:  # Resource-fork payloads are not notice metadata.
            return False
    return any(kind == 9 for kind, _offset, _size in entries)


def check_container(path: Path, version: str, target: str, commit: str, *, app=False) -> None:
    bundle = "H.app/Contents/Resources/harness" if app else "harness"
    notices = f"{bundle}/share/code-mode/notices"
    lock = f"{bundle}/share/code-mode/Cargo.lock"
    build = f"{bundle}/BUILD_MANIFEST.json"
    plist = "H.app/Contents/Info.plist"
    required = {build, lock} | ({plist} if app else set())
    # A link/file at an ancestor would change how a real unpacker sees these files.
    ancestors = {name.rsplit("/", 1)[0] for name in required | {notices}}
    ancestors |= {"/".join(name.split("/")[:i])
                  for name in tuple(ancestors) for i in range(1, len(name.split("/")))}
    metadata = {}
    seen = set()
    sidecar_siblings = set()
    notice_bytes = notice_members = 0
    with tempfile.TemporaryDirectory(prefix="h-release-notices-") as scratch:
        stage = Path(scratch)
        # Never extract the app/runtime. Only checked regular notice files are written.
        with (zipfile.ZipFile(path) if app else tarfile.open(path, "r|gz")) as archive:
            for index, member in enumerate(archive.infolist() if app else archive):
                if index >= MAX_CONTAINER_MEMBERS:
                    raise ValueError(f"{path.name}: Too many container members")
                directory = member.is_dir() if app else member.isdir()
                name = safe_name(member.orig_filename if app else member.name, directory)
                if name in seen:
                    raise ValueError(f"{path.name}: Duplicate container path: {name}")
                seen.add(name)
                mode = stat.S_IFMT(member.external_attr >> 16) if app else None
                regular = (mode in (0, stat.S_IFREG) if app else
                           member.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and not member.issparse())
                if name in ancestors or name == notices:
                    if not directory or (app and mode not in (0, stat.S_IFDIR)):
                        raise ValueError(f"{path.name}: Non-directory notice/metadata ancestor: {name}")
                    continue
                is_notice = name.startswith(notices + "/")
                # ditto stores Finder/xattr metadata as AppleDouble entries next
                # to regular notice files. macOS restores these as metadata, not
                # notice payloads; Linux must not stage them as extra text files.
                if app and is_notice and name.rsplit("/", 1)[-1].startswith("._"):
                    sibling = name.rsplit("/", 1)[0] + "/" + name.rsplit("/", 1)[-1][2:]
                    if (directory or not regular or member.file_size > 65536 or
                            not appledouble(archive.read(member))):
                        raise ValueError(f"{path.name}: Invalid AppleDouble notice metadata: {name}")
                    sidecar_siblings.add(sibling)
                    continue
                if name not in required and not is_notice:
                    continue
                if is_notice:
                    notice_members += 1
                    if notice_members > MAX_NOTICE_MEMBERS:
                        raise ValueError(f"{path.name}: Too many notice members")
                if directory:
                    if name in required or (app and mode not in (0, stat.S_IFDIR)):
                        raise ValueError(f"{path.name}: Invalid metadata/notice directory: {name}")
                    continue
                size = member.file_size if app else member.size
                limit = MAX_NOTICE_FILE_BYTES if is_notice else MAX_METADATA_BYTES
                if not regular or not 0 < size <= limit:
                    raise ValueError(f"{path.name}: Invalid regular file or size: {name}")
                if is_notice:
                    notice_bytes += size
                    if notice_bytes > MAX_NOTICE_BYTES:
                        raise ValueError(f"{path.name}: Notice subtree exceeds size limit")
                with (archive.open(member) if app else archive.extractfile(member)) as source:
                    data = source.read(limit + 1)
                if len(data) != size:
                    raise ValueError(f"{path.name}: Invalid member size: {name}")
                if is_notice:
                    destination = stage / name.removeprefix(notices + "/")
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    with destination.open("xb") as output:
                        output.write(data)
                else:
                    metadata[name] = data
        if not sidecar_siblings <= seen:
            raise ValueError(f"{path.name}: AppleDouble metadata has no container sibling")
        missing = required - metadata.keys()
        if missing:
            raise ValueError(f"{path.name}: Missing container metadata: {sorted(missing)}")
        check_manifest(metadata[build], path.name, version, target, commit)
        if app:
            try:
                info = plistlib.loads(metadata[plist])
            except (ValueError, ExpatError) as error:
                raise ValueError(f"{path.name}: Invalid Info.plist: {error}") from error
            for field, expected in (("CFBundleIdentifier", "co.parlant.harness"),
                                    ("CFBundleShortVersionString", version), ("CFBundleVersion", version)):
                if not isinstance(info, dict) or info.get(field) != expected:
                    raise ValueError(f"{path.name}: Info.plist {field} must be {expected!r}")
        if not (stage / "manifest.json").is_file() or not (stage / "Cargo.lock").is_file():
            raise ValueError(f"{path.name}: Missing Code Mode notices manifest/lockfile")
        if (stage / "Cargo.lock").read_bytes() != metadata[lock]:
            raise ValueError(f"{path.name}: Code Mode notice Cargo.lock differs from bundled Cargo.lock")
        result = subprocess.run([sys.executable, "-B", str(NOTICE_VERIFIER), "--verify", str(stage)],
                                capture_output=True, text=True, timeout=30)
        if result.returncode:
            raise ValueError(f"{path.name}: Code Mode notice verification failed: {result.stderr.strip()}")
        if json.loads((stage / "manifest.json").read_bytes())["target"] != NOTICE_TARGETS[target]:
            raise ValueError(f"{path.name}: Code Mode notice target mismatch")


def check(directory: Path, version: str, commit: str) -> None:
    expected = {
        *(f"harness-v{version}-{target}.tar.gz" for target in TARGETS),
        f"H-v{version}-darwin-arm64.dmg",
        f"H-v{version}-darwin-arm64.app.zip",
        "h_setup.ez",
        f"h_setup-v{version}.ez",
    }
    actual = {
        path.name for path in directory.iterdir()
        if path.is_file() and path.name.endswith((".tar.gz", ".dmg", ".zip", ".ez"))
    }
    if actual != expected:
        raise ValueError(f"Artifact set mismatch: missing={sorted(expected - actual)}, unexpected={sorted(actual - expected)}")
    for name in sorted(expected):
        if (directory / name).stat().st_size == 0:
            raise ValueError(f"Empty release artifact: {name}")
    if (directory / "h_setup.ez").read_bytes() != (directory / f"h_setup-v{version}.ez").read_bytes():
        raise ValueError("Stable and versioned installer archives differ")
    for target in TARGETS:
        check_container(directory / f"harness-v{version}-{target}.tar.gz", version, target, commit)
    check_container(directory / f"H-v{version}-darwin-arm64.app.zip", version, "darwin-arm64", commit, app=True)
    print(f"Seven-artifact set and tar/app-ZIP container provenance + Code Mode notices match v{version}, commit {commit}; "
          "DMG contents and signatures require separate checks")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--commit", required=True)
    args = parser.parse_args()
    try:
        check(args.directory, args.version, args.commit)
    except (ValueError, KeyError, OSError, tarfile.TarError, zipfile.BadZipFile,
            RuntimeError, EOFError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Release gate failed: {error}\n")


if __name__ == "__main__":
    main()
