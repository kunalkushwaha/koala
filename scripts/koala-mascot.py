#!/usr/bin/env python3
# C13B: draws Koala's mascot from simple shapes as braille dots.
#   koala-mascot.py WIDTH HEIGHT   (pixels; the shipped one is 60 60)
import math, sys
W, H = int(sys.argv[1]), int(sys.argv[2])   # pixels; braille cell = 2x4
img = [[0]*W for _ in range(H)]
def ell(cx, cy, rx, ry, x, y): return ((x-cx)/rx)**2 + ((y-cy)/ry)**2
def shape(f):
    for y in range(H):
        for x in range(W):
            v = f(x+0.5, y+0.5)
            if v is not None: img[y][x] = v
s = W/60.0
def outline(cx, cy, rx, ry, t=1.6):
    def f(x, y):
        d = math.sqrt(ell(cx,cy,rx,ry,x,y))
        if abs(d-1)*min(rx,ry) < t*0.5: return 1
        if d < 1: return 0
    return f
def fill(cx, cy, rx, ry, v=1):
    return lambda x, y: v if ell(cx,cy,rx,ry,x,y) <= 1 else None
cx = W/2
# feet (behind body)
for fx in (cx-W*0.17, cx+W*0.17):
    shape(fill(fx, H*0.925, W*0.10, H*0.045, 0)); shape(outline(fx, H*0.925, W*0.10, H*0.045))
# body (behind head)
shape(fill(cx, H*0.76, W*0.27, H*0.18, 0)); shape(outline(cx, H*0.76, W*0.27, H*0.18))
# arms: arcs hugging the belly
for side in (-1, 1):
    ax = cx + side*W*0.20
    for y in range(H):
        for x in range(W):
            d = math.sqrt(ell(ax, H*0.74, W*0.09, H*0.11, x+.5, y+.5))
            inner = (x+.5-ax)*side < 0
            if abs(d-1)*W*0.10 < 0.8 and inner and y+.5 > H*0.66: img[y][x] = 1
# belly fluff: sparse dots
for y in range(H):
    for x in range(W):
        if ell(cx, H*0.80, W*0.09, H*0.09, x+.5, y+.5) <= 1 and (x+y) % 3 == 0: img[y][x] = 1
# ears
for ex in (cx-W*0.30, cx+W*0.30):
    shape(fill(ex, H*0.24, W*0.17, H*0.21, 0)); shape(outline(ex, H*0.24, W*0.17, H*0.21))
    for y in range(H):
        for x in range(W):
            if ell(ex, H*0.26, W*0.09, H*0.11, x+.5, y+.5) <= 1 and (x*2+y) % 4 == 0: img[y][x] = 1
# head
shape(fill(cx, H*0.40, W*0.27, H*0.27, 0)); shape(outline(cx, H*0.40, W*0.27, H*0.27))
# eyes
for ex in (cx-W*0.11, cx+W*0.11): shape(fill(ex, H*0.36, W*0.025, H*0.035))
# nose
shape(fill(cx, H*0.47, W*0.075, H*0.11))
shape(fill(cx-W*0.025, H*0.43, W*0.018, H*0.025, 0))
out = []
bits = [(0,0,0x01),(0,1,0x02),(0,2,0x04),(1,0,0x08),(1,1,0x10),(1,2,0x20),(0,3,0x40),(1,3,0x80)]
for r in range(0, H, 4):
    line = ""
    for c in range(0, W, 2):
        v = 0
        for dx, dy, b in bits:
            if r+dy < H and c+dx < W and img[r+dy][c+dx]: v |= b
        line += chr(0x2800+v)
    out.append(line.rstrip("⠀"))
print("\n".join(out))
