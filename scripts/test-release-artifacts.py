#!/usr/bin/env python3
"""Disposable regression tests for the pre-signing native artifact gate."""

import importlib.util
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("artifact_gate", Path(__file__).parent / "ci/check-release-artifacts.py")
GATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GATE)
VERSION = "0.11.0"
COMMIT = "a" * 40


class ReleaseArtifactTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        for target in GATE.TARGETS:
            self.write_bundle(target)
        for name in (f"H-v{VERSION}-darwin-arm64.dmg", f"H-v{VERSION}-darwin-arm64.app.zip", "h_setup.ez", f"h_setup-v{VERSION}.ez"):
            (self.root / name).write_bytes(b"fixture")

    def write_bundle(self, archive_target, **overrides):
        manifest = dict(version=VERSION, target=archive_target, git_commit=COMMIT, git_tag=f"v{VERSION}")
        manifest.update(overrides)
        raw = json.dumps(manifest).encode()
        with tarfile.open(self.root / f"harness-v{VERSION}-{archive_target}.tar.gz", "w:gz") as archive:
            member = tarfile.TarInfo("harness/BUILD_MANIFEST.json")
            member.size = len(raw)
            archive.addfile(member, io.BytesIO(raw))

    def test_complete_release(self):
        GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_missing_macos(self):
        (self.root / f"H-v{VERSION}-darwin-arm64.dmg").unlink()
        with self.assertRaisesRegex(ValueError, "Artifact set mismatch"):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_empty_artifact(self):
        (self.root / f"H-v{VERSION}-darwin-arm64.app.zip").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "Empty release artifact"):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_stale_extra_artifact(self):
        (self.root / "harness-v0.10.0-linux-arm64.tar.gz").write_bytes(b"old")
        with self.assertRaisesRegex(ValueError, "unexpected="):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_different_installer_alias(self):
        (self.root / "h_setup.ez").write_bytes(b"other")
        with self.assertRaisesRegex(ValueError, "installer archives differ"):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_wrong_provenance_fields(self):
        for field in ("version", "target", "git_commit", "git_tag"):
            with self.subTest(field=field):
                self.write_bundle("linux-arm64", **{field: "wrong"})
                with self.assertRaisesRegex(ValueError, field):
                    GATE.check(self.root, VERSION, COMMIT)
                self.write_bundle("linux-arm64")


if __name__ == "__main__":
    unittest.main()
