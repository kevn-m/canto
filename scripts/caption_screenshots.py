#!/usr/bin/env python3
"""Overlay story captions on the captured store screenshots.

Reads build/screenshots/*.png (from store_screenshots.sh), writes
build/screenshots-captioned/ with the same names: brand-navy backdrop,
caption in the app's Silkscreen pixel face, screenshot scaled beneath
with rounded corners and a gilded edge. Output stays 1320x2868 so
upload_screenshots.py accepts it unchanged (point it at --dir
build/screenshots-captioned).

Keep captions inside CAPTIONS: a re-shoot never loses them.
"""
import pathlib
import sys

from PIL import Image, ImageDraw, ImageFont

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "build" / "screenshots"
OUT = ROOT / "build" / "screenshots-captioned"
FONT = ROOT / "Canto" / "Resources" / "Fonts" / "Silkscreen-Bold.ttf"

W, H = 1320, 2868
NAVY = (29, 43, 83)        # GameTheme.navy #1D2B53
DEEP_NAVY = (14, 20, 42)   # GameTheme.deepNavy
CREAM = (255, 241, 232)    # GameTheme.cream #FFF1E8
GOLD = (255, 163, 0)       # GameTheme.gold #FFA300

CAPTIONS = {
    "01-lookup": ["Say it, hear it,", "keep it"],
    "02-battle": ["Battle to", "remember it"],
    "03-deck": ["Grow your deck", "of words"],
    "04-climb": ["Climb", "the tower"],
    "05-shop": ["Earn gear", "as you learn"],
    "06-onboarding": ["Cantonese,", "for keeps"],
}

SHOT_WIDTH = 1150
SHOT_TOP = 460
FONT_SIZE = 104
LINE_GAP = 28
TEXT_TOP = 130


def backdrop() -> Image.Image:
    img = Image.new("RGB", (W, H))
    top, bottom = NAVY, DEEP_NAVY
    for y in range(H):
        t = y / (H - 1)
        row = tuple(round(a + (b - a) * t) for a, b in zip(top, bottom))
        img.paste(Image.new("RGB", (W, 1), row), (0, y))
    return img


def draw_caption(img: Image.Image, lines: list[str]) -> None:
    draw = ImageDraw.Draw(img)
    font = ImageFont.truetype(str(FONT), FONT_SIZE)
    y = TEXT_TOP
    for line in lines:
        w = draw.textlength(line, font=font)
        x = (W - w) / 2
        draw.text((x + 6, y + 8), line, font=font, fill=DEEP_NAVY)
        draw.text((x, y), line, font=font, fill=CREAM)
        y += FONT_SIZE + LINE_GAP


def place_shot(img: Image.Image, shot: Image.Image) -> None:
    scale = SHOT_WIDTH / shot.width
    shot = shot.resize((SHOT_WIDTH, round(shot.height * scale)), Image.LANCZOS)
    radius = 64
    mask = Image.new("L", shot.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        (0, 0, shot.width - 1, shot.height - 1), radius=radius, fill=255
    )
    x = (W - shot.width) // 2
    img.paste(shot, (x, SHOT_TOP), mask)
    ImageDraw.Draw(img).rounded_rectangle(
        (x, SHOT_TOP, x + shot.width - 1, SHOT_TOP + shot.height - 1),
        radius=radius, outline=GOLD, width=6,
    )


def main() -> int:
    pngs = sorted(SRC.glob("*.png"))
    if not pngs:
        print(f"error: no PNGs in {SRC} — run scripts/store_screenshots.sh first", file=sys.stderr)
        return 1
    OUT.mkdir(parents=True, exist_ok=True)
    for png in pngs:
        stem = png.stem
        if stem not in CAPTIONS:
            print(f"error: no caption for {stem} — add it to CAPTIONS", file=sys.stderr)
            return 1
        canvas = backdrop()
        draw_caption(canvas, CAPTIONS[stem])
        place_shot(canvas, Image.open(png).convert("RGB"))
        if canvas.size != (W, H):
            print(f"error: {stem} came out {canvas.size}, want {(W, H)}", file=sys.stderr)
            return 1
        canvas.save(OUT / png.name)
        print(f"  {png.name}")
    print(f"CAPTIONED_DIR: {OUT}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
