#!/usr/bin/env python3
"""Disposable stdlib fixtures; no network, global installs, or full application."""

import copy
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("package-code-mode-notices.py")
spec = importlib.util.spec_from_file_location("notices", SCRIPT)
n = importlib.util.module_from_spec(spec)
spec.loader.exec_module(n)


class NoticesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="h-notices-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.source = self.root / "source"
        self.review_dir = self.source / "native/code_mode/notices"
        self.review_dir.mkdir(parents=True)
        (self.review_dir / "README.md").write_text("Fixture review scope and limitations.\n")
        (self.source / "scripts").mkdir()
        self.recipe = (n.ROOT / "scripts/build-code-mode-runtime.sh").read_bytes()
        (self.source / "scripts/build-code-mode-runtime.sh").write_bytes(self.recipe)
        shutil.copyfile(SCRIPT, self.source / "scripts" / SCRIPT.name)
        self.crate = self.root / "registry/example-1.0.0"
        self.crate.mkdir(parents=True)
        (self.crate / "Cargo.toml").write_text('[package]\nname="example"\nversion="1.0.0"\n')
        (self.crate / "LICENSE-MIT").write_text("Original copyright; permission notice.\n")
        (self.crate / "inline.rs").write_text("// Original additional attribution.\nfn main() {}\n")
        self.checksum = "a" * 64
        (self.source / "native/code_mode/Cargo.lock").write_text(
            'version = 4\n[[package]]\nname="hi-code-mode"\nversion="0.11.0"\n'
            '[[package]]\nname="example"\nversion="1.0.0"\n'
            f'source="{n.REGISTRY}"\nchecksum="{self.checksum}"\n')
        ref = self.ref((self.crate / "LICENSE-MIT").read_bytes(), "LICENSE-MIT")
        inline = self.ref(b"// Original additional attribution.", "inline.rs",
                          (self.crate / "inline.rs").read_bytes())
        inline["source_byte_range"] = [0, len(b"// Original additional attribution.")]
        self.entry = dict(name="example", version="1.0.0", source=n.REGISTRY,
                          checksum=self.checksum, license="MIT", notices=[ref],
                          inline_notices=[inline])
        self.review = {
            "schema": 1,
            "crates": [self.entry],
            "components": [dict(name=name, notices=[ref]) for name in
                           ("QuickJS", "wasi-libc", "WASI compiler-rt builtins")],
            "rust": dict(release="1.100.0", commit="b" * 40, notices=[ref],
                         vendor_crates=[dict(name="std-dep", notices=[ref])]),
            "guest_recipe_sha256": n.guest_recipe_digest(self.recipe),
        }
        self.save_review()
        p = dict(id="registry#example@1.0.0", name="example", version="1.0.0",
                 source=n.REGISTRY, license="MIT", manifest_path=str(self.crate / "Cargo.toml"))
        self.meta = dict(packages=[p], resolve=dict(nodes=[dict(id=p["id"])]))
        self.rust = {"release": "1.100.0", "commit-hash": "b" * 40,
                     "host": "aarch64-apple-darwin"}
        self.out = self.root / "out"

    def ref(self, data, path, original=None):
        digest = n.sha(data)
        (self.review_dir / "texts").mkdir(exist_ok=True)
        (self.review_dir / "texts" / (digest + ".txt")).write_bytes(data)
        return dict(text=f"texts/{digest}.txt", sha256=digest, source_path=path,
                    source_sha256=n.sha(data if original is None else original),
                    source_url="https://example.invalid/pinned/" + path)

    def save_review(self):
        (self.review_dir / "review.json").write_bytes(n.json_bytes(self.review))

    def assemble(self, target="aarch64-apple-darwin", target_meta=None):
        return n.assemble(self.source, self.review_dir, target, self.rust, self.meta,
                          self.meta if target_meta is None else target_meta)

    def test_deterministic_relocatable_and_no_binaries(self):
        files = self.assemble()
        self.assertEqual(files, self.assemble())
        self.assertNotIn(str(self.root).encode(), files["manifest.json"])
        n.publish(files, self.out)
        moved = self.root / "relocated with spaces"
        self.out.rename(moved)
        n.verify(moved)
        self.assertEqual(set(files), {p.relative_to(moved).as_posix()
                                     for p in moved.rglob("*") if p.is_file()})

    def test_missing_coverage(self):
        self.review["crates"] = []
        self.save_review()
        with self.assertRaisesRegex(ValueError, "Missing reviewed crate"):
            self.assemble()
        self.assertFalse(self.out.exists())

    def test_lock_checksum_change(self):
        lock = self.source / "native/code_mode/Cargo.lock"
        lock.write_text(lock.read_text().replace(self.checksum, "c" * 64))
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.assemble()

    def test_unknown_version_fails(self):
        lock = self.source / "native/code_mode/Cargo.lock"
        lock.write_text(lock.read_text().replace('version="1.0.0"', 'version="1.0.1"'))
        self.meta["packages"][0]["version"] = "1.0.1"
        with self.assertRaisesRegex(ValueError, "Missing reviewed crate"):
            self.assemble()

    def test_unknown_license_fails(self):
        self.meta["packages"][0]["license"] = "MIT AND Unknown"
        with self.assertRaisesRegex(ValueError, "expression"):
            self.assemble()

    def test_source_change_fails(self):
        (self.crate / "LICENSE-MIT").write_text("Changed attribution")
        with self.assertRaisesRegex(ValueError, "Unreviewed source"):
            self.assemble()

    def test_inline_source_change_fails(self):
        (self.crate / "inline.rs").write_text("// Changed attribution\n")
        with self.assertRaisesRegex(ValueError, "Unreviewed source"):
            self.assemble()

    def test_missing_notice_text_fails(self):
        (self.review_dir / self.entry["notices"][0]["text"]).unlink()
        with self.assertRaises(OSError):
            self.assemble()

    def test_tampered_pinned_text_fails(self):
        (self.review_dir / self.entry["notices"][0]["text"]).write_text("fake")
        with self.assertRaisesRegex(ValueError, "hash mismatch"):
            self.assemble()

    def test_missing_guest_or_rust_coverage_fails(self):
        self.review["components"].pop()
        self.save_review()
        with self.assertRaisesRegex(ValueError, "guest components"):
            self.assemble()

    def test_missing_rust_coverage_fails(self):
        self.review["rust"]["vendor_crates"] = []
        self.save_review()
        with self.assertRaisesRegex(ValueError, "Missing Rust coverage"):
            self.assemble()

    def test_unknown_runtime_or_build_recipe_fails(self):
        self.rust["release"] = "1.101.0"
        with self.assertRaisesRegex(ValueError, "Unreviewed Rust"):
            self.assemble()
        self.rust["release"] = "1.100.0"
        (self.source / "scripts/build-code-mode-runtime.sh").write_bytes(
            self.recipe.replace(b'-O2 -fno-strict-aliasing', b'-O3 -fno-strict-aliasing'))
        with self.assertRaisesRegex(ValueError, "build recipe changed"):
            self.assemble()

    def test_unrelated_shell_edit_does_not_change_guest_review(self):
        (self.source / "scripts/build-code-mode-runtime.sh").write_bytes(
            self.recipe + b'\necho "unrelated build reporting"\n')
        self.assemble()

    def test_target_graph_and_full_lock_superset(self):
        # A platform-inactive crate still appears in notices, flagged inactive.
        empty = dict(packages=[], resolve=dict(nodes=[]))
        for target in n.TARGETS:
            files = self.assemble(target, empty)
            manifest = json.loads(files["manifest.json"])
            self.assertEqual(manifest["target"], target)
            self.assertFalse(manifest["crates"][0]["in_target_metadata_graph"])
        with self.assertRaisesRegex(ValueError, "Unreviewed native target"):
            self.assemble("wasm32-wasip1")

    def test_incomplete_metadata_fails(self):
        self.meta["packages"] = []
        with self.assertRaisesRegex(ValueError, "full lockfile"):
            self.assemble()

    def test_unlocked_target_graph_fails(self):
        target = copy.deepcopy(self.meta)
        target["packages"][0]["name"] = "unlocked"
        with self.assertRaisesRegex(ValueError, "unlocked"):
            self.assemble(target_meta=target)

    def test_explicit_family_mapping_and_vcs_check(self):
        notice = self.entry["notices"][0]
        self.entry["notices"] = []
        self.entry["family_mapping"] = dict(notice=notice, reason="exact workspace review",
                                           workspace_path="crates/example", vcs_commit="d" * 40)
        (self.crate / ".cargo_vcs_info.json").write_text(json.dumps(
            dict(git=dict(sha1="d" * 40), path_in_vcs="crates/example")))
        self.save_review()
        n.publish(self.assemble(), self.out)
        n.verify(self.out)
        (self.crate / ".cargo_vcs_info.json").write_text(json.dumps(
            dict(git=dict(sha1="e" * 40), path_in_vcs="crates/example")))
        with self.assertRaisesRegex(ValueError, "family provenance"):
            self.assemble()

    def test_ref_paths_cannot_escape(self):
        self.entry["notices"][0]["source_path"] = "../outside"
        self.save_review()
        with self.assertRaisesRegex(ValueError, "Unsafe notice path"):
            self.assemble()

    def test_symlink_cannot_escape(self):
        (self.crate / "LICENSE-MIT").unlink()
        (self.crate / "LICENSE-MIT").symlink_to(self.source / "native/code_mode/Cargo.lock")
        with self.assertRaisesRegex(ValueError, "escapes source"):
            self.assemble()

    def test_verify_detects_removal_corruption_extra_binary(self):
        n.publish(self.assemble(), self.out)
        text = self.out / self.entry["notices"][0]["text"]
        original = text.read_bytes()
        text.unlink()
        with self.assertRaisesRegex(ValueError, "missing or unexpected"):
            n.verify(self.out)
        text.write_bytes(b"corrupt")
        with self.assertRaisesRegex(ValueError, "hash mismatch"):
            n.verify(self.out)
        text.write_bytes(original)
        (self.out / "clang").write_bytes(b"not allowed")
        with self.assertRaisesRegex(ValueError, "no toolchains"):
            n.verify(self.out)

    def test_output_must_be_new(self):
        self.out.mkdir()
        with self.assertRaisesRegex(ValueError, "must not exist"):
            n.publish(self.assemble(), self.out)

    def test_bundle_stanza_cli_integration(self):
        # Run the actual build-bundle staging stanza with fake Cargo/rustc, then
        # verify relocated output without either tool on PATH. No Mix startup.
        bindir = self.root / "fake-bin"
        bindir.mkdir()
        (bindir / "cargo").write_text(
            f"#!{sys.executable}\nimport json,sys\n"
            "assert sys.argv[1:7] == ['metadata','--locked','--offline','--format-version','1','--manifest-path']\n"
            "assert len(sys.argv) == 8 or sys.argv[8:10] == ['--filter-platform','aarch64-apple-darwin']\n"
            f"print({json.dumps(self.meta)!r})\n")
        (bindir / "rustc").write_text(
            "#!/bin/sh\nprintf '%s\\n' 'release: 1.100.0' 'commit-hash: " + "b" * 40 +
            "' 'host: aarch64-apple-darwin'\n")
        for p in bindir.iterdir():
            p.chmod(0o755)
        for name in ("README.md", "QUICKJS-LICENSE"):
            (self.source / "native/code_mode" / name).write_text("fixture\n")
        stage = self.root / "stage"
        stage.mkdir()
        build = (SCRIPT.parent / "build-bundle.sh").read_text()
        stanza = build[build.index('mkdir -p "$stage/otp/share/code-mode"'):
                       build.index('cargo build --locked --release --manifest-path clients/import')]
        env = dict(os.environ, PATH=str(bindir) + os.pathsep + os.environ["PATH"], stage=str(stage))
        env.pop("CARGO_BUILD_TARGET", None)
        subprocess.run(["sh", "-ec", stanza], cwd=self.source, env=env, check=True,
                       capture_output=True, timeout=15)
        installed = stage / "otp/share/code-mode/notices"
        n.verify(installed)
        moved = self.root / "moved bundle"
        (stage / "otp").rename(moved)
        result = subprocess.run([sys.executable, str(SCRIPT), "--verify",
                                 str(moved / "share/code-mode/notices")],
                                env={"PATH": "/usr/bin:/bin"}, check=True,
                                capture_output=True, text=True, timeout=10)
        self.assertIn("1 crates", result.stdout)


if __name__ == "__main__":
    unittest.main()
