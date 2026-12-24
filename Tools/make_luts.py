#!/usr/bin/env python3
"""Generate ClipGrade's own .cube LUTs for DJI footage.

D-Cinelike: DJI publishes no official LUT for the Mini 3 Pro, so these are built
from measured footage: D-Cinelike lifts blacks (~Y31 instead of Y16), compresses
contrast, and records very low saturation.

  DCinelike_to_Rec709.cube   technical conversion (neutral, use as base)
  Look_GoldenHour.cube       base + warm highlights, soft matte blacks
  Look_TealOrange.cube       base + teal shadows / orange highlights
  Look_NordicMoody.cube      base + cool, lower-saturation, deeper contrast

D-Log and D-Log M: scene light is recovered from the log curve, moved to Rec.709
primaries and rolled off into white. No DJI LUT data is used or included; sources
are given next to the constants below, licences in Resources/LUTs/LICENSES.md.

  DLogM_to_Rec709.cube         D-Log M (Mini 4/5 Pro, Air 3/3S, Mavic 3/4 Pro, Flip, Avata 2 ...)
  DLog_to_Rec709.cube          D-Log on the Mavic 3 and 4 Pro (Rec.709 primaries)
  DLog_DGamut_to_Rec709.cube   D-Log / D-Gamut (Zenmuse X5S, X7, X9)

Usage: python3 make_luts.py <output_dir> [size]
"""
import math
import os
import sys

SIZE = 33
LUMA = (0.2126, 0.7152, 0.0722)  # Rec.709


def clamp(x, lo=0.0, hi=1.0):
    return lo if x < lo else hi if x > hi else x


def monotone_curve(points):
    """Fritsch-Carlson monotone cubic through (x, y) control points."""
    xs = [p[0] for p in points]
    ys = [p[1] for p in points]
    n = len(points)
    d = [(ys[i + 1] - ys[i]) / (xs[i + 1] - xs[i]) for i in range(n - 1)]
    m = [d[0]] + [0.0] * (n - 2) + [d[-1]]
    for i in range(1, n - 1):
        m[i] = 0.0 if d[i - 1] * d[i] <= 0 else (d[i - 1] + d[i]) / 2
    for i in range(n - 1):
        if d[i] == 0:
            m[i] = m[i + 1] = 0.0
            continue
        a, b = m[i] / d[i], m[i + 1] / d[i]
        s = a * a + b * b
        if s > 9:
            t = 3 / math.sqrt(s)
            m[i], m[i + 1] = t * a * d[i], t * b * d[i]

    def f(x):
        x = clamp(x)
        for i in range(n - 1):
            if x <= xs[i + 1]:
                break
        h = xs[i + 1] - xs[i]
        t = (x - xs[i]) / h
        t2, t3 = t * t, t * t * t
        return ((2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h * m[i]
                + (-2 * t3 + 3 * t2) * ys[i + 1] + (t3 - t2) * h * m[i + 1])
    return f


def luma(r, g, b):
    return LUMA[0] * r + LUMA[1] * g + LUMA[2] * b


def saturate(r, g, b, amount):
    y = luma(r, g, b)
    return y + (r - y) * amount, y + (g - y) * amount, y + (b - y) * amount


# ---- base: D-Cinelike -> Rec.709 -----------------------------------------
BLACK = 0.055   # measured D-Cinelike black floor (full-range RGB)
WHITE = 0.995
base_curve = monotone_curve([
    (0.00, 0.000),
    (0.10, 0.060),
    (0.25, 0.200),
    (0.45, 0.440),
    (0.65, 0.680),
    (0.82, 0.860),
    (1.00, 0.985),   # tiny highlight rolloff so the sun doesn't clip hard
])


def base(r, g, b):
    rgb = [clamp((c - BLACK) / (WHITE - BLACK)) for c in (r, g, b)]
    r, g, b = (base_curve(c) for c in rgb)
    # mild cooling to offset the warm cast D-Cinelike gives backlit haze
    r, b = r * 0.985, b * 1.015
    # saturation boost, eased off in deep shadows / bright highlights and
    # held back on warm (orange/red) hues so haze and sun flare stay natural
    y = luma(r, g, b)
    warmth = clamp((r - b) * 4)
    sat = 1.0 + 0.45 * (1 - abs(2 * y - 1) ** 2) * (1 - 0.6 * warmth)
    return saturate(r, g, b, sat)


# ---- creative looks --------------------------------------------------------
def split_tone(r, g, b, shadow, highlight, strength=1.0):
    """Add tint vectors weighted by luminance (shadows vs highlights)."""
    y = clamp(luma(r, g, b))
    ws = (1 - y) ** 2 * strength
    wh = y ** 2 * strength
    return tuple(c + s * ws + h * wh for c, s, h in zip((r, g, b), shadow, highlight))


golden_curve = monotone_curve([(0, 0.02), (0.25, 0.225), (0.5, 0.505), (0.8, 0.835), (1, 0.975)])


def golden(r, g, b):
    r, g, b = base(r, g, b)
    r, g, b = split_tone(r, g, b, (0.00, 0.003, 0.012), (0.015, 0.008, -0.01))
    r, g, b = (golden_curve(clamp(c)) for c in (r, g, b))
    return r, g, b


teal_curve = monotone_curve([(0, 0.0), (0.2, 0.15), (0.5, 0.5), (0.8, 0.86), (1, 0.985)])


def teal_orange(r, g, b):
    r, g, b = base(r, g, b)
    # hue-aware: push cool/neutral colours to teal, warm colours to orange
    y = luma(r, g, b)
    warmth = clamp((r - b) * 3 + 0.5)
    tr = -0.04 * (1 - warmth) + 0.012 * warmth
    tg = 0.012 * (1 - warmth) + 0.005 * warmth
    tb = 0.03 * (1 - warmth) - 0.012 * warmth
    k = 1 - abs(2 * clamp(y) - 1) * 0.5
    r, g, b = r + tr * k, g + tg * k, b + tb * k
    r, g, b = split_tone(r, g, b, (-0.015, 0.008, 0.02), (0.012, 0.004, -0.008))
    return tuple(teal_curve(clamp(c)) for c in (r, g, b))


nordic_curve = monotone_curve([(0, 0.0), (0.2, 0.13), (0.5, 0.48), (0.8, 0.85), (1, 0.98)])


def nordic(r, g, b):
    r, g, b = base(r, g, b)
    r, g, b = saturate(r, g, b, 0.72)
    r, g, b = split_tone(r, g, b, (-0.01, 0.005, 0.03), (0.0, 0.01, 0.02))
    return tuple(nordic_curve(clamp(c)) for c in (r, g, b))


# ---- D-Log and D-Log M -> Rec.709 ------------------------------------------
def dlog_to_linear(c):
    """DJI, "White Paper on D-Log and D-Gamut" (2017)."""
    if c <= 0.14:
        return (c - 0.0929) / 6.025
    return (10 ** (3.89616 * c - 2.27752) - 0.0108) / 0.9892


def dlogm_to_linear(c):
    """DJI publishes no D-Log M curve. This fit is from camera-log (MIT,
    Copyright (c) 2026 Luttie, https://github.com/kiing-dom/camera-log)."""
    if c < 0.09:
        return 0.0054905 + 0.16309226 * (c - 0.09)
    return 10 ** ((c - 0.652) / 0.35) - 0.0193


IDENTITY = ((1, 0, 0), (0, 1, 0), (0, 0, 1))
# D-Gamut -> Rec.709, from the same DJI white paper.
DGAMUT_TO_709 = ((1.6746, -0.5797, -0.0949), (-0.0981, 1.3340, -0.2359), (-0.0410, -0.2430, 1.2840))
# D-Log M camera colour -> Rec.709, fitted by camera-log (MIT, see above).
DLOGM_TO_709 = ((1.2308, -0.2436, 0.0128), (-0.0524, 1.0790, -0.0266), (-0.0408, -0.2031, 1.2439))


def rolloff(peak, knee):
    """Highlight shoulder: linear up to `knee`, then logarithmic, reaching
    display white exactly at `peak` (the brightest light the log curve holds)."""
    span = 1 - knee
    lo, hi = 1e-6, 1e6      # solve for a slope of 1 at the knee
    for _ in range(200):
        a = math.sqrt(lo * hi)
        if span * a / math.log(1 + a * (peak - knee)) < 1:
            lo = a
        else:
            hi = a
    norm = math.log(1 + a * (peak - knee))
    return lambda x: x if x <= knee else knee + span * math.log(1 + a * (x - knee)) / norm


def rec709_encode(x):
    """ITU-R BT.709 camera curve, the encoding DJI's own footage and LUTs use."""
    return 4.5 * x if x < 0.018 else 1.099 * x ** 0.45 - 0.099


def log_to_rec709(to_linear, matrix, knee):
    shoulder = rolloff(to_linear(1.0), knee)

    def f(r, g, b):
        lin = [to_linear(c) for c in (r, g, b)]
        out = (sum(m * c for m, c in zip(row, lin)) for row in matrix)
        return tuple(rec709_encode(shoulder(max(0.0, c))) for c in out)
    return f


# The first comment line of a built-in LUT is shown under the LUT menu in the app.
DCINELIKE = "DJI Mini 3 Pro D-Cinelike (10-bit) -> Rec.709, generated by make_luts.py"
DLOGM = """For D-Log M: Mini 4/5 Pro, Air 3/3S, Mavic 3/4 Pro, Flip, Avata 2/360, O4
Generated by make_luts.py. Curve and matrix from camera-log, MIT, Copyright (c) 2026 Luttie."""
DLOG = """For D-Log on the Mavic 3 and Mavic 4 Pro
Generated by make_luts.py from the D-Log formula in DJI's white paper."""
DLOG_DGAMUT = """For D-Log / D-Gamut: Zenmuse X5S, X7 and X9 (Inspire 2 and 3)
Generated by make_luts.py from the formulas in DJI's D-Log and D-Gamut white paper."""

LUTS = {
    "DCinelike_to_Rec709": (base, DCINELIKE),
    "Look_GoldenHour": (golden, DCINELIKE),
    "Look_TealOrange": (teal_orange, DCINELIKE),
    "Look_NordicMoody": (nordic, DCINELIKE),
    "DLogM_to_Rec709": (log_to_rec709(dlogm_to_linear, DLOGM_TO_709, 0.10), DLOGM),
    "DLog_to_Rec709": (log_to_rec709(dlog_to_linear, IDENTITY, 0.25), DLOG),
    "DLog_DGamut_to_Rec709": (log_to_rec709(dlog_to_linear, DGAMUT_TO_709, 0.25), DLOG_DGAMUT),
}


def write_cube(path, title, fn, size, comment):
    with open(path, "w") as fh:
        fh.write(f'TITLE "{title}"\n')
        for line in comment.splitlines():
            fh.write(f"# {line}\n")
        fh.write(f"LUT_3D_SIZE {size}\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n")
        s = size - 1
        for bi in range(size):          # .cube order: red varies fastest
            for gi in range(size):
                for ri in range(size):
                    out = fn(ri / s, gi / s, bi / s)
                    fh.write("%.6f %.6f %.6f\n" % tuple(clamp(c) for c in out))


if __name__ == "__main__":
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "luts"
    size = int(sys.argv[2]) if len(sys.argv) > 2 else SIZE
    os.makedirs(out_dir, exist_ok=True)
    for name, (fn, comment) in LUTS.items():
        p = os.path.join(out_dir, name + ".cube")
        write_cube(p, name, fn, size, comment)
        print("wrote", p)
