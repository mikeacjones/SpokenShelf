#!/usr/bin/env python3
"""Render the SpokenShelf app icon at 1024x1024.

Full-bleed: the icon IS the cream page. The top-right corner is
"folded" down to reveal an orange triangular flap (the
back of the page), and an orange audio waveform runs across the
middle. iOS applies its own rounded-corner mask, so we render a flat
square and let the OS handle the home-screen shape.
"""
from PIL import Image, ImageDraw, ImageFilter
from pathlib import Path

SIZE = 1024
OUT = Path(__file__).resolve().parent.parent / "SpokenShelf/Assets.xcassets/AppIcon.appiconset/icon-1024.png"

# Palette
PAGE_TOP = (250, 242, 228)   # warm cream (top edge)
PAGE_BOTTOM = (238, 226, 205) # slightly aged cream (bottom edge)
ACCENT = (232, 145, 58)      # signature orange #E8913A
ACCENT_DEEP = (176, 94, 26)  # shadow side of the fold
CREASE = (196, 168, 128)     # subtle crease shadow on the page


def cream_page() -> Image.Image:
    """Full-bleed cream page with a subtle vertical gradient for warmth."""
    img = Image.new("RGB", (SIZE, SIZE), PAGE_TOP)
    px = img.load()
    for y in range(SIZE):
        t = y / (SIZE - 1)
        t = t * t * (3 - 2 * t)  # smoothstep
        r = int(PAGE_TOP[0] * (1 - t) + PAGE_BOTTOM[0] * t)
        g = int(PAGE_TOP[1] * (1 - t) + PAGE_BOTTOM[1] * t)
        b = int(PAGE_TOP[2] * (1 - t) + PAGE_BOTTOM[2] * t)
        for x in range(SIZE):
            px[x, y] = (r, g, b)
    return img


def draw_dogear(base: Image.Image):
    """Fold the top-right corner. Fills the triangular region with
    orange to represent the back-of-page showing through."""
    # Fold ratio of the icon width — a chunky fold reads well at small
    # sizes.
    fold = int(SIZE * 0.36)
    tr_x, tr_y = SIZE, 0

    # A subtle soft shadow along the crease to suggest depth.
    crease_shadow = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    csd = ImageDraw.Draw(crease_shadow)
    # Thick band following the crease diagonal from (tr_x - fold, tr_y) to
    # (tr_x, tr_y + fold). Draw as a polygon offset inward.
    pad = 26
    csd.polygon(
        [
            (tr_x - fold - pad, tr_y + pad),
            (tr_x - fold, tr_y),
            (tr_x, tr_y + fold),
            (tr_x - pad, tr_y + fold + pad),
        ],
        fill=(0, 0, 0, 80),
    )
    base.alpha_composite(crease_shadow.filter(ImageFilter.GaussianBlur(16)))

    # The folded-down flap: an orange triangle occupying the top-right
    # corner, bounded by the crease line.
    flap = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    fd = ImageDraw.Draw(flap)
    # Primary flap color (the "back" of the page showing through).
    fd.polygon(
        [(tr_x - fold, tr_y), (tr_x, tr_y), (tr_x, tr_y + fold)],
        fill=ACCENT + (255,),
    )
    # A deeper-orange wedge along the crease edge to hint at the page
    # back being slightly shadowed where it was folded.
    fd.polygon(
        [
            (tr_x - fold, tr_y),
            (tr_x, tr_y + fold),
            (tr_x - fold * 0.35, tr_y + fold * 0.35),
        ],
        fill=ACCENT_DEEP + (140,),
    )
    base.alpha_composite(flap)

    # A subtle hairline along the crease to give it a crisp edge.
    line = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    ld = ImageDraw.Draw(line)
    ld.line(
        [(tr_x - fold, tr_y), (tr_x, tr_y + fold)],
        fill=CREASE + (180,),
        width=3,
    )
    base.alpha_composite(line)


def draw_waveform(base: Image.Image):
    cx = SIZE / 2
    cy = SIZE / 2 + 40  # nudged below true center to balance the fold

    bar_count = 9
    bar_width = 46
    bar_gap = 34
    total_w = bar_count * bar_width + (bar_count - 1) * bar_gap
    start_x = cx - total_w / 2

    envelope = [0.38, 0.66, 0.50, 0.86, 1.00, 0.78, 0.60, 0.44, 0.30]
    max_height = 420

    wave = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    wd = ImageDraw.Draw(wave)
    for i, amp in enumerate(envelope):
        h = max_height * amp
        x = start_x + i * (bar_width + bar_gap)
        y_top = cy - h / 2
        y_bot = cy + h / 2
        wd.rounded_rectangle(
            [x, y_top, x + bar_width, y_bot],
            radius=bar_width / 2,
            fill=ACCENT + (255,),
        )
    base.alpha_composite(wave)


def main():
    bg = cream_page().convert("RGBA")
    draw_waveform(bg)
    draw_dogear(bg)  # drawn last so the flap sits on top of the wave
                     # if the fold dips into the waveform region

    OUT.parent.mkdir(parents=True, exist_ok=True)
    bg.convert("RGB").save(OUT, "PNG")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
