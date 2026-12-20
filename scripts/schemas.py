# Référence Python de ios/NoteFlow/SchemaDetector.swift (même algorithme, pour le mettre au point sur des photos).
# Usage : python3 scripts/schemas.py page1.jpg page2.jpg …  (aucune photo n'est gardée dans le dépôt)
# Réplique « sans OpenCV » de ce qui tourne sur l'iPhone : fond par moyenne (image intégrale), traits par longueurs
# de segments, dilatation par somme sur fenêtre, composantes connexes par parcours.
import numpy as np, sys
from PIL import Image, ImageOps
from collections import deque
def box_sum(a, r):
    ii = np.pad(a, ((1,0),(1,0))).cumsum(0).cumsum(1); H, W = a.shape
    y0 = np.clip(np.arange(H)-r, 0, H); y1 = np.clip(np.arange(H)+r+1, 0, H)
    x0 = np.clip(np.arange(W)-r, 0, W); x1 = np.clip(np.arange(W)+r+1, 0, W)
    return ii[y1][:, x1] - ii[y0][:, x1] - ii[y1][:, x0] + ii[y0][:, x0]
def runs(m, L, axis):
    out = np.zeros_like(m); A = m if axis == 1 else m.T; O = out if axis == 1 else out.T
    for i, row in enumerate(A):
        j, n = 0, len(row)
        while j < n:
            if row[j]:
                k = j
                while k < n and row[k]: k += 1
                if k - j >= L: O[i, j:k] = True
                j = k
            else: j += 1
    return out
def comps(m):
    H, W = m.shape; lab = np.zeros((H, W), np.int32); stats = []
    for y in range(H):
        for x in range(W):
            if m[y, x] and not lab[y, x]:
                k = len(stats) + 1; q = deque([(y, x)]); lab[y, x] = k; pts = []
                while q:
                    a, b = q.popleft(); pts.append((a, b))
                    for c, d in ((a+1,b),(a-1,b),(a,b+1),(a,b-1)):
                        if 0 <= c < H and 0 <= d < W and m[c, d] and not lab[c, d]: lab[c, d] = k; q.append((c, d))
                ys = [p[0] for p in pts]; xs = [p[1] for p in pts]
                stats.append((min(xs), min(ys), max(xs)+1, max(ys)+1))
    return lab, stats
def detect(rgb):
    H, W = rgb.shape[:2]
    g = rgb.min(2).astype(np.float32); mx = rgb.max(2).astype(np.float32)
    r = max(10, W // 50)
    bg = box_sum(mx, r) / box_sum(np.ones_like(mx), r)
    ink = (bg - g) > 50
    L = max(18, W // 28)
    hor, ver = runs(ink, L, 1), runs(ink, L, 0); lines = hor | ver
    d = W // 40
    grow = box_sum(lines.astype(np.float32), d) > 0
    lab, st = comps(grow)
    # étiquettes candidates : encre loin des traits, hors bandes de texte
    near = box_sum(lines.astype(np.float32), 2) > 0
    rest = ink & ~near
    hb = np.zeros_like(rest)
    k = W // 60
    for i, row in enumerate(rest):  # dilatation horizontale
        c = np.convolve(row.astype(np.float32), np.ones(2*k+1), 'same'); hb[i] = c > 0
    hb = box_sum(hb.astype(np.float32), 1) > 0
    blab, bst = comps(hb)
    wide = np.zeros_like(rest)
    for j, (a, b, c, e) in enumerate(bst, 1):
        if c - a > W * 0.22: wide |= blab == j
    llab, lst = comps(rest & ~wide)
    out = []
    for j, (x, y, x1, y1) in enumerate(st, 1):
        w, h = x1 - x, y1 - y
        if h > 0.6 * H or w > 0.9 * W or x <= 2 or y <= 2 or x1 >= W - 2 or y1 >= H - 2: continue
        zone = lab == j
        if (hor & zone).sum() < 2 * L or (ver & zone).sum() < 2 * L: continue
        if w < W * 0.12 or h < W * 0.08: continue
        ys, xs = np.nonzero(zone & lines); lx0, ly0, lx1, ly1 = xs.min(), ys.min(), xs.max(), ys.max()
        X0, Y0, X1, Y1 = lx0, ly0, lx1, ly1; pad = W // 30
        for (a, b, c, e) in lst:
            if c - a > W * 0.08 or e - b > W * 0.08: continue
            if c < lx0 - pad or a > lx1 + pad or e < ly0 - pad or b > ly1 + pad: continue
            X0, Y0, X1, Y1 = min(X0, a), min(Y0, b), max(X1, c), max(Y1, e)
        out.append((X0, Y0, X1, Y1))
    return out
if __name__ == "__main__":
    for path in sys.argv[1:]:
        im = ImageOps.exif_transpose(Image.open(path)).convert("RGB"); im.thumbnail((1000, 1000))
        rgb = np.asarray(im); H, W = rgb.shape[:2]
        print(path, [(round(a / W, 3), round(b / H, 3), round(c / W, 3), round(d / H, 3)) for a, b, c, d in detect(rgb)])
