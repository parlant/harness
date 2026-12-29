#!/usr/bin/env python3
"""Disposable macOS packaging regressions; no signing, credentials or network.

Sparkle fixtures contain only inert text and symlinks. Patch the expected hash
in a private script copy, never a production override or an unverified binary.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent


class PackagingTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="h-packaging-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(PATH=f"{self.bin}:{Path(sys.executable).parent}:/usr/bin:/bin",
                        HOME=str(self.root), TMPDIR=str(self.root),
                        LOG=str(self.root / "commands.jsonl"), MOCK_BIN=str(self.bin))

    def executable(self, name, source):
        path = self.bin / name
        path.write_text(f"#!{sys.executable}\n" + source)
        path.chmod(0o755)
        return path

    def logger(self, name):
        self.executable(name, 'import json, os, sys\n'
                        'with open(os.environ["LOG"], "a") as f:\n'
                        '    f.write(json.dumps(sys.argv) + "\\n")\n')

    def commands(self):
        path = Path(self.env["LOG"])
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def shell(self, text, **env):
        return subprocess.run(["/bin/sh", "-eu", "-c", text], env=dict(self.env, **env),
                              text=True, capture_output=True)


class SparkleTest(PackagingTest):
    def setUp(self):
        super().setUp()
        source = self.root / "fixture/Sparkle.framework/Versions/B"
        source.mkdir(parents=True)
        (source / "Sparkle").write_text("inert verified fixture, not executable\n")
        (source.parent / "Current").symlink_to("B")
        (source.parents[1] / "Sparkle").symlink_to("Versions/Current/Sparkle")
        self.archive = self.root / "fixture.tar.xz"
        with tarfile.open(self.archive, "w:xz") as archive:
            archive.add(source.parents[1], arcname="Sparkle.framework")
        self.cache = self.root / "cache"
        self.cache.mkdir()
        self.cached = self.cache / "Sparkle-2.10.1.tar.xz"
        shutil.copyfile(self.archive, self.cached)
        script = (SCRIPTS / "fetch-sparkle.sh").read_text()
        expected = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        script = script.replace('SPARKLE_SHA256="' + script.split('SPARKLE_SHA256="')[1].split('"')[0] + '"',
                                f'SPARKLE_SHA256="{expected}"')
        self.script = self.root / "fetch-sparkle.sh"
        self.script.write_text(script)
        self.env.update(H_SPARKLE_CACHE_DIR=str(self.cache), ARCHIVE=str(self.archive),
                        REAL_TAR=shutil.which("tar"), CACHED=str(self.cached))
        self.executable("curl", 'import json, os, shutil, sys\n'
                        'with open(os.environ["LOG"], "a") as f: f.write(json.dumps(sys.argv) + "\\n")\n'
                        'shutil.copyfile(os.environ["ARCHIVE"], sys.argv[sys.argv.index("--output") + 1])\n')
        self.executable("tar", 'import json, os, subprocess, sys\n'
                        'with open(os.environ["LOG"], "a") as f: f.write(json.dumps(sys.argv) + "\\n")\n'
                        'if os.environ.get("POISON_CACHE"): open(os.environ["CACHED"], "wb").write(b"changed after verification")\n'
                        'sys.exit(subprocess.call([os.environ["REAL_TAR"], *sys.argv[1:]]))\n')

    def fetch(self, output=None, **env):
        return subprocess.run(["/bin/sh", str(self.script), *([] if output is None else [str(output)])],
                              env=dict(self.env, **env), capture_output=True, text=True)

    def test_fresh_extraction_ignores_stale_cache_and_retains_returned_path(self):
        stale = self.cache / "Sparkle-2.10.1/Sparkle.framework"
        stale.mkdir(parents=True)
        (stale / "Sparkle").write_text("poisoned extracted cache")
        first = self.fetch()
        self.assertEqual(first.returncode, 0, first.stderr)
        framework = Path(first.stdout.strip())
        self.assertTrue((framework / "Sparkle").is_symlink())
        self.assertIn("inert verified", (framework / "Sparkle").read_text())
        (framework / "Versions/B/Sparkle").write_text("modified after first fetch")
        second = self.fetch()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertNotEqual(first.stdout, second.stdout)
        self.assertIn("inert verified", (Path(second.stdout.strip()) / "Sparkle").read_text())
        self.assertEqual((stale / "Sparkle").read_text(), "poisoned extracted cache")
        self.assertFalse(any(Path(c[0]).name == "curl" for c in self.commands()))

    def test_explicit_output_preserves_links_and_cleans_private_extraction(self):
        result = self.fetch(self.root / "output with spaces")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((Path(result.stdout.strip()) / "Sparkle").is_symlink())
        self.assertEqual(list(self.root.glob("h-sparkle.*")), [])

    def test_bad_cache_downloads_verified_archive(self):
        self.cached.write_bytes(b"bad cache")
        result = self.fetch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.cached.read_bytes(), self.archive.read_bytes())
        self.assertEqual([Path(c[0]).name for c in self.commands()], ["curl", "tar"])

    def test_bad_download_never_reaches_tar(self):
        self.cached.unlink()
        bad = self.root / "bad.tar.xz"
        bad.write_bytes(b"not the pinned archive")
        result = self.fetch(ARCHIVE=str(bad))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256 mismatch", result.stderr)
        self.assertEqual([Path(c[0]).name for c in self.commands()], ["curl"])
        self.assertFalse(self.cached.exists())
        self.assertEqual(list(self.root.glob("h-sparkle.*")), [])

    def test_extracts_verified_private_snapshot_not_mutable_cache(self):
        result = self.fetch(POISON_CACHE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("inert verified", (Path(result.stdout.strip()) / "Sparkle").read_text())
        self.assertEqual(self.cached.read_bytes(), b"changed after verification")

    def test_override_is_development_only(self):
        framework = self.root / "override.framework"
        framework.mkdir()
        for options in (dict(H_REQUIRE_PRODUCTION="1"),
                        dict(APPLE_CODESIGN_IDENTITY="Developer ID fixture"),
                        dict(H_REQUIRE_PRODUCTION="1", APPLE_CODESIGN_IDENTITY="-")):
            result = self.fetch(H_SPARKLE_FRAMEWORK=str(framework), **options)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("forbidden", result.stderr)
        result = self.fetch(H_SPARKLE_FRAMEWORK=str(framework), APPLE_CODESIGN_IDENTITY="-")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(Path(result.stdout.strip()), framework.resolve())
        self.assertEqual(self.commands(), [])


class AppTest(PackagingTest):
    def setUp(self):
        super().setUp()
        self.source = (SCRIPTS / "build-macos-app.sh").read_text()
        self.logger("codesign")
        self.logger("xcrun")

    def test_only_runtime_names_receive_jit_profile(self):
        function = self.source.split("sign_macho() {", 1)[1].split('\npython3 - "$resources_dir/harness"', 1)[0]
        function = 'sign_macho() {' + function
        function = function.replace("/usr/bin/codesign", '"$MOCK_BIN/codesign"')
        outer = self.source.split('if [ "$identity" = "-" ]; then\n  /usr/bin/codesign', 1)[1].split('\n/usr/bin/codesign --verify', 1)[0]
        outer = 'if [ "$identity" = "-" ]; then\n  /usr/bin/codesign' + outer
        outer = outer.replace("/usr/bin/codesign", '"$MOCK_BIN/codesign"')
        names = ["beam.smp", "hi-code-mode", "hi-exec", "HApp", "hi", "hi-import", "nif.so", "lib.dylib", "erlexec"]
        result = self.shell(function + '\nidentity="fixture identity"\nentitlements=jit.plist\n' +
                            '\n'.join(f'sign_macho "/fixture/{name}"' for name in names) +
                            '\napp=/fixture/H.app\n' + outer)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.commands()
        self.assertEqual(len(calls), len(names) + 1)
        for call in calls:
            self.assertEqual("--entitlements" in call, Path(call[-1]).name in ("beam.smp", "hi-code-mode"), call)

    def test_packaged_manifest_version_notices_and_production_checks(self):
        # Reuse the notice packager's inert reviewed fixture, not Cargo/toolchains.
        spec = importlib.util.spec_from_file_location("notice_fixture", SCRIPTS / "test-package-code-mode-notices.py")
        fixture = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixture)
        notices = fixture.NoticesTest()
        notices.setUp()
        self.addCleanup(notices.doCleanups)
        app = self.root / "H.app"
        contents = app / "Contents"
        bundle = contents / "Resources/harness"
        (bundle / "share/code-mode").mkdir(parents=True)
        fixture.n.publish(notices.assemble(), bundle / "share/code-mode/notices")
        manifest = self.root / "BUILD_MANIFEST.json"
        original = b'{"version":"0.11.0","git_commit":"fixture","target":"darwin-arm64"}\n'
        manifest.write_bytes(original)
        embedded = bundle / "BUILD_MANIFEST.json"
        embedded.write_bytes(original)
        info = contents / "Info.plist"
        correct_info = plistlib.dumps(dict(CFBundleVersion="0.11.0", CFBundleShortVersionString="0.11.0"))
        info.write_bytes(correct_info)
        function = 'check_packaged_app() {' + self.source.split('check_packaged_app() {', 1)[1].split('\nsmoke_app "$app"', 1)[0]
        function = function.replace('/usr/bin/codesign', '"$MOCK_BIN/codesign"')
        command = function + '\nsmoke_app() { echo fixture-smoke; }\ncheck_packaged_app "$APP"'
        env = dict(root=str(SCRIPTS.parent), manifest=str(manifest), APP=str(app), production="1")
        result = self.shell(command, **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("fixture-smoke", result.stdout)
        calls = self.commands()
        self.assertIn("--deep", calls[0])
        self.assertIn("--strict", calls[0])
        self.assertEqual(calls[1][1:3], ["stapler", "validate"])
        for data in (b'{"version":"0.10.0"}', original.replace(b"fixture", b"wrong")):
            embedded.write_bytes(data)
            result = self.shell(command, **env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("BUILD_MANIFEST.json differs", result.stderr)
        embedded.write_bytes(original)
        info.write_bytes(correct_info.replace(b"0.11.0", b"0.10.0"))
        result = self.shell(command, **env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("differs from input version", result.stderr)
        info.write_bytes(correct_info)
        (bundle / "share/code-mode/notices/THIRD-PARTY-NOTICES.txt").write_text("tampered")
        result = self.shell(command, **env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("hash mismatch", result.stderr)
        self.assertEqual(len(self.commands()), 2, "Must fail before signing checks or execution")

    def test_completed_artifacts_checked_and_owned_mount_detached(self):
        after = self.source.split("# 9. Inspect", 1)[1]
        self.assertIn('ditto -x -k "$zip_path" "$zip_check"', after)
        self.assertIn('check_packaged_app "$zip_check/H.app"', after)
        self.assertIn('attach -readonly -nobrowse -noautoopen -mountpoint "$mount_dir"', after)
        self.assertIn('check_packaged_app "$mount_dir/H.app"', after)
        self.assertIn('hdiutil detach "$mount_dir"', after)
        cleanup = self.source.split("cleanup() {", 1)[1].split("trap cleanup EXIT", 1)[0]
        self.assertIn('hdiutil detach "$mount_dir"', cleanup)
        self.assertNotIn("detach -all", self.source)


if __name__ == "__main__":
    unittest.main()
