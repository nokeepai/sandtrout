#!/usr/bin/env python3
"""Lays out the README's banners, the social pictures and the pictures made of several captures.

The captures themselves (the other files in docs/images) are cut from real ones and are only placed here,
never drawn over. Needs Pillow:

    python3 docs/brand/make-pictures.py
"""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent.parent
IMAGES = ROOT / "docs/images"
FONT = ROOT / "Resources/Fonts/Geist.ttf"
CREAM, BROWN, NIGHT = (0xF5, 0xF0, 0xE1), (0x1C, 0x17, 0x14), (0x12, 0x0E, 0x0C)
SOFT_ON_BROWN, SOFT_ON_CREAM = (0xB5, 0xA8, 0x9B), (0x6B, 0x5F, 0x55)
THEMES = {"dark": (BROWN, CREAM, SOFT_ON_BROWN), "light": (CREAM, BROWN, SOFT_ON_CREAM)}
WORDS = ("Sandtrout", "Know which one needs you.", "Claude Code, Codex and Antigravity,\nside by side on your Mac.")


def font(size: float, weight: int) -> ImageFont.FreeTypeFont:
    face = ImageFont.truetype(str(FONT), round(size))
    face.set_variation_by_axes([weight])
    return face


def tracked(draw: ImageDraw.ImageDraw, at: tuple[float, float], text: str, face: ImageFont.FreeTypeFont,
            fill: tuple[int, int, int], tracking: float) -> None:
    """Text on a baseline with letters closer together, keeping the font's own kerning."""
    x, y = at
    for index, letter in enumerate(text):
        draw.text((x, y), letter, font=face, fill=fill, anchor="ls")
        x += face.getlength(text[index:index + 2]) - face.getlength(text[index + 1:index + 2]) + tracking * face.size


def words(picture: Image.Image, left: float, baseline: float, scale: float, theme: str) -> None:
    """The name with its baseline at `baseline`, and the two lines below it."""
    _, ink, soft = THEMES[theme]
    draw = ImageDraw.Draw(picture)
    tracked(draw, (left - 4 * scale, baseline), WORDS[0], font(100 * scale, 600), ink, -0.03)
    tracked(draw, (left, baseline + 64 * scale), WORDS[1], font(38 * scale, 500), ink, -0.02)
    for row, line in enumerate(WORDS[2].split("\n")):
        tracked(draw, (left, baseline + (112 + 33 * row) * scale), line, font(23 * scale, 400), soft, 0)


def mark(side: int) -> Image.Image:
    return Image.open(ROOT / "docs/brand/sandtrout.png").convert("RGBA").resize((side, side), Image.LANCZOS)


def place(picture: Image.Image, card: Image.Image, at: tuple[int, int], shadow: float) -> None:
    """A capture on the field, with a soft shadow under it."""
    under = Image.new("L", picture.size)
    under.paste(card.getchannel("A").point(lambda a: round(a * shadow)), (at[0], at[1] + 16))
    picture.paste((0, 0, 0), mask=under.filter(ImageFilter.GaussianBlur(26)))
    picture.paste(card, at, card)


def banner(theme: str) -> Image.Image:
    picture = Image.new("RGB", (2560, 800), THEMES[theme][0])
    words(picture, 160, 356, 2, theme)
    ring = mark(660)
    picture.paste(ring, (2560 - 160 - 660, 70), ring)
    return picture


def social(width: int, height: int) -> Image.Image:
    # Twice as large, then made smaller, so that the letters are smooth.
    picture = Image.new("RGB", (width * 2, height * 2), BROWN)
    ring = mark(232)
    top = height - 420
    picture.paste(ring, (144, top), ring)
    words(picture, 144, top + 232 + 236, 1.76, "dark")
    tiles = Image.open(IMAGES / "workspace-tiles.png").convert("RGBA")
    tiles = tiles.resize((1340, round(tiles.height * 1340 / tiles.width)), Image.LANCZOS)
    place(picture, tiles, (1240, 120), 0.5)
    return picture.resize((width, height), Image.LANCZOS)


def arranged(columns: list[list[str]], theme: str) -> Image.Image:
    """Captures at their own size in columns, each column in the middle."""
    edge, gap = 96, 56
    cards = [[Image.open(IMAGES / f"{name}.png").convert("RGBA") for name in column] for column in columns]
    widths = [max(card.width for card in column) for column in cards]
    heights = [sum(card.height for card in column) + gap * (len(column) - 1) for column in cards]
    size = sum(widths) + gap * (len(widths) - 1) + edge * 2, max(heights) + edge * 2
    picture = Image.new("RGB", size, NIGHT if theme == "dark" else CREAM)
    x = edge
    for column, width, height in zip(cards, widths, heights):
        y = (size[1] - height) // 2
        for card in column:
            place(picture, card, (x, y), 0.3)
            y += card.height + gap
        x += width + gap
    return picture


def main() -> None:
    for theme, ending in (("dark", ""), ("light", "-light")):
        banner(theme).save(IMAGES / f"banner-{theme}.png", optimize=True)
        arranged([["workspace-tiles"], ["activity"]], theme).save(IMAGES / f"workspace{ending}.png", optimize=True)
        arranged([["changes", "messages"], ["plan", "standup"]], theme).save(IMAGES / f"panels{ending}.png", optimize=True)
    social(1280, 640).save(IMAGES / "social-preview.png", optimize=True)
    social(1200, 630).save(IMAGES / "social-1200x630.png", optimize=True)


if __name__ == "__main__":
    main()
