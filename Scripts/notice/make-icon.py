#!/usr/bin/env python3
"""Scripts/notice/make-icon.py — draw AppIcon.icns: the Rykan V mark, white on
black, on Apple's 1024 px icon grid (an 824 px rounded square). Needs Pillow.
Run it only to change the icon; the .icns is checked in."""
import os

from PIL import Image, ImageDraw

# The mark from the site's logo, on its own 1140 px grid.
OUTLINE = [
    (36, 36), (333, 36), (560, 430), (787, 36), (1085, 36), (1085, 170), (812, 647), (751, 541),
    (981, 137), (848, 137), (621, 531), (752, 758), (691, 862), (561, 638), (431, 862), (36, 170),
]
HOLE = [(139, 137), (275, 137), (501, 531), (430, 652)]
POINT = [(436, 871), (685, 871), (561, 1090)]

SIDE = 4096  # four times the largest size, scaled down for smooth edges
K = SIDE / 1024


def draw():
    plate = Image.new("L", (SIDE, SIDE), 0)
    ImageDraw.Draw(plate).rounded_rectangle([100 * K, 100 * K, 924 * K, 924 * K], radius=185 * K, fill=255)
    shade = Image.linear_gradient("L").resize((SIDE, SIDE))
    top, bottom = Image.new("RGB", (SIDE, SIDE), (58, 58, 61)), Image.new("RGB", (SIDE, SIDE), (17, 17, 19))
    icon = Image.composite(bottom, top, shade)
    scale = 480 * K / 1049
    left, up = (1024 * K - 1121 * scale) / 2, 522 * K - 563 * scale
    pen = ImageDraw.Draw(icon)
    place = lambda points: [(left + x * scale, up + y * scale) for x, y in points]
    mark = Image.new("L", (SIDE, SIDE), 0)
    pen = ImageDraw.Draw(mark)
    pen.polygon(place(OUTLINE), 255)
    pen.polygon(place(HOLE), 0)
    pen.polygon(place(POINT), 255)
    icon.paste((255, 255, 255), (0, 0), mark)
    icon.putalpha(plate)
    return icon.resize((1024, 1024), Image.LANCZOS)


if __name__ == "__main__":
    draw().save(os.path.join(os.path.dirname(os.path.abspath(__file__)), "AppIcon.icns"))
