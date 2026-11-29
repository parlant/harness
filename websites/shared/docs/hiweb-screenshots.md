# Homepage hiweb screenshots

These authorized captures show the real hiweb workbench. Both homepages share the
figure records in `data/hiweb.yml`, the `includes/hiweb.html` section, and the
privacy-reviewed WebPs in `assets/screenshots/`. Each image links directly to the
same safe WebP at its original pixel dimensions. The original PNGs are not shipped.

## Source and processing

| Published file | Authorized source filename | Processing |
| --- | --- | --- |
| `hiweb-inbox.webp` | `2026-11-26_desktop-inbox-detail_screenshot.png` | Opaque rectangle over the workspace path, labeled `[workspace path redacted]`; WebP quality 86. |
| `hiweb-mobile.webp` | `2026-11-26_mobile-session-input_screenshot.png` | WebP quality 84. |
| `hiweb-composer.webp` | `2026-11-26_desktop-input-detail_screenshot.png` | WebP quality 86. |

ImageMagick stripped metadata from all three outputs. The inbox redaction was
flattened before encoding. No source-directory paths belong in published records.
Review the actual full-size outputs whenever replacing an image, including all
text and controls. Do not substitute the sidebar capture, which exposes local
workspace details.

## Checks

Both sites' `make verify` runs `shared/scripts/verify_hiweb.rb`. The dependency-free
check reads WebP dimensions, enforces a 200 KB per-image budget, and checks section
placement, full-size links, alt text, and HTML dimensions. Visual privacy review
remains required; the dimension checker cannot detect sensitive image content.

Browser checks should cover both site palettes, wide and narrow widths, image
loading, full-size navigation, keyboard focus, native disclosures, and reduced
motion. The section itself adds no script or animation.

## Native macOS H.app screenshots

Both homepages share `data/native_macos.yml`, `includes/native-macos.html`,
`assets/css/native-macos.css`, and three lossless PNG window crops in
`assets/screenshots/` immediately after the `hiweb` section. Each image links
directly to its full-size lossless PNG.

| Published file | Archived source filename | Crop bounds (1920x1017) | Output size |
| --- | --- | --- | --- |
| `native-install.png` | `2026-11-26_native-install_screenshot.png` | `456,101..1376,537` | `920x436` |
| `native-menu.png` | `2026-11-26_native-menu_screenshot.png` | `1602,25..1899,222` | `297x197` |
| `native-setup.png` | `2026-11-26_native-setup_screenshot.png` | `630,83..1290,761` | `660x678` |

The originals were captured on `vm1` (macOS 15.5 arm64, `1920x1017`) and archived
byte-identically to Ocean and Dropbox under `Public/diy-harness/`. Crops are
lossless PNGs of the native window or menu surface only, excluding desktop
wallpaper, browser windows, and unrelated macOS chrome, with no retouching or
redaction. In `native-setup.png`, the text and right-edge scroll-view clipping are
preserved pixel-for-pixel from the original capture.

### Refresh cadence

Refresh native macOS screenshots only on major or minor releases when visible
native UI or bundle structure changes. Do not recapture or churn screenshots for
patch releases.

### Verification

`shared/scripts/verify_hiweb.rb` checks PNG IHDR dimensions, lossless PNG format,
section markup, alt text, full-size links, and homepage ordering
(`hero` -> `hiweb` -> `native-macos` -> `install`/`download`) across both sites.
