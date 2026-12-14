#!/usr/bin/env python3
"""Generate crisp 192x192 Unified Wall OS Status Crown launcher icon PNG."""
from pathlib import Path
from PIL import Image, ImageDraw

OUT_DIR = Path(__file__).resolve().parent / "res" / "drawable-xxhdpi"
OUT_DIR.mkdir(parents=True, exist_ok=True)

sz = 192
im = Image.new("RGBA", (sz, sz), (0, 0, 0, 0))
d = ImageDraw.Draw(im)

d.rounded_rectangle((6, 6, sz - 7, sz - 7), radius=42, fill=(9, 15, 28, 255), outline=(56, 189, 248, 255), width=5)
d.rounded_rectangle((14, 14, sz - 15, sz - 15), radius=35, fill=(13, 22, 40, 255), outline=(30, 41, 59, 255), width=2)
d.rounded_rectangle((24, 68, sz - 24, 124), radius=28, fill=(35, 40, 52, 255), outline=(105, 119, 140, 255), width=4)
d.rounded_rectangle((38, 90, 58, 102), radius=6, fill=(245, 158, 11, 255))
d.rounded_rectangle((sz - 58, 90, sz - 38, 102), radius=6, fill=(74, 222, 128, 255))

cx, cy = sz // 2, 96
d.ellipse((cx - 38, cy - 38, cx + 38, cy + 38), fill=(35, 40, 52, 255), outline=(105, 119, 140, 255), width=4)
d.ellipse((cx - 29, cy - 29, cx + 29, cy + 29), fill=(0, 0, 0, 255), outline=(56, 189, 248, 255), width=4)
d.line([(cx - 14, cy - 2), (cx, cy - 14), (cx + 14, cy - 2)], fill=(248, 250, 252, 255), width=4)
d.rectangle((cx - 9, cy - 2, cx + 9, cy + 13), outline=(248, 250, 252, 255), width=3)

out_path = OUT_DIR / "ic_launcher.png"
im.save(out_path, "PNG")
print("Generated:", out_path)
