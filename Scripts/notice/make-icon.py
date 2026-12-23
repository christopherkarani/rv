#!/usr/bin/env python3
"""Scripts/notice/make-icon.py — draw AppIcon.icns: rv's icon (the white V on
black from rykanv.com's favicon) on Apple's 1024 px icon grid, an 824 px
rounded square. Needs Pillow. Run it only to change the icon; the .icns is
checked in."""
import os

from PIL import Image, ImageDraw

# The V, on the favicon's 512 px grid.
SHAPES = [
    [(92, 141), (166, 141), (247, 281), (210, 347)],
    [(281, 141), (420, 141), (302, 347), (265, 281), (307, 208), (244, 208)],
    [(256, 298), (293, 362), (289, 370), (223, 370), (219, 362)],
]

SIDE = 4096  # four times the largest size, scaled down for smooth edges
K = SIDE / 1024


def draw():
    plate = Image.new("L", (SIDE, SIDE), 0)
    ImageDraw.Draw(plate).rounded_rectangle([100 * K, 100 * K, 924 * K, 924 * K], radius=185 * K, fill=255)
    icon = Image.new("RGB", (SIDE, SIDE), (0, 0, 0))
    pen = ImageDraw.Draw(icon)
    scale = 824 / 512
    for shape in SHAPES:
        pen.polygon([((100 + x * scale) * K, (100 + y * scale) * K) for x, y in shape], (244, 244, 244))
    icon.putalpha(plate)
    return icon.resize((1024, 1024), Image.LANCZOS)


if __name__ == "__main__":
    draw().save(os.path.join(os.path.dirname(os.path.abspath(__file__)), "AppIcon.icns"))
