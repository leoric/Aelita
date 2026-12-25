#!/usr/bin/env python3
"""Generate the smaller app icon sizes from the 1024px master (icon_512x512@2x.png).

* 256px and 512px sizes: same artwork, with the metallic parts brightened (and a faint
  glow) so they stand out from the dark plate in the Dock.
* Below 256px: thin ornament (rings, wave lines, orbit arcs, dots) is dropped, and the
  bold 'A' strokes, loops and gem are thickened and brightened.

The 1024px master is never modified, so the script can be re-run at any time.

Usage: Scripts/generate-small-icons.py Resources/Assets.xcassets/AppIcon.appiconset [threshold]
"""
import sys, numpy as np, cv2
from pathlib import Path
from PIL import Image

# size in px -> (opening radius, extra thickness, bezel thickness, gem?, gold gain, bg gain)
# all lengths at the 1024px master scale
LEVELS = {
    128: (4, 2, 2, True, 1.00, 0.80),
    64:  (5, 5, 6, True, 1.05, 0.70),
    32:  (6, 8, 12, True, 1.10, 0.60),
    16:  (6, 15, 8, False, 1.15, 0.50),
}
GEM_CENTER, GEM_RADIUS = (516, 508), 78   # x, y, px in the 1024 master
MIN_AREA = 3000                            # drops orbit dots and stray flecks
FILES = {
    128: ['icon_128x128.png'],
    64: ['icon_32x32@2x.png'],
    32: ['icon_32x32.png', 'icon_16x16@2x.png'],
    16: ['icon_16x16.png'],
}

# 256px and 512px files, full detail
BRIGHT_FILES = {
    256: ['icon_128x128@2x.png', 'icon_256x256.png'],
    512: ['icon_256x256@2x.png', 'icon_512x512.png'],
}

def boost_metal(master, gamma=0.62, gain=1.14, sat=1.10, glow=0.30):
    """Lift the mid-tones of the gold (or silver) so it reads against the plate."""
    rgb, a = master[..., :3], master[..., 3]
    lum = rgb @ np.array([.299, .587, .114], np.float32)
    inner = cv2.erode((a > .98).astype(np.uint8), ell(4)).astype(np.float32)
    s = np.clip((lum - 0.16) / 0.18, 0, 1)
    s = s * s * (3 - 2 * s)
    # warm icon: leave the cool glossy highlight on the plate alone
    bright = lum > .5
    if (rgb[..., 0] - rgb[..., 2])[bright].mean() > .1:
        s *= np.clip((rgb[..., 0] - rgb[..., 2] + .02) / .06, 0, 1)
    s = cv2.GaussianBlur(s * inner, (0, 0), 0.8)[..., None]

    l2 = np.clip(gain * lum ** gamma, 0, 1)[..., None]
    lum3 = lum[..., None]
    lifted = np.clip(rgb * (l2 / np.maximum(lum3, 1e-3)), 0, 1)
    gray = lifted @ np.array([.299, .587, .114], np.float32)
    lifted = np.clip(gray[..., None] + (lifted - gray[..., None]) * sat, 0, 1)
    out = rgb * (1 - s) + lifted * s

    halo = cv2.GaussianBlur(lifted * s, (0, 0), 9) * glow   # screen-blended bloom
    out = 1 - (1 - out) * (1 - np.clip(halo, 0, 1))
    out = np.where(inner[..., None] > 0, out, rgb)
    return np.dstack([np.clip(out, 0, 1), a])

def ell(r): return cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2*r+1, 2*r+1))

def simplify(master, bright, open_r, grow, bezel_w, gem, gold_gain, bg_gain, thresh=0.33):
    rgb, a = master[..., :3], master[..., 3]
    lum = rgb @ np.array([.299, .587, .114], np.float32)
    inner = (cv2.erode((a > .98).astype(np.uint8), ell(6)) > 0)
    # the glyph's shaded strokes (the left loop is darker) need a lower cut-off than the rim,
    # but only well inside the plate, away from the glossy highlight at the top left
    yy, xx = np.mgrid[:lum.shape[0], :lum.shape[1]]
    centre = (xx - 512) ** 2 + (yy - 540) ** 2 < 330 ** 2
    M = (((lum > thresh) & inner) | ((lum > 0.26) & inner & centre)).astype(np.uint8)
    T = cv2.morphologyEx(M, cv2.MORPH_OPEN, ell(open_r))
    # keep every bold feature whole, not just the part that survived opening
    T = cv2.dilate(T, ell(2)) & M | T

    # bold features only: drop small components (orbit dots, flecks)
    n, lab, stats, _ = cv2.connectedComponentsWithStats(T, connectivity=8)
    big = np.isin(lab, [i for i in range(1, n) if stats[i, cv2.CC_STAT_AREA] >= MIN_AREA])
    T = big.astype(np.uint8)

    # the gem's bright facets confuse the glyph at the smallest sizes
    gemmask = np.zeros_like(T)
    cv2.circle(gemmask, GEM_CENTER, GEM_RADIUS, 1, -1)
    if not gem: T[gemmask > 0] = 0
    if grow: T = cv2.dilate(T, ell(grow))

    # keep the plate's gold rim, thickened so it survives downscaling
    dist = cv2.distanceTransform(inner.astype(np.uint8), cv2.DIST_L2, 5)
    rim = (M > 0) & (dist < 34)
    rim = cv2.dilate(rim.astype(np.uint8), ell(bezel_w)) if bezel_w else rim.astype(np.uint8)
    T = T | (rim & inner.astype(np.uint8))
    Tf = cv2.GaussianBlur(T.astype(np.float32), (0, 0), 1.6)

    # plate colour with all detail removed: normalised blur of everything that is not ornament
    keep = (cv2.dilate(M, ell(7)) == 0) & inner & (gemmask == 0 if not gem else True)
    k = keep.astype(np.float32)[..., None]
    sig = 28
    num = cv2.GaussianBlur(rgb * k, (0, 0), sig)
    den = cv2.GaussianBlur(k, (0, 0), sig)[..., None]
    bg = (num / np.maximum(den, 1e-4)) * bg_gain

    # dark halo around the glyph separates it from the plate
    halo = cv2.GaussianBlur(Tf, (0, 0), 7 + grow)[..., None]
    bg = bg * (1 - 0.45 * np.clip(halo, 0, 1))

    # brighten the gold, keeping its hue
    gold = np.clip(bright[..., :3] * gold_gain, 0, 1)
    if grow:  # thickened pixels have no source shading: borrow the local gold tone
        gnum = cv2.GaussianBlur(gold * M[..., None], (0, 0), 6)
        gden = cv2.GaussianBlur(M.astype(np.float32), (0, 0), 6)[..., None]
        fill = gnum / np.maximum(gden, 1e-4)
        gold = np.where(M[..., None] > 0, gold, np.clip(fill, 0, 1))

    t = Tf[..., None]
    out = np.where(inner[..., None] | (t > .01), bg * (1 - t) + gold * t, rgb)
    # leave plate edge / shadow / outside exactly as in the master
    edge = cv2.GaussianBlur(inner.astype(np.float32), (0, 0), 3)[..., None]
    out = out * edge + rgb * (1 - edge)
    return np.dstack([np.clip(out, 0, 1), a])

def downscale(img, n):
    p = img.copy(); p[..., :3] *= p[..., 3:]          # premultiply
    p = cv2.resize(p, (n, n), interpolation=cv2.INTER_AREA)
    p[..., :3] /= np.maximum(p[..., 3:], 1e-4)
    return np.clip(p, 0, 1)

def main(setdir, thresh):
    d = Path(setdir)
    master = np.array(Image.open(d / 'icon_512x512@2x.png').convert('RGBA'), np.float32) / 255
    bright = boost_metal(master)
    for n, names in BRIGHT_FILES.items():
        im = Image.fromarray((downscale(bright, n) * 255 + .5).astype(np.uint8), 'RGBA')
        for f in names:
            assert Image.open(d / f).size == (n, n), f
            im.save(d / f, optimize=True)
    for n, (r, g, bw, gem, gg, bg) in LEVELS.items():
        small = downscale(simplify(master, bright, r, g, bw, gem, gg, bg, thresh), n)
        im = Image.fromarray((small * 255 + .5).astype(np.uint8), 'RGBA')
        for f in FILES[n]:
            assert Image.open(d / f).size == (n, n), f
            im.save(d / f, optimize=True)

if __name__ == '__main__':
    main(sys.argv[1], float(sys.argv[2]) if len(sys.argv) > 2 else 0.33)
