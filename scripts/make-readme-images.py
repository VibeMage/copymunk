#!/usr/bin/env python3
"""Shrink the store screenshots into the README gallery images and the GitHub social preview.

- Mac: art/store/0[2-5]-*.png → docs/assets/readme/, 1280 px wide (shown at 440 px)
- iPhone: art/store-ios/phone-0[145]-*.png → docs/assets/readme/, 600 px wide (shown at 270 px)
- art/store/01-panel-*.png → art/store/social-preview-*.png, 1280 × 640, uploaded by hand
  under Settings → General → Social preview (GitHub has no API for it)

Unlike make-site-shots.py, the store frames are kept whole: their baked-in headline doubles
as the caption in the README's table.

    python3 scripts/make-readme-images.py
"""
from pathlib import Path
from PIL import Image

REPO = Path(__file__).resolve().parent.parent
OUT = REPO / "docs" / "assets" / "readme"

GALLERY = [(REPO / "art" / "store" / name, 1280)
           for name in ("02-search", "03-preview", "04-pinboard", "05-shortcuts")]
GALLERY += [(REPO / "art" / "store-ios" / name, 600)
            for name in ("phone-01-history", "phone-04-share", "phone-05-quicksave")]


def shrink(base, width, lang):
    im = Image.open(f"{base}-{lang}.png").convert("RGB")
    im = im.resize((width, round(im.height * width / im.width)), Image.LANCZOS)
    path = OUT / f"{base.name}-{lang}.webp"
    im.save(path, "WEBP", quality=82, method=6)
    print(f"{path.relative_to(REPO)}  {im.size[0]}×{im.size[1]}  {path.stat().st_size // 1024} KB")


def social_preview(lang):
    # 2560×1600 → 1280×800, then trim 80 px off the top and bottom: the icon, headline
    # and the whole panel still fit inside 2:1.
    im = Image.open(REPO / "art" / "store" / f"01-panel-{lang}.png").convert("RGB")
    im = im.resize((1280, 800), Image.LANCZOS).crop((0, 80, 1280, 720))
    path = REPO / "art" / "store" / f"social-preview-{lang}.png"
    im.save(path, optimize=True)
    print(f"{path.relative_to(REPO)}  1280×640  {path.stat().st_size // 1024} KB")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for lang in ("en", "zh"):
        for base, width in GALLERY:
            shrink(base, width, lang)
        social_preview(lang)


if __name__ == "__main__":
    main()
