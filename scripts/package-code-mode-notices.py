#!/usr/bin/env python3
"""Package reviewed Code Mode notices. Python >=3.11, stdlib only, no network.

This is a validator/assembler, not a license detector or SPDX expression solver.
Coverage comes from native/code_mode/notices/review.json and its review notes.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
TARGETS = ("aarch64-apple-darwin", "x86_64-apple-darwin",
           "aarch64-unknown-linux-gnu", "x86_64-unknown-linux-gnu")
REGISTRY = "registry+https://github.com/rust-lang/crates.io-index"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def guest_recipe_digest(build):
    """Guard only guest supply-chain/build inputs, not Cargo/logging/shell setup."""
    source = build.decode("utf-8")
    boundaries = (
        ('case "$(uname -s)-$(uname -m)" in', '\nesac'),
        ('fetch "https://github.com/WebAssembly/wasi-sdk/', '\n# Re-extract'),
        ('QJS="$BUILD/quickjs-2026-06-04"', '\nexport HI_CODE_MODE_GUEST='),
    )
    segments = []
    for start, end in boundaries:
        require(source.count(start) == 1, f"Unrecognized guest recipe anchor: {start}")
        tail = source.split(start, 1)[1]
        require(end in tail, f"Unrecognized guest recipe end: {end}")
        # Preserve Python/C/JS content and command flags exactly. Only unrelated
        # shell setup, Cargo invocation and reporting outside these ranges may vary.
        segments.append(start + tail.split(end, 1)[0])
    return sha("\n".join(segments).encode())


def json_bytes(value):
    return (json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode()


def read_json(path):
    return json.loads(path.read_bytes())


def safe_read(root, relative):
    path = root / relative
    require(not Path(relative).is_absolute() and ".." not in Path(relative).parts,
            f"Unsafe notice path: {relative}")
    require(path.resolve().is_relative_to(root.resolve()) and not path.is_symlink(),
            f"Notice escapes source directory: {relative}")
    data = path.read_bytes()
    require(0 < len(data) <= 3_000_000, f"Empty/oversize notice: {relative}")
    return data


def references(value):
    if isinstance(value, dict):
        if "text" in value:
            yield value
        else:
            for child in value.values():
                yield from references(child)
    elif isinstance(value, list):
        for child in value:
            yield from references(child)


def check_reference(ref, directory):
    digest = ref["sha256"]
    require(re.fullmatch(r"[0-9a-f]{64}", digest) is not None, "Invalid notice digest")
    require(ref["text"] == f"texts/{digest}.txt", "Non-content-addressed notice")
    require(ref["source_url"].startswith("https://"), "Missing HTTPS source attribution")
    require(re.fullmatch(r"[0-9a-f]{64}", ref["source_sha256"]) is not None,
            "Missing original source digest")
    data = safe_read(directory, ref["text"])
    require(sha(data) == digest, f"Notice hash mismatch: {ref['text']}")
    data.decode("utf-8")
    return data


def check_original(ref, source, directory):
    original = safe_read(source, ref["source_path"])
    require(sha(original) == ref["source_sha256"],
            f"Unreviewed source change: {ref['source_path']}")
    if "source_byte_range" in ref:
        start, end = ref["source_byte_range"]
        require(0 <= start < end <= len(original), "Invalid source excerpt range")
        original = original[start:end]
    require(original == check_reference(ref, directory),
            f"Original notice changed: {ref['source_path']}")


def command(*args):
    return subprocess.check_output(args, text=True)


def rust_info():
    lines = command("rustc", "-vV").splitlines()
    return dict(line.split(": ", 1) for line in lines if ": " in line)


def metadata(manifest, target=None):
    args = ["cargo", "metadata", "--locked", "--offline", "--format-version", "1",
            "--manifest-path", str(manifest)]
    if target:
        args += ["--filter-platform", target]
    return json.loads(command(*args))


def identity(package):
    return package["name"], package["version"]


def assemble(source_root, review_dir, target, rust, all_metadata, target_metadata):
    """Pure assembly except for reads; tests supply disposable metadata/sources."""
    review = read_json(review_dir / "review.json")
    require(review["schema"] == 1, "Unsupported notice review schema")
    require(target in TARGETS, f"Unreviewed native target: {target}")
    require(rust["release"] == review["rust"]["release"] and
            rust["commit-hash"] == review["rust"]["commit"],
            "Unreviewed Rust runtime; add original notices/mapping for rustc -vV")
    build = (source_root / "scripts/build-code-mode-runtime.sh").read_bytes()
    require(guest_recipe_digest(build) == review["guest_recipe_sha256"],
            "Guest build recipe changed; review QuickJS/SDK/link inputs and update notices")
    lock_bytes = (source_root / "native/code_mode/Cargo.lock").read_bytes()
    lock = tomllib.loads(lock_bytes.decode())["package"]
    locked = {identity(p): p for p in lock if "source" in p}
    require(len(locked) == len([p for p in lock if "source" in p]), "Duplicate lock identity")
    own = [p for p in lock if "source" not in p]
    require(len(own) == 1 and own[0]["name"] == "hi-code-mode", "Unknown local Cargo package")
    packages = {identity(p): p for p in all_metadata["packages"] if p["source"]}
    require(packages.keys() == locked.keys(), "Cargo metadata does not cover full lockfile")
    active = {p["id"] for p in target_metadata["resolve"]["nodes"]}
    active_packages = {identity(p): p for p in target_metadata["packages"]
                       if p["id"] in active and p["source"]}
    require(active_packages.keys() <= locked.keys(), "Target graph has unlocked packages")
    require(all(p["id"] in {q["id"] for q in all_metadata["packages"]}
                for p in active_packages.values()), "Target graph identity mismatch")
    reviewed = {identity(c): c for c in review["crates"]}
    require(len(reviewed) == len(review["crates"]), "Duplicate reviewed crate")
    crates = []
    for key, entry in sorted(locked.items()):
        require(key in reviewed, f"Missing reviewed crate coverage: {key}")
        c, p = reviewed[key], packages[key]
        require(entry["source"] == REGISTRY == p["source"] == c["source"],
                f"Unreviewed crate source: {key}")
        require(entry["checksum"] == c["checksum"], f"Unreviewed crate checksum: {key}")
        require(p["license"] == c["license"], f"Unreviewed license expression: {key}")
        require(c["notices"] or c.get("family_mapping"), f"Missing notices: {key}")
        source = Path(p["manifest_path"]).parent
        for ref in c["notices"] + c["inline_notices"]:
            check_original(ref, source, review_dir)
        if "family_mapping" in c:
            vcs = read_json(source / ".cargo_vcs_info.json")
            mapping = c["family_mapping"]
            require(vcs["git"]["sha1"] == mapping["vcs_commit"] and
                    vcs["path_in_vcs"] == mapping["workspace_path"],
                    f"Unreviewed family provenance: {key}")
        crates.append(dict(c, in_target_metadata_graph=key in active_packages))
    components = review["components"]
    require({c["name"] for c in components} ==
            {"QuickJS", "wasi-libc", "WASI compiler-rt builtins"}, "Missing guest components")
    require(components and all(c["notices"] for c in components), "Empty guest notices")
    require(review["rust"]["notices"] and review["rust"]["vendor_crates"], "Missing Rust coverage")
    manifest = {
        "schema": 1,
        "scope": "Code Mode runner only; full Cargo.lock conservative superset, not a linker SBOM",
        "target": target,
        "rust": review["rust"],
        "components": components,
        "crates": crates,
        "cargo_lock_sha256": sha(lock_bytes),
        "review_sha256": sha((review_dir / "review.json").read_bytes()),
        "guest_recipe_sha256": guest_recipe_digest(build),
    }
    texts = {}
    for ref in references(manifest):
        texts[ref["text"]] = check_reference(ref, review_dir)
    # Both human-readable complete text and machine-readable attribution are shipped.
    notice = ["Code Mode third-party notices\n\n" + manifest["scope"] +
              "\nSee manifest.json for each crate/version, license expression, source URL,\n"
              "original source SHA-256, excerpt range and exact family mappings.\n"
              "OR alternatives are retained in full; no AND notice is dropped.\n\n"]
    for path, data in sorted(texts.items()):
        notice += [f"===== {path} (SHA-256 {sha(data)}) =====\n", data.decode(), "\n\n"]
    files = dict(texts, **{"Cargo.lock": lock_bytes,
                         "README.md": safe_read(review_dir, "README.md"),
                         "THIRD-PARTY-NOTICES.txt": "".join(notice).encode()})
    manifest["files"] = {p: sha(b) for p, b in sorted(files.items())}
    files["manifest.json"] = json_bytes(manifest)
    return files


def verify(directory):
    manifest = read_json(directory / "manifest.json")
    require(manifest["schema"] == 1 and manifest["target"] in TARGETS, "Invalid notice manifest")
    files = manifest["files"]
    require({"Cargo.lock", "THIRD-PARTY-NOTICES.txt"} <= files.keys(), "Missing notice index/lockfile")
    expected = set(files) | {"manifest.json"}
    actual = {p.relative_to(directory).as_posix() for p in directory.rglob("*") if p.is_file()}
    require(actual == expected, "Notice files missing or unexpected (no toolchains may be shipped)")
    for path, digest in files.items():
        require(sha(safe_read(directory, path)) == digest, f"Packaged notice hash mismatch: {path}")
    for ref in references({k: manifest[k] for k in ("crates", "components", "rust")}):
        check_reference(ref, directory)
        require(ref["text"] in files, "Unindexed notice text")
    lock = tomllib.loads(safe_read(directory, "Cargo.lock").decode())["package"]
    require(sha(safe_read(directory, "Cargo.lock")) == manifest["cargo_lock_sha256"], "Lock hash mismatch")
    require({(p["name"], p["version"], p["checksum"]) for p in lock if "source" in p} ==
            {(p["name"], p["version"], p["checksum"]) for p in manifest["crates"]},
            "Packaged lockfile not fully covered")
    require({c["name"] for c in manifest["components"]} ==
            {"QuickJS", "wasi-libc", "WASI compiler-rt builtins"}, "Missing guest coverage")
    require(manifest["rust"]["notices"] and manifest["rust"]["vendor_crates"], "Missing Rust coverage")
    return manifest


def publish(files, output):
    require(not output.exists() and not output.is_symlink(), "Notice output must not exist")
    with tempfile.TemporaryDirectory(prefix=".code-mode-notices-", dir=output.parent) as tmp:
        stage = Path(tmp) / "notices"
        stage.mkdir()
        for path, data in sorted(files.items()):
            p = stage / path
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
        verify(stage)
        require(not output.exists() and not output.is_symlink(), "Notice output appeared during assembly")
        stage.rename(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New notices directory, or existing with --verify")
    parser.add_argument("--verify", action="store_true", help="Verify packaged notices without Cargo/Rust")
    parser.add_argument("--target", choices=TARGETS, help="Metadata target; defaults to rustc host")
    args = parser.parse_args()
    if args.verify:
        m = verify(args.output)
    else:
        rust = rust_info()
        target = args.target or rust["host"]
        require(os.environ.get("CARGO_BUILD_TARGET", target) == target,
                "CARGO_BUILD_TARGET differs from notice target")
        source_manifest = ROOT / "native/code_mode/Cargo.toml"
        files = assemble(ROOT, ROOT / "native/code_mode/notices", target, rust,
                         metadata(source_manifest), metadata(source_manifest, target))
        publish(files, args.output)
        m = json.loads(files["manifest.json"])
    print(f"Code Mode notices: {len(m['crates'])} crates, {m['target']}, Rust {m['rust']['release']}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Code Mode notice packaging failed: {error}")
