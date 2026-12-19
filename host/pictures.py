#!/usr/bin/env python3
"""Turn the raw RGB565 screens from host/render into PNGs and one contact sheet (needs Pillow)."""
import glob, os, sys
from PIL import Image, ImageDraw

out = sys.argv[1]
shots = []
for raw in sorted(glob.glob(os.path.join(out, "*.rgb565"))):
    data = open(raw, "rb").read()
    assert len(data) == 240 * 240 * 2, raw
    img = Image.frombytes("RGB", (240, 240), data, "raw", "BGR;16")  # little-endian RGB565
    png = raw[:-7] + ".png"
    img.save(png)
    os.remove(raw)
    shots.append((os.path.basename(png)[:-4], img))
cols, pad, cap = 4, 16, 22
rows = (len(shots) + cols - 1) // cols
sheet = Image.new("RGB", (pad + cols * (240 + pad), pad + rows * (240 + cap + pad)), (12, 12, 16))
d = ImageDraw.Draw(sheet)
for i, (name, img) in enumerate(shots):
    x = pad + (i % cols) * (240 + pad)
    y = pad + (i // cols) * (240 + cap + pad)
    sheet.paste(img, (x, y))
    d.text((x, y + 244), name, fill=(200, 200, 210))
sheet.save(os.path.join(out, "contact-sheet.png"))
print("PICTURES %d + contact-sheet.png in %s" % (len(shots), out))
