"""Draws the Lossless Studio logo (same idea as the desktop icon: two joined frames and a play
mark on a blue-to-teal gradient), optionally with an avatar badge in the top-right corner.

usage: make_logo.py <avatar.png or -> <out_dir>
Writes: logo.png (rounded, transparent corners), icon_square.png (full bleed, no alpha),
        adaptive_fg.png / adaptive_bg.png (Android adaptive icon layers), each 1024 px.
"""
import sys
from PIL import Image, ImageDraw, ImageFilter

S = 1024
SS = 3  # supersampling


def gradient(size):
    a, b = (124, 148, 255), (92, 210, 198)
    small = Image.new("RGB", (64, 64))
    px = small.load()
    for y in range(64):
        for x in range(64):
            t = (x + y) / 126
            px[x, y] = tuple(round(a[i] + (b[i] - a[i]) * t) for i in range(3))
    return small.resize((size, size), Image.BICUBIC)


def glyph(avatar, scale):
    """Frames, play mark and badge on a transparent layer; `scale` shrinks it about the centre."""
    n = S * SS
    layer = Image.new("RGBA", (n, n), (0, 0, 0, 0))

    def p(v):  # fraction of the icon -> pixels, scaled about the centre
        return (0.5 + (v - 0.5) * scale) * n

    def box(x0, y0, x1, y1):
        return [p(x0), p(y0), p(x1), p(y1)]

    r = 0.055 * scale * n
    # Back frame (the clip joined on the left).
    back = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    ImageDraw.Draw(back).rounded_rectangle(box(0.17, 0.30, 0.60, 0.70), r, fill=(255, 255, 255, 110))
    layer.alpha_composite(back)
    # Soft shadow under the front frame.
    sh = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    ImageDraw.Draw(sh).rounded_rectangle(box(0.40, 0.285, 0.83, 0.735), r, fill=(30, 40, 110, 70))
    layer.alpha_composite(sh.filter(ImageFilter.GaussianBlur(0.02 * scale * n)))
    # Front frame and play mark.
    d = ImageDraw.Draw(layer)
    d.rounded_rectangle(box(0.39, 0.27, 0.83, 0.73), r, fill=(246, 249, 254, 255))
    cx, cy, t = 0.615, 0.5, 0.085
    d.polygon([(p(cx - t * 0.8), p(cy - t)), (p(cx - t * 0.8), p(cy + t)), (p(cx + t), p(cy))], fill=(72, 90, 220, 255))

    if avatar is not None:
        bc, br = (0.80, 0.235), 0.155  # badge centre and radius
        ring = 0.018
        shb = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        ImageDraw.Draw(shb).ellipse(box(bc[0] - br, bc[1] - br + 0.012, bc[0] + br, bc[1] + br + 0.012), fill=(30, 40, 110, 90))
        layer.alpha_composite(shb.filter(ImageFilter.GaussianBlur(0.016 * scale * n)))
        d = ImageDraw.Draw(layer)
        d.ellipse(box(bc[0] - br, bc[1] - br, bc[0] + br, bc[1] + br), fill=(255, 255, 255, 255))
        inner = br - ring
        size = round(2 * inner * scale * n)
        av = Image.new("RGBA", avatar.size, (255, 255, 255, 255))
        av.alpha_composite(avatar.convert("RGBA"))
        av = av.resize((size, size), Image.LANCZOS)
        mask = Image.new("L", (size, size), 0)
        ImageDraw.Draw(mask).ellipse([0, 0, size - 1, size - 1], fill=255)
        layer.paste(av, (round(p(bc[0] - inner)), round(p(bc[1] - inner))), mask)
    return layer.resize((S, S), Image.LANCZOS)


def main():
    avatar = None if sys.argv[1] == "-" else Image.open(sys.argv[1])
    out = sys.argv[2]
    bg = gradient(S).convert("RGBA")

    square = bg.copy()
    square.alpha_composite(glyph(avatar, 1.0))
    square.convert("RGB").save(f"{out}/icon_square.png")

    mask = Image.new("L", (S * SS, S * SS), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, S * SS - 1, S * SS - 1], 0.225 * S * SS, fill=255)
    logo = square.copy()
    logo.putalpha(mask.resize((S, S), Image.LANCZOS))
    logo.save(f"{out}/logo.png")

    # Android adaptive icon: the launcher crops to the middle 2/3, so the drawing is smaller.
    glyph(avatar, 0.56).save(f"{out}/adaptive_fg.png")
    bg.convert("RGB").save(f"{out}/adaptive_bg.png")


main()
