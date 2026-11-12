#!/usr/bin/env python3
"""Generate the minimal MeetAndNote typographic macOS icon set using Pillow."""

from __future__ import annotations

import json
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

REPO_ROOT = Path(__file__).resolve().parent.parent
APPICONSET = REPO_ROOT / "MeetAndNote" / "Assets.xcassets" / "AppIcon.appiconset"
SLOTS = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2),
         (256, 1), (256, 2), (512, 1), (512, 2)]
BACKGROUND = (245, 243, 238, 255)
FOREGROUND = (25, 32, 43, 255)
SECONDARY = (94, 102, 114, 255)


def _load_font(size: int) -> ImageFont.FreeTypeFont:
    candidates = [
        "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
        "/Library/Fonts/Arial Bold.ttf",
        "/System/Library/Fonts/SFNS.ttf",
    ]
    for path in candidates:
        if Path(path).is_file():
            try:
                return ImageFont.truetype(path, size)
            except OSError:
                continue
    raise RuntimeError("No suitable system font found; install Arial Bold or SFNS.")


def _draw_line(draw: ImageDraw.ImageDraw, text: str, center_y: float,
               font_size: int, size: int, color: tuple[int, ...]) -> None:
    font = _load_font(font_size)
    box = draw.textbbox((0, 0), text, font=font)
    width, height = box[2] - box[0], box[3] - box[1]
    if width > size * 0.73:
        raise ValueError(f"Wordmark exceeds safe area: {text}")
    draw.text(((size - width) / 2 - box[0], center_y - height / 2 - box[1]),
              text, font=font, fill=color)


def _render_tile(pixels: int, compact: bool) -> Image.Image:
    size = max(1024, pixels)
    image = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)
    inset = size * 0.055
    draw.rounded_rectangle(
        (inset, inset, size - inset, size - inset),
        radius=size * 0.20, fill=BACKGROUND,
        outline=(219, 218, 214, 255), width=max(1, round(size * 0.002)),
    )
    if compact:
        _draw_line(draw, "MN", size * 0.5, round(size * 0.43), size, FOREGROUND)
    else:
        _draw_line(draw, "Meet", size * 0.325, round(size * 0.255), size, FOREGROUND)
        _draw_line(draw, "And", size * 0.505, round(size * 0.125), size, SECONDARY)
        _draw_line(draw, "Note", size * 0.685, round(size * 0.255), size, FOREGROUND)
    return image.resize((pixels, pixels), Image.Resampling.LANCZOS)


def main() -> None:
    APPICONSET.mkdir(parents=True, exist_ok=True)
    contents = {"images": [], "info": {"author": "xcode", "version": 1}}
    for point, scale in SLOTS:
        suffix = f"@{scale}x" if scale > 1 else ""
        name = f"icon_{point}x{point}{suffix}.png"
        _render_tile(point * scale, compact=point <= 32).save(APPICONSET / name, "PNG")
        contents["images"].append({
            "filename": name, "idiom": "mac", "scale": f"{scale}x", "size": f"{point}x{point}",
        })
    (APPICONSET / "Contents.json").write_text(
        json.dumps(contents, indent=2) + "\n", encoding="utf-8"
    )
    print(f"Wrote {len(SLOTS)} typographic icons to {APPICONSET}")


if __name__ == "__main__":
    main()
