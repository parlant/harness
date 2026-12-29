#!/usr/bin/env python3
"""Fail closed before signing a complete native release; no network or credentials."""

import argparse
import json
from pathlib import Path
import tarfile

TARGETS = ("darwin-arm64", "linux-arm64", "linux-x86_64")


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
        name = f"harness-v{version}-{target}.tar.gz"
        with tarfile.open(directory / name, "r:gz") as archive:
            member = archive.getmember("harness/BUILD_MANIFEST.json")
            if not member.isfile() or member.size > 1024 * 1024:
                raise ValueError(f"Invalid build manifest: {name}")
            manifest = json.load(archive.extractfile(member))
            for field, expected_value in (("version", version), ("target", target), ("git_commit", commit), ("git_tag", f"v{version}")):
                if manifest.get(field) != expected_value:
                    raise ValueError(f"{name}: {field}={manifest.get(field)!r}, expected {expected_value!r}")
    print(f"Complete seven-artifact native release matches v{version}, commit {commit}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--commit", required=True)
    args = parser.parse_args()
    try:
        check(args.directory, args.version, args.commit)
    except (ValueError, KeyError, OSError, tarfile.TarError) as error:
        parser.exit(1, f"Release gate failed: {error}\n")


if __name__ == "__main__":
    main()
