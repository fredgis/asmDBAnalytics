"""Render the README banner and the Fabric catalog artwork.

The pages in build/artwork are plain HTML and SVG. This script opens each one in
headless Chromium at the exact size Fabric expects, then writes optimised PNGs:

    docs/images/banner.png                      2073 x 455   README banner
    Workload/Manifest/assets/banner.png         1920 x 240   catalog banner, validated by Fabric
    Workload/Manifest/assets/get-started.png     960 x 540   Get started card
    Workload/Manifest/assets/gallery-*.png      1920 x 1080  At a glance carousel
    Workload/Manifest/assets/asmdb.png           256 x 256   item and catalog icon

The carousel frames the screenshots in docs/images. Each one is cropped to the
editor, so the Fabric navigation and workspace names stay out of the package.

Run from the repository root after the editor or a screenshot changes:

    python -m pip install -r build/requirements-artwork.txt
    python -m playwright install chromium
    python build/scripts/artwork.py

Text is set in Segoe UI. Render on Windows for the published images.
"""

from __future__ import annotations

import io
import json
import sys
from pathlib import Path
from urllib.parse import urlencode

from PIL import Image
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[2]
ARTWORK = ROOT / "build" / "artwork"
ASSETS = ROOT / "Workload" / "Manifest" / "assets"
IMAGES = ROOT / "docs" / "images"
LOGO = ROOT / "Workload" / "Frontend" / "public" / "assets" / "asmdb-logo.png"
MAX_ASSET_BYTES = 1_500_000

PAGES = [
    ("banner.html", IMAGES / "banner.png", (2073, 455)),
    ("catalog-banner.html", ASSETS / "banner.png", (1920, 240)),
    ("get-started.html", ASSETS / "get-started.png", (960, 540)),
]

# Crop boxes keep the editor and drop the Fabric top bar and navigation rail.
GALLERY = [
    (
        "gallery-sync-links.png",
        "sync-links.png",
        (84, 58, 2458, 1482),
        "Sync links",
        "Choose a premium asmDB database and a lakehouse. Creating the link generates its notebook and draws the lineage.",
    ),
    (
        "gallery-notebooks.png",
        "notebooks.png",
        (84, 58, 2459, 1482),
        "Notebooks",
        "Read the generated PySpark, run it now or set a native Fabric schedule. Run history comes from Fabric.",
    ),
    (
        "gallery-monitoring.png",
        "monitoring-dark.png",
        (0, 59, 2461, 1482),
        "Monitoring",
        "Each link is Active, Planned or Warning, computed from the notebook's own job history.",
    ),
    (
        "gallery-theme.png",
        "notebooks-dark.png",
        (0, 61, 2453, 1487),
        "Light or dark",
        "The editor uses Fabric UX tokens and follows the host theme, or the theme you choose.",
    ),
]


def save_png(data: bytes | Image.Image, target: Path, size: tuple[int, int], limit: int | None = MAX_ASSET_BYTES) -> None:
    image = data if isinstance(data, Image.Image) else Image.open(io.BytesIO(data))
    image = image.convert("RGBA" if target.name == "asmdb.png" else "RGB")
    if image.size != size:
        raise SystemExit(f"{target.name}: expected {size[0]}x{size[1]}, rendered {image.size[0]}x{image.size[1]}")
    target.parent.mkdir(parents=True, exist_ok=True)
    image.save(target, "PNG", optimize=True)
    length = target.stat().st_size
    if limit and length > limit:
        raise SystemExit(f"{target.name}: {length:,} bytes exceeds the {limit:,} byte Fabric limit")
    print(f"{target.relative_to(ROOT).as_posix():48} {size[0]:>4} x {size[1]:<4} {length:>10,} bytes")


def main() -> None:
    missing = [path for path in [LOGO, *(IMAGES / shot for _, shot, *_ in GALLERY)] if not path.exists()]
    if missing:
        raise SystemExit("Missing source image: " + ", ".join(str(path) for path in missing))

    with sync_playwright() as playwright:
        browser = playwright.chromium.launch()
        try:
            for page_name, target, size in PAGES:
                page = browser.new_page(viewport={"width": size[0], "height": size[1]}, device_scale_factor=1)
                page.goto((ARTWORK / page_name).as_uri())
                page.wait_for_load_state("networkidle")
                page.evaluate("document.fonts.ready")
                save_png(page.screenshot(type="png"), target, size, None if target.parent == IMAGES else MAX_ASSET_BYTES)
                page.close()

            for name, shot, crop, title, caption in GALLERY:
                with Image.open(IMAGES / shot) as source:
                    width, height = source.size
                query = urlencode({
                    "shot": f"../../docs/images/{shot}",
                    "size": json.dumps([width, height]),
                    "crop": json.dumps(crop),
                    "title": title,
                    "caption": caption,
                })
                page = browser.new_page(viewport={"width": 1920, "height": 1080}, device_scale_factor=1)
                page.goto(f"{(ARTWORK / 'gallery.html').as_uri()}?{query}")
                page.wait_for_load_state("networkidle")
                page.wait_for_function("document.body.dataset.ready === 'true'")
                save_png(page.screenshot(type="png"), ASSETS / name, (1920, 1080))
                page.close()
        finally:
            browser.close()

    with Image.open(LOGO) as logo:
        save_png(logo.convert("RGBA").resize((256, 256), Image.Resampling.LANCZOS), ASSETS / "asmdb.png", (256, 256))


if __name__ == "__main__":
    sys.exit(main())
