#!/usr/bin/env python3
"""Disposable regression tests for artifact-set/container provenance and notices."""

import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import stat
import struct
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import warnings
import zipfile

SPEC = importlib.util.spec_from_file_location("artifact_gate", Path(__file__).parent / "ci/check-release-artifacts.py")
GATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GATE)
VERSION = "0.11.0"
COMMIT = "a" * 40
BUNDLE = "harness"
APP_BUNDLE = "H.app/Contents/Resources/harness"
PLIST = "H.app/Contents/Info.plist"
NOTICE = "share/code-mode/notices/"


def notice_fixture(target):
    """Tiny complete offline fixture accepted by the real packaged-notice verifier."""
    lock = (b'version = 4\n[[package]]\nname="example"\nversion="1.0.0"\n'
            b'source="registry+https://github.com/rust-lang/crates.io-index"\n' +
            b'checksum="' + b"a" * 64 + b'"\n')
    text = b"Fixture original copyright and permission notice.\n"
    digest = hashlib.sha256(text).hexdigest()
    ref = dict(text=f"texts/{digest}.txt", sha256=digest,
               source_sha256=digest, source_url="https://example.invalid/pinned/LICENSE")
    files = {"Cargo.lock": lock, "THIRD-PARTY-NOTICES.txt": text, ref["text"]: text}
    manifest = dict(schema=1, target=GATE.NOTICE_TARGETS[target],
                    cargo_lock_sha256=hashlib.sha256(lock).hexdigest(),
                    crates=[dict(name="example", version="1.0.0", checksum="a" * 64, notices=[ref])],
                    components=[dict(name=name, notices=[ref]) for name in
                                ("QuickJS", "wasi-libc", "WASI compiler-rt builtins")],
                    rust=dict(release="1.100.0", notices=[ref], vendor_crates=[dict(notices=[ref])]),
                    files={name: hashlib.sha256(data).hexdigest() for name, data in files.items()})
    files["manifest.json"] = json.dumps(manifest).encode()
    return files


class ReleaseArtifactTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        for target in GATE.TARGETS:
            self.write_bundle(target)
        self.write_app()
        for name in (f"H-v{VERSION}-darwin-arm64.dmg", "h_setup.ez", f"h_setup-v{VERSION}.ez"):
            (self.root / name).write_bytes(b"fixture")

    def bundle_files(self, archive_target, **overrides):
        manifest = dict(version=VERSION, target=archive_target, git_commit=COMMIT, git_tag=f"v{VERSION}")
        manifest.update(overrides)
        notices = notice_fixture(archive_target)
        return {"BUILD_MANIFEST.json": json.dumps(manifest).encode(),
                "share/code-mode/Cargo.lock": notices["Cargo.lock"],
                **{NOTICE + name: data for name, data in notices.items()}}

    def write_bundle(self, archive_target, *, files=None, extra=(), **overrides):
        files = self.bundle_files(archive_target, **overrides) if files is None else files
        with tarfile.open(self.root / f"harness-v{VERSION}-{archive_target}.tar.gz", "w:gz") as archive:
            for name, raw in files.items():
                member = tarfile.TarInfo(f"{BUNDLE}/{name}")
                member.size = len(raw)
                archive.addfile(member, io.BytesIO(raw))
            for member, raw in extra:
                archive.addfile(member, io.BytesIO(raw) if raw is not None else None)

    def write_app(self, *, files=None, info=None, extra=(), **overrides):
        files = self.bundle_files("darwin-arm64", **overrides) if files is None else files
        if info is None:
            info = dict(CFBundleIdentifier="co.parlant.harness", CFBundleVersion=VERSION,
                        CFBundleShortVersionString=VERSION)
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", UserWarning)  # Deliberate duplicate fixture.
            with zipfile.ZipFile(self.app_path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
                archive.writestr(PLIST, plistlib.dumps(info))
                for name, raw in files.items():
                    archive.writestr(f"{APP_BUNDLE}/{name}", raw)
                for member, raw in extra:
                    archive.writestr(member, raw)

    @property
    def app_path(self):
        return self.root / f"H-v{VERSION}-darwin-arm64.app.zip"

    def check_container(self, app):
        target = "darwin-arm64"
        path = self.app_path if app else self.root / f"harness-v{VERSION}-{target}.tar.gz"
        GATE.check_container(path, VERSION, target, COMMIT, app=app)

    def write_container(self, app, **kwargs):
        if app:
            self.write_app(**kwargs)
        else:
            self.write_bundle("darwin-arm64", **kwargs)

    def test_accepts_only_bounded_appledouble_notice_metadata(self):
        # ditto's Finder/xattr entry and empty resource fork; never notice text.
        metadata = struct.pack(">II16sH", 0x00051607, 0x00020000, b"Mac OS X        ", 2)
        metadata += struct.pack(">III", 9, 50, 4) + struct.pack(">III", 2, 54, 0) + b"ATTR"
        name = f"{APP_BUNDLE}/{NOTICE}._manifest.json"
        self.write_app(extra=[(name, metadata)])
        GATE.check(self.root, VERSION, COMMIT)
        for invalid in (b"arbitrary hidden payload", metadata[:-1], metadata[:24] + b"\x00\x03" + metadata[26:]):
            with self.subTest(invalid=invalid[:16]):
                self.write_app(extra=[(name, invalid)])
                with self.assertRaisesRegex(ValueError, "AppleDouble"):
                    GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_orphan_appledouble_metadata(self):
        metadata = struct.pack(">II16sH", 0x00051607, 0x00020000, b"Mac OS X        ", 1)
        metadata += struct.pack(">III", 9, 38, 4) + b"ATTR"
        self.write_app(extra=[(f"{APP_BUNDLE}/{NOTICE}._missing.txt", metadata)])
        with self.assertRaisesRegex(ValueError, "no container sibling"):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_resource_fork_payload(self):
        metadata = struct.pack(">II16sH", 0x00051607, 0x00020000, b"Mac OS X        ", 2)
        metadata += struct.pack(">III", 9, 50, 4) + struct.pack(">III", 2, 54, 1) + b"ATTRx"
        self.write_app(extra=[(f"{APP_BUNDLE}/{NOTICE}._manifest.json", metadata)])
        with self.assertRaisesRegex(ValueError, "AppleDouble"):
            GATE.check(self.root, VERSION, COMMIT)

    def test_complete_release(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            GATE.check(self.root, VERSION, COMMIT)
        self.assertIn("provenance + Code Mode notices", output.getvalue())
        self.assertIn("DMG contents and signatures require separate checks", output.getvalue())

    def test_rejects_missing_macos(self):
        (self.root / f"H-v{VERSION}-darwin-arm64.dmg").unlink()
        with self.assertRaisesRegex(ValueError, "Artifact set mismatch"):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_empty_artifact(self):
        self.app_path.write_bytes(b"")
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

    def test_rejects_bad_app_zip(self):
        self.app_path.write_bytes(b"not a ZIP")
        with self.assertRaises(zipfile.BadZipFile):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_app_manifest_mismatch(self):
        for field in ("version", "target", "git_commit", "git_tag"):
            with self.subTest(field=field):
                self.write_app(**{field: "wrong"})
                with self.assertRaisesRegex(ValueError, field):
                    self.check_container(True)

    def test_rejects_app_plist_mismatch(self):
        for field in ("CFBundleIdentifier", "CFBundleVersion", "CFBundleShortVersionString"):
            with self.subTest(field=field):
                info = dict(CFBundleIdentifier="co.parlant.harness", CFBundleVersion=VERSION,
                            CFBundleShortVersionString=VERSION)
                info[field] = "wrong"
                self.write_app(info=info)
                with self.assertRaisesRegex(ValueError, field):
                    self.check_container(True)
        self.write_app(extra=[(PLIST, b"not a plist")])
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            self.check_container(True)

    def test_rejects_missing_notices_in_each_container(self):
        for target in GATE.TARGETS:
            with self.subTest(target=target):
                files = self.bundle_files(target)
                files = {name: data for name, data in files.items() if not name.startswith(NOTICE)}
                self.write_bundle(target, files=files)
                with self.assertRaisesRegex(ValueError, "Missing Code Mode notices"):
                    GATE.check(self.root, VERSION, COMMIT)
                self.write_bundle(target)
        files = self.bundle_files("darwin-arm64")
        del files[NOTICE + "manifest.json"]
        self.write_app(files=files)
        with self.assertRaisesRegex(ValueError, "Missing Code Mode notices"):
            GATE.check(self.root, VERSION, COMMIT)

    def test_rejects_lock_mismatch_and_corrupt_notice(self):
        for app in (False, True):
            for failure in ("lock", "text", "missing_text", "target"):
                with self.subTest(app=app, failure=failure):
                    files = self.bundle_files("darwin-arm64")
                    if failure == "lock":
                        files["share/code-mode/Cargo.lock"] += b"# mismatch\n"
                        error = "notice Cargo.lock differs"
                    elif failure == "target":
                        manifest = json.loads(files[NOTICE + "manifest.json"])
                        manifest["target"] = "x86_64-unknown-linux-gnu"
                        files[NOTICE + "manifest.json"] = json.dumps(manifest).encode()
                        error = "notice target mismatch"
                    else:
                        text = next(name for name in files if "/texts/" in name)
                        if failure == "text":
                            files[text] = b"tampered"
                        else:
                            del files[text]
                        error = "notice verification failed"
                    self.write_container(app, files=files)
                    with self.assertRaisesRegex(ValueError, error):
                        self.check_container(app)

    def test_rejects_unsafe_notice_paths(self):
        for app in (False, True):
            for suffix in ("../escape", "/absolute", "texts/../../escape", "texts\\escape"):
                with self.subTest(app=app, suffix=suffix):
                    files = self.bundle_files("darwin-arm64")
                    files[NOTICE + suffix] = b"escape"
                    self.write_container(app, files=files)
                    with self.assertRaisesRegex(ValueError, "Unsafe container path"):
                        self.check_container(app)
                    self.assertFalse((self.root / "escape").exists())

    def test_rejects_non_regular_notice_and_link_ancestor(self):
        for app in (False, True):
            for relative in (NOTICE + "link", "share/code-mode"):
                for kind in (stat.S_IFLNK, stat.S_IFIFO):
                    with self.subTest(app=app, relative=relative, kind=kind):
                        if app:
                            member = zipfile.ZipInfo(f"{APP_BUNDLE}/{relative}")
                            member.create_system = 3
                            member.external_attr = (kind | 0o777) << 16
                            extra = [(member, b"/outside")]
                        else:
                            member = tarfile.TarInfo(f"{BUNDLE}/{relative}")
                            member.type = tarfile.SYMTYPE if kind == stat.S_IFLNK else tarfile.FIFOTYPE
                            member.linkname = "/outside"
                            extra = [(member, None)]
                        self.write_container(app, extra=extra)
                        with self.assertRaisesRegex(ValueError, "Invalid regular file|Non-directory"):
                            self.check_container(app)

    def test_rejects_duplicate_notice_and_metadata(self):
        for app in (False, True):
            for relative in (NOTICE + "Cargo.lock", "BUILD_MANIFEST.json"):
                with self.subTest(app=app, relative=relative):
                    raw = self.bundle_files("darwin-arm64")[relative]
                    if app:
                        member = f"{APP_BUNDLE}/{relative}"
                    else:
                        member = tarfile.TarInfo(f"{BUNDLE}/{relative}")
                        member.size = len(raw)
                    self.write_container(app, extra=[(member, raw)])
                    with self.assertRaisesRegex(ValueError, "Duplicate container path"):
                        self.check_container(app)

    def test_bounded_notice_and_metadata_reads(self):
        for app in (False, True):
            for bound in ("MAX_NOTICE_FILE_BYTES", "MAX_NOTICE_BYTES", "MAX_NOTICE_MEMBERS",
                          "MAX_METADATA_BYTES", "MAX_CONTAINER_MEMBERS"):
                with self.subTest(app=app, bound=bound), patch.object(GATE, bound, 1):
                    with self.assertRaisesRegex(ValueError, "size|Too many"):
                        self.check_container(app)

    def test_does_not_extract_unrelated_runtime_files(self):
        for app in (False, True):
            with self.subTest(app=app):
                files = self.bundle_files("darwin-arm64")
                files["bin/runtime"] = b"not part of notices"
                if app:
                    member = zipfile.ZipInfo(f"{APP_BUNDLE}/bin/link")
                    member.create_system = 3
                    member.external_attr = (stat.S_IFLNK | 0o777) << 16
                    extra = [(member, b"runtime")]
                else:
                    member = tarfile.TarInfo(f"{BUNDLE}/bin/link")
                    member.type = tarfile.SYMTYPE
                    member.linkname = "runtime"
                    extra = [(member, None)]
                self.write_container(app, files=files, extra=extra)
                self.check_container(app)


if __name__ == "__main__":
    unittest.main()
