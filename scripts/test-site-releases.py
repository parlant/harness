#!/usr/bin/env python3
"""Offline checks for the published H v0.12.1 website release.

Build both sites with make verify-prod first. Only local source and rendered
HTML are inspected; download availability remains a separate release gate.
"""

from html.parser import HTMLParser
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parent.parent
SITES = ROOT / "websites"
VERSION = "0.12.1"
# Native and Hex publication may complete at different times.
HEX_VERSION = "0.12.1"
SOURCE_REFERENCE_VERSION = "0.12.1"
# Actual native and Hex publication date.
RELEASE_DATE = "2026-12-31"
PREVIOUS_VERSION = "0.11.0"
PREVIOUS_DATE = "2026-12-29"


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
            self.assertLess(html.index('id="news-v0-12-1-subagent-models-usage"'), html.index('id="news-v0-11-0-live-code-mode"'))
            self.assertLess(html.index('id="news-v0-11-0-live-code-mode"'), html.index('id="news-v0-10-0-web-checkpoints"'))
            self.assertLess(html.index('id="v0-12-1"'), html.index('id="v0-11-0"'))
            self.assertLess(html.index('id="v0-11-0"'), html.index('id="v0-10-0"'))
            self.assertLess(html.index('id="v0-10-0"'), html.index('id="v0-9-0"'))
            self.assertLess(html.index('id="v0-9-0"'), html.index('id="v0-8-0"'))
            for version in (VERSION, PREVIOUS_VERSION, "0.10.0", "0.9.0"):
                self.assertIn(f"Release v{version}", html)
            for anchor in ("news-v0-12-1-subagent-models-usage", "v0-12-1"):
                article = html.split(f'id="{anchor}"', 1)[1].split("</article>", 1)[0]
                self.assertIn(f'<time datetime="{RELEASE_DATE}">{RELEASE_DATE}</time>', article)
            for anchor in ("news-v0-11-0-live-code-mode", "v0-11-0"):
                article = html.split(f'id="{anchor}"', 1)[1].split("</article>", 1)[0]
                self.assertIn(f'<time datetime="{PREVIOUS_DATE}">{PREVIOUS_DATE}</time>', article)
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
            examples = " ".join(page.links) + page.content
            self.assertEqual(set(re.findall(r"(?:H-v|harness-v)(\d+\.\d+\.\d+)", examples)), {VERSION}, (site, route))
            self.assertEqual(set(re.findall(r"/releases/v(\d+\.\d+\.\d+)/downloads/", examples)), {VERSION}, (site, route))
            self.assertIn(f"/releases/v{VERSION}/downloads/h_setup.ez", examples)
        home = Page(SITES / "hiness.app/_site/index.html")
        self.assertIn(
            f"https://gitlab.com/parlant-co/harness/-/releases/v{VERSION}/downloads/H-v{VERSION}-darwin-arm64.dmg",
            home.links,
        )
        bundle = Page(SITES / "hiness.app/_site/bundle/index.html")
        self.assertIn(f"hdiutil attach H-v{VERSION}-darwin-arm64.dmg", bundle.content)
        self.assertIn(f"/releases/v{VERSION}/downloads/SHA256SUMS.sig", bundle.content)

    def test_hex_examples_match_published_release(self):
        # Public quickstarts and the already-packaged reference now agree.
        # Hex publication and native artifact verification remain separate gates.
        for source, version in (
            (ROOT / "README.md", HEX_VERSION),
            (ROOT / "docs/hexdocs.md", SOURCE_REFERENCE_VERSION),
            (SITES / "hiness.dev/manual/architecture.md", HEX_VERSION),
        ):
            self.assertIn(f'{{:harness, "~> {version}", hex: :hiness}}', source.read_text())
        reference = (ROOT / "docs/hexdocs.md").read_text()
        self.assertIn(f'This reference targets **{SOURCE_REFERENCE_VERSION}**', reference)
        # The source candidate can advance before Hex and the public sites do.
        # Check the package's own declared version independently of published docs.
        manifest = (ROOT / "mix.exs").read_text()
        match = re.search(r'@version "(\d+\.\d+\.\d+)"', manifest)
        self.assertIsNotNone(match)
        self.assertGreaterEqual(
            tuple(map(int, match.group(1).split("."))),
            tuple(map(int, SOURCE_REFERENCE_VERSION.split("."))),
        )
        page = Page(SITES / "hiness.dev/_site/docs/architecture/index.html")
        self.assertRegex(page.content, rf'\{{\s*:harness\s*,\s*"~> {re.escape(HEX_VERSION)}"\s*,\s*hex:\s*:hiness\s*\}}')
        for site in ("hiness.dev", "hiness.app"):
            page = Page(SITES / site / "_site/releases/index.html")
            self.assertIn(f"https://hiness.hexdocs.pm/{HEX_VERSION}/overview.html", page.links)
            self.assertIn(f"https://hex.pm/packages/hiness/{HEX_VERSION}", page.links)
            self.assertIn("https://hex.pm/packages/hiness/0.11.0", page.links)
            self.assertIn("https://hiness.hexdocs.pm/0.11.0/overview.html", page.links)
            self.assertIn("https://hex.pm/packages/hiness/0.10.0", page.links)
            self.assertIn("https://hiness.hexdocs.pm/0.10.0/overview.html", page.links)
            self.assertIn("https://hex.pm/packages/hiness/0.9.0", page.links)

    def test_ledger_source_order_dates_and_history(self):
        ledger = (SITES / "shared/data/releases.yml").read_text()
        news, entries = ledger.split("news:\n", 1)[1].split("entries:\n", 1)
        self.assertTrue(news.startswith("  - id: v0-12-1-subagent-models-usage\n"))
        self.assertTrue(entries.startswith(f'  - version: "{VERSION}"\n'))
        for block in (news.split("  - id: ")[1], entries.split("  - version: ")[1]):
            self.assertIn(f'date: "{RELEASE_DATE}"', block)
        current, previous = entries.split('  - version: "0.11.0"', 1)
        self.assertIn('status: "Current release"', current)
        self.assertIn('status: "Previous release"', previous.split('  - version: "0.10.0"')[0])
        self.assertIn("provider-reported USD costs", current)
        self.assertIn("before provider dispatch", current)
        self.assertIn("Promise.all", previous)
        self.assertIn("protocol v2", previous)
        self.assertIn("never restarts it automatically", previous)
        for version in (PREVIOUS_VERSION, "0.10.0", "0.9.0", "0.8.0"):
            self.assertIn(f'H-v{version}-darwin-arm64.dmg', previous)
            self.assertIn(f'harness-v{version}-linux-arm64.tar.gz', previous)
            self.assertIn(f'harness-v{version}-linux-x86_64.tar.gz', previous)
            for site in ("hiness.dev", "hiness.app"):
                links = Page(SITES / site / "_site/releases/index.html").links
                self.assertIn(f'https://gitlab.com/parlant-co/harness/-/releases/v{version}', links)
                self.assertIn(f'https://github.com/parlant/harness/releases/tag/v{version}', links)

    def test_promoted_manual_has_no_candidate_labels(self):
        for route in ("features", "docs/setup", "docs/security", "docs/sessions", "docs/terminal", "docs/web", "docs/guides/file-review"):
            page = Page(SITES / "hiness.dev/_site" / route / "index.html")
            self.assertNotRegex(page.content, r"(?i)source candidate|native publication.{0,4}pending")
            self.assertFalse(any("try-code-mode-from-the-source-candidate" in link for link in page.links), route)
        setup = Page(SITES / "hiness.dev/_site/docs/setup/index.html")
        self.assertIn(f"Native {VERSION} bundles include", setup.content)
        self.assertIn("For a source or Hex installation", setup.content)
        security = Page(SITES / "hiness.dev/_site/docs/security/index.html")
        self.assertIn("authorized host tools still run with their existing permissions", security.content)
        self.assertIn("Interrupted JavaScript is never automatically restarted", security.content)
        self.assertIn("inspect the external state before explicitly retrying unsafe work", security.content)
        self.assertIn("use the direct tool's approval UI", security.content)
        self.assertIn("120-second runtime deadline", security.content)

    def test_no_versioned_artifacts_under_latest(self):
        pattern = re.compile(r'https://[^\s"<>]+(?:latest/downloads?|permalink/latest/downloads)/[^\s"<>]*v\d+\.\d+\.\d+')
        for site in ("hiness.dev", "hiness.app"):
            for path in (SITES / site / "_site").rglob("*.html"):
                self.assertIsNone(pattern.search(path.read_text()), str(path))

    def test_installer_copy_is_unchanged(self):
        self.assertEqual((ROOT / "scripts/install.sh").read_bytes(), (SITES / "hiness.dev/install.sh").read_bytes())


if __name__ == "__main__":
    unittest.main()
