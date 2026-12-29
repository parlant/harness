#!/usr/bin/env python3
"""Offline checks for the published H v0.10.0 website release.

Build both sites with make verify-prod first. Only local source and rendered
HTML are inspected; download availability remains a separate release gate.
"""

from html.parser import HTMLParser
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parent.parent
SITES = ROOT / "websites"
VERSION = "0.10.0"
# Native and Hex publication may complete at different times.
HEX_VERSION = "0.10.0"
SOURCE_REFERENCE_VERSION = "0.11.0"


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.links = []
        self.text = []
        self.feed(path.read_text(encoding="utf-8"))

    def handle_starttag(self, tag, attrs):
        if tag == "a":
            self.links.append(dict(attrs).get("href", ""))

    def handle_data(self, data):
        self.text.append(data)

    @property
    def content(self):
        return " ".join(" ".join(self.text).split())


class SiteReleaseTest(unittest.TestCase):
    def test_shared_ledger_and_rendered_history(self):
        ledger = SITES / "shared/data/releases.yml"
        self.assertIn(f'current_version: "{VERSION}"', ledger.read_text())
        rendered = []
        for site in ("hiness.dev", "hiness.app"):
            self.assertEqual((SITES / site / "_data/releases.yml").resolve(), ledger)
            html = (SITES / site / "_site/releases/index.html").read_text()
            section = html.split('<div class="releases-ledger">', 1)[1].split("</main>", 1)[0]
            rendered.append(section)
            self.assertLess(html.index('id="v0-10-0"'), html.index('id="v0-9-0"'))
            self.assertLess(html.index('id="v0-9-0"'), html.index('id="v0-8-0"'))
            for version in (VERSION, "0.9.0"):
                self.assertIn(f"Release v{version}", html)
            self.assertIn("2026-12-25", html)
            self.assertIn("previously created forks are not migrated", html)
        self.assertEqual(*rendered)

    def test_current_native_examples(self):
        for site, route in (
            ("hiness.dev", "index.html"),
            ("hiness.dev", "docs/setup/index.html"),
            ("hiness.app", "index.html"),
            ("hiness.app", "bundle/index.html"),
        ):
            page = Page(SITES / site / "_site" / route)
            self.assertNotIn("H-v0.8.0-darwin-arm64", page.content, (site, route))
            self.assertNotIn("harness-v0.8.0-", page.content, (site, route))
            self.assertNotIn("/releases/v0.8.0/downloads/", page.content, (site, route))
            self.assertIn(f"/releases/v{VERSION}/downloads/h_setup.ez", " ".join(page.links) + page.content)
        home = Page(SITES / "hiness.app/_site/index.html")
        self.assertIn(
            f"https://gitlab.com/parlant-co/harness/-/releases/v{VERSION}/downloads/H-v{VERSION}-darwin-arm64.dmg",
            home.links,
        )
        bundle = Page(SITES / "hiness.app/_site/bundle/index.html")
        self.assertIn(f"hdiutil attach H-v{VERSION}-darwin-arm64.dmg", bundle.content)
        self.assertIn(f"/releases/v{VERSION}/downloads/SHA256SUMS.sig", bundle.content)

    def test_hex_examples_match_published_release(self):
        # Public quickstarts follow verified Hex publication. The reference
        # bundled into the next Hex tarball documents that candidate instead.
        for source, version in (
            (ROOT / "README.md", HEX_VERSION),
            (ROOT / "docs/hexdocs.md", SOURCE_REFERENCE_VERSION),
            (SITES / "hiness.dev/manual/architecture.md", HEX_VERSION),
        ):
            self.assertIn(f'{{:harness, "~> {version}", hex: :hiness}}', source.read_text())
        reference = (ROOT / "docs/hexdocs.md").read_text()
        self.assertIn(f'This reference targets **{SOURCE_REFERENCE_VERSION}**', reference)
        manifest = (ROOT / "mix.exs").read_text()
        self.assertIn(f'@version "{SOURCE_REFERENCE_VERSION}"', manifest)
        page = Page(SITES / "hiness.dev/_site/docs/architecture/index.html")
        self.assertRegex(page.content, rf'\{{\s*:harness\s*,\s*"~> {re.escape(HEX_VERSION)}"\s*,\s*hex:\s*:hiness\s*\}}')
        for site in ("hiness.dev", "hiness.app"):
            page = Page(SITES / site / "_site/releases/index.html")
            self.assertIn(f"https://hiness.hexdocs.pm/{HEX_VERSION}/overview.html", page.links)
            self.assertIn(f"https://hex.pm/packages/hiness/{HEX_VERSION}", page.links)
            self.assertIn("https://hex.pm/packages/hiness/0.9.0", page.links)

    def test_no_versioned_artifacts_under_latest(self):
        pattern = re.compile(r'https://[^\s"<>]+(?:latest/downloads?|permalink/latest/downloads)/[^\s"<>]*v\d+\.\d+\.\d+')
        for site in ("hiness.dev", "hiness.app"):
            for path in (SITES / site / "_site").rglob("*.html"):
                self.assertIsNone(pattern.search(path.read_text()), str(path))

    def test_installer_copy_is_unchanged(self):
        self.assertEqual((ROOT / "scripts/install.sh").read_bytes(), (SITES / "hiness.dev/install.sh").read_bytes())


if __name__ == "__main__":
    unittest.main()
