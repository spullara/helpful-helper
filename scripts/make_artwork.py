#!/usr/bin/env python3
"""Draws the Holly app icon and splash artwork. Needs librsvg and imagemagick from Homebrew."""
import json
import math
import subprocess
from pathlib import Path

ASSETS = Path(__file__).resolve().parent.parent / "HelpfulHelper" / "Assets.xcassets"
INFO = {"author": "xcode", "version": 1}


def leaf(length, width, spikes=4):
    """A holly leaf along +x from the origin, with curves cut in between the spikes."""
    def edge(side):
        points = []
        for i in range(1, spikes + 1):
            t = i / (spikes + 1)
            points.append((length * t * 0.96, side * width / 2 * math.sin(math.pi * t ** 0.9) ** 0.85))
        return points

    top, bottom = edge(-1), edge(1)[::-1]
    outline = [(0, 0), *top, (length, 0), *bottom, (0, 0)]
    path = "M0,0"
    for (x0, y0), (x1, y1) in zip(outline, outline[1:]):
        path += f" Q{(x0 + x1) / 2:.1f},{(y0 + y1) / 2 * 0.62:.1f} {x1:.1f},{y1:.1f}"
    return path + "Z"


def art(gray=False, features=True):
    c = (lambda color, tone: tone) if gray else (lambda color, tone: color)
    leaf_path = leaf(400, 250)
    veins = "M30,0 H325 M110,0 L150,-52 M110,0 L150,52 M200,0 L238,-46 M200,0 L238,46"

    def one_leaf(transform, light, dark, tone):
        return (
            f'<g transform="{transform}"><path d="{leaf_path}" fill="{c(light, tone)}" stroke="{c(light, tone)}" '
            f'stroke-width="16" stroke-linejoin="round"/><path d="{veins}" stroke="{c(dark, "#6a6a6a")}" '
            f'stroke-width="9" stroke-linecap="round" fill="none" opacity=".75"/></g>'
        )

    def berry(x, y, r):
        return (
            f'<circle cx="{x}" cy="{y}" r="{r}" fill="{c("url(#berry)", "#d8d8d8")}"/>'
            f'<circle cx="{x - r * .3:.1f}" cy="{y - r * .34:.1f}" r="{r * .2:.1f}" fill="#fff" opacity=".85"/>'
        )

    def eye(x):
        return (
            f'<ellipse cx="{x}" cy="612" rx="37" ry="50" fill="{c("#173B2C", "#1c1c1c")}"/>'
            f'<circle cx="{x + 13}" cy="592" r="13" fill="#fff"/>'
        )

    # HollyFaceView draws the eyes and the mouth when they move.
    face = "" if not features else f"""{eye(404)}{eye(620)}
    <path d="M430,716 Q512,800 594,716" stroke="{c('#173B2C', '#1c1c1c')}" stroke-width="24" stroke-linecap="round" fill="none"/>"""

    return f"""
    <circle cx="512" cy="628" r="286" fill="{c('url(#face)', '#f2f2f2')}"/>
    <ellipse cx="318" cy="702" rx="44" ry="28" fill="{c('#F58E7C', '#bdbdbd')}" opacity=".6"/>
    <ellipse cx="706" cy="702" rx="44" ry="28" fill="{c('#F58E7C', '#bdbdbd')}" opacity=".6"/>
    {face}
    {one_leaf('translate(500 372) rotate(-165)', '#6FDB95', '#2C9A5C', '#a8a8a8')}
    {one_leaf('translate(524 372) rotate(-15)', '#4CC67C', '#1F8049', '#9a9a9a')}
    {berry(458, 342, 57)}{berry(566, 342, 57)}{berry(512, 262, 57)}"""


DEFS = """<defs>
<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#1B7B50"/><stop offset="1" stop-color="#0B4630"/></linearGradient>
<radialGradient id="face" cx=".4" cy=".3" r=".85"><stop offset="0" stop-color="#FFFDF7"/><stop offset="1" stop-color="#F6E3C8"/></radialGradient>
<radialGradient id="berry" cx=".35" cy=".3" r=".8"><stop offset="0" stop-color="#FF6B61"/><stop offset="1" stop-color="#CF2233"/></radialGradient>
</defs>"""


def render(path, size, body, view="0 0 1024 1024"):
    svg = f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view}">{DEFS}{body}</svg>'
    subprocess.run(["rsvg-convert", "-w", str(size), "-h", str(size), "-o", str(path)], input=svg.encode(), check=True)


def write_json(folder, content):
    (folder / "Contents.json").write_text(json.dumps({**content, "info": INFO}, indent=2) + "\n")


def main():
    icon = ASSETS / "AppIcon.appiconset"
    square = '<rect width="1024" height="1024" fill="{}"/>'
    render(icon / "holly.png", 1024, square.format("url(#bg)") + art())
    # The App Store refuses an icon with transparency.
    subprocess.run(["magick", icon / "holly.png", "-alpha", "off", icon / "holly.png"], check=True)
    render(icon / "holly-dark.png", 1024, art())
    render(icon / "holly-tinted.png", 1024, square.format("#000") + art(gray=True))
    images = [{"filename": "holly.png"}]
    for look in ("dark", "tinted"):
        images.append({"filename": f"holly-{look}.png", "appearances": [{"appearance": "luminosity", "value": look}]})
    write_json(icon, {"images": [{**i, "idiom": "universal", "platform": "ios", "size": "1024x1024"} for i in images]})

    for name, features in (("Holly", True), ("HollyHead", False)):
        folder = ASSETS / f"{name}.imageset"
        folder.mkdir(exist_ok=True)
        files = {scale: f"{name.lower()}@{scale}x.png" for scale in (1, 2, 3)}
        for scale, file in files.items():
            render(folder / file, 240 * scale, art(features=features), view="92 133 840 840")
        write_json(folder, {"images": [
            {"filename": file, "idiom": "universal", "scale": f"{scale}x"} for scale, file in files.items()]})

    color = ASSETS / "HollyGreen.colorset"
    color.mkdir(exist_ok=True)
    write_json(color, {"colors": [{"idiom": "universal", "color": {
        "color-space": "srgb",
        "components": {"red": "0x12", "green": "0x5E", "blue": "0x3F", "alpha": "1.000"}}}]})


if __name__ == "__main__":
    main()
