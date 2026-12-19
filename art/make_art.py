#!/usr/bin/env python3
"""Cover art for the watch's screens, in the Web4OS style.
240x240 SVG each: the page colour, one or two soft glows in a department hue, and 1px line work at low strength,
so text and cards stay readable on top. Run: python3 make_art.py <out dir> [<second out dir> ...]"""
import math, sys, os
BG = "#16161F"; GOLD = "#E2C87A"; GOLD_D = "#C9A84C"; CYAN = "#22D3EE"; GREEN = "#34D399"; VIOLET = "#C084FC"

def glow(i, cx, cy, r, col, a):
    return (f'<radialGradient id="g{i}" gradientUnits="userSpaceOnUse" cx="{cx}" cy="{cy}" r="{r}">'
            f'<stop offset="0" stop-color="{col}" stop-opacity="{a}"/><stop offset="1" stop-color="{col}" stop-opacity="0"/></radialGradient>')

def svg(glows, body, base=BG, extra_defs=""):
    defs = "".join(glow(i, *g) for i, g in enumerate(glows)) + extra_defs
    rects = "".join(f'<rect width="240" height="240" fill="url(#g{i})"/>' for i in range(len(glows)))
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 240" width="240" height="240">'
            f'<defs>{defs}</defs><rect width="240" height="240" fill="{base}"/>{rects}'
            f'<g fill="none" stroke-linecap="round" stroke-linejoin="round">{body}</g></svg>\n')

def flower(cx, cy, r, col, a):
    """The flower of life from the Web4OS logo: the hex lattice of equal circles, cut by the outer ring (3r), with the logo's double ring."""
    R = 3 * r; pts = []
    for i in range(-5, 6):
        for j in range(-5, 6):
            x = r * (i + j / 2); y = r * j * math.sqrt(3) / 2
            if math.hypot(x, y) <= 4.01 * r: pts.append((x, y))
    out = f'<clipPath id="fc"><circle cx="{cx}" cy="{cy}" r="{R}"/></clipPath><g clip-path="url(#fc)">'
    for x, y in pts:
        d = math.hypot(x, y)
        out += f'<circle cx="{cx + x:.2f}" cy="{cy + y:.2f}" r="{r}" stroke="{col}" stroke-opacity="{a if d <= 2.01 * r else a * .6:.3f}" stroke-width="1"/>'
    out += '</g>'
    out += f'<circle cx="{cx}" cy="{cy}" r="{R}" stroke="{col}" stroke-opacity="{a * 1.9:.3f}" stroke-width="1"/>'
    out += f'<circle cx="{cx}" cy="{cy}" r="{R + 4}" stroke="{col}" stroke-opacity="{a * 1.1:.3f}" stroke-width="1"/>'
    for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
        out += f'<path d="M{cx + dx * (R + 8)} {cy + dy * (R + 8)} L{cx + dx * (R + 16)} {cy + dy * (R + 16)}" stroke="{col}" stroke-opacity="{a * 1.4:.3f}" stroke-width="1"/>'
    return out

def home():
    # The Web4OS logo drawn into the face: its flower of life behind everything, its wordmark (the gold 4, OS beneath) at the top.
    b = flower(120, 122, 35, GOLD, .13)
    font = "font-family='Inter, system-ui, -apple-system, Helvetica, Arial, sans-serif'"
    b += (f'<text x="120" y="42" text-anchor="middle" {font} font-size="19" font-weight="700" letter-spacing="-0.4" stroke="none">'
          f'<tspan fill="#E8E8ED">web</tspan><tspan fill="{GOLD}">4</tspan></text>'
          f'<text x="121.5" y="54" text-anchor="middle" {font} font-size="8" font-weight="600" letter-spacing="3" fill="#8B8B96" stroke="none">OS</text>')
    return svg([(34, 18, 180, GOLD_D, .24), (214, 236, 150, GOLD_D, .12)], b)

def card():
    # The full card, for reading: quiet. One soft gold light at the top and a hairline down the left edge.
    b = f'<path d="M7 34 L7 206" stroke="{GOLD}" stroke-opacity=".22" stroke-width="1"/>'
    b += f'<circle cx="7" cy="34" r="2" fill="{GOLD}" fill-opacity=".7" stroke="none"/>'
    return svg([(120, -30, 170, GOLD_D, .16)], b)

def needs():
    b = ""
    for r, a in ((70, .26), (104, .17), (138, .11), (172, .06)):
        b += f'<circle cx="214" cy="226" r="{r}" stroke="{GOLD}" stroke-opacity="{a}" stroke-width="1"/>'
    for k in range(7):
        x0 = -20 + k * 26
        b += f'<path d="M{x0} -10 L214 226" stroke="{GOLD}" stroke-opacity="{.035 + .012 * k:.3f}" stroke-width="1"/>'
    return svg([(210, 224, 190, GOLD_D, .30), (20, 10, 120, GOLD_D, .08)], b)

def phone():
    grad = (f'<linearGradient id="l" gradientUnits="userSpaceOnUse" x1="20" y1="20" x2="200" y2="230">'
            f'<stop offset="0" stop-color="{VIOLET}"/><stop offset="1" stop-color="{GOLD}"/></linearGradient>')
    b = ""
    for k, a in enumerate((.42, .22, .12)):
        o = k * 18
        b += f'<path d="M{-10 - o} {60 + o} C 60 {40 + o}, 150 {110 + o}, {250 + o} {236 - o * .2:.0f}" stroke="url(#l)" stroke-opacity="{a}" stroke-width="1" {"stroke-dasharray=\'2 7\'" if k else ""}/>'
    for t in (.18, .42, .66, .88):
        x = -10 + 260 * t; y = 60 + 150 * t * t + 26 * t
        b += f'<circle cx="{x:.1f}" cy="{y:.1f}" r="2.2" fill="{GOLD if t > .5 else VIOLET}" fill-opacity=".75" stroke="none"/>'
    return svg([(26, 24, 170, VIOLET, .20), (206, 232, 170, GOLD_D, .22)], b, extra_defs=grad)

def listen():
    b = ""
    for k in range(9):
        r = 34 + k * 22
        b += f'<circle cx="120" cy="82" r="{r}" stroke="{CYAN}" stroke-opacity="{max(.03, .26 - k * .03):.3f}" stroke-width="1"/>'
    return svg([(120, 82, 170, CYAN, .22), (120, 250, 120, CYAN, .07)], b)

def said():
    grad = (f'<linearGradient id="l" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="240" y2="0">'
            f'<stop offset="0" stop-color="{CYAN}"/><stop offset="1" stop-color="{GOLD}"/></linearGradient>')
    b = ""
    for k in range(6):
        y0 = 150 + k * 16; amp = 10 + k * 2; ph = k * .7
        pts = " ".join(f"{x},{y0 + amp * math.sin(x / 38 + ph):.1f}" for x in range(-4, 248, 6))
        b += f'<polyline points="{pts}" stroke="url(#l)" stroke-opacity="{.30 - k * .04:.2f}" stroke-width="1"/>'
    return svg([(14, 30, 150, CYAN, .14), (222, 226, 170, GOLD_D, .22)], b, extra_defs=grad)

def now():
    nodes = [(212, 26), (232, 84), (196, 122), (226, 176), (180, 214), (120, 232), (52, 222), (14, 180)]
    b = ""
    for (x1, y1), (x2, y2) in zip(nodes, nodes[1:]):
        mx, my = (x1 + x2) / 2 + 14, (y1 + y2) / 2 - 10
        b += f'<path d="M{x1} {y1} Q {mx:.0f} {my:.0f} {x2} {y2}" stroke="{GREEN}" stroke-opacity=".20" stroke-width="1"/>'
    for i, (x, y) in enumerate(nodes):
        b += f'<circle cx="{x}" cy="{y}" r="{4 if i % 3 == 0 else 3}" stroke="{GREEN}" stroke-opacity=".55" stroke-width="1.2" fill="{BG}"/>'
    b += f'<circle cx="212" cy="26" r="1.6" fill="{GREEN}" stroke="none"/>'
    return svg([(214, 18, 170, GREEN, .20), (20, 236, 130, GREEN, .09)], b)

def prompts():
    b = ""
    for k in range(9):
        o = -120 + k * 44
        b += f'<path d="M{o} 250 L{o + 150} -10" stroke="{VIOLET}" stroke-opacity="{.05 + (k % 3) * .035:.3f}" stroke-width="1"/>'
    for x, y, s in ((206, 34, 7), (224, 196, 5), (22, 206, 6), (182, 226, 3.5)):
        b += (f'<path d="M{x - s} {y} L{x + s} {y} M{x} {y - s} L{x} {y + s}" stroke="{VIOLET}" stroke-opacity=".6" stroke-width="1.2"/>')
    return svg([(18, 232, 190, VIOLET, .24), (226, 16, 120, VIOLET, .10)], b)

def locked():
    b = ""
    for r, a, d in ((44, .20, ""), (62, .12, ""), (80, .08, "stroke-dasharray='2 6'"), (104, .05, "stroke-dasharray='1 9'")):
        b += f'<circle cx="120" cy="91" r="{r}" stroke="{GOLD}" stroke-opacity="{a}" stroke-width="1" {d}/>'
    return svg([(120, 91, 110, GOLD_D, .13)], b, base="#111118")

ART = {"home": home, "needs-you": needs, "open-on-phone": phone, "listening": listen, "you-said": said, "now": now, "prompts": prompts, "locked": locked, "card": card}
if __name__ == "__main__":
    for out in sys.argv[1:]:
        os.makedirs(out, exist_ok=True)
        for name, fn in ART.items():
            open(os.path.join(out, f"{name}.svg"), "w").write(fn())
    print("wrote", len(ART), "x", len(sys.argv) - 1)
