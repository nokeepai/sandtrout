#!/usr/bin/env python3
"""Draws the mark: three fish in a ring, and every file made from it.

One fish is drawn below and turned by a third twice, so the three can't drift apart. Only the
standard library is used, so the same files come out on any machine: SVGs, PNGs and AppIcon.icns.

    python3 scripts/make-mark.py            writes the files
    python3 scripts/make-mark.py --check    fails if one of them is not what this draws
"""
import math
import pathlib
import struct
import sys
import zlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
RED = (0xEF, 0x41, 0x20)
CREAM = (0xF5, 0xF0, 0xE1)
BROWN = (0x1C, 0x17, 0x14)

# The first fish, in the logo's own pixels about the ring's centre: lines of two points and curves
# of four, clockwise. The averages of the three fish in the chosen drawing.
BODY = [
    [(-165.0, -108.9), (-151.2, -160.1), (-83.3, -262.8), (-37.5, -283.9)],
    [(-37.5, -283.9), (-18.7, -292.6), (43.8, -307.0), (66.5, -311.2)],
    [(66.5, -311.2), (31.2, -254.5)],
    [(31.2, -254.5), (83.2, -240.3), (121.7, -225.1), (162.2, -188.2)],
    [(162.2, -188.2), (96.6, -168.4), (49.8, -150.5), (-10.5, -118.3)],
    [(-10.5, -118.3), (-42.7, -101.1), (-115.1, -69.2), (-150.0, -68.7)],
    [(-150.0, -68.7), (-162.4, -68.5), (-167.1, -81.7), (-170.1, -91.2)],
    [(-170.1, -91.2), (-105.3, -117.9)],
    [(-105.3, -117.9), (-165.0, -108.9)],
]
FIN = [
    [(-23.1, -101.3), (-1.1, -113.1), (21.3, -124.0), (44.4, -133.6)],
    [(44.4, -133.6), (81.4, -61.3)],
    [(81.4, -61.3), (-23.1, -101.3)],
]
TAIL = [
    [(64.1, -142.4), (100.9, -156.9), (145.0, -178.3), (185.0, -177.8)],
    [(185.0, -177.8), (224.8, -177.2), (261.8, -158.4), (292.0, -133.6)],
    [(292.0, -133.6), (237.7, -110.4)],
    [(237.7, -110.4), (238.4, -36.2)],
    [(238.4, -36.2), (192.9, -111.1), (144.1, -121.6), (64.1, -142.4)],
]
# Edges of BODY before the mouth, whose two lines are its last.
MOUTH = 7
# Middle, radius, which way the straight side faces and how far off it is.
EYE = (-110.7, -149.7, 14.6, 3.79, 7.6)

# How far the ring reaches from its centre, in the units above.
REACH = max(math.hypot(x, y) for part in (BODY, FIN, TAIL) for edge in part for x, y in (edge[0], edge[-1]))


# MARK: - Shapes

def bend(edge, t):
    """The point at `t` on a line (two points) or a cubic curve (four)."""
    if len(edge) == 2:
        (ax, ay), (bx, by) = edge
        return ax + (bx - ax) * t, ay + (by - ay) * t
    a, b, c, d = (1 - t) ** 3, 3 * (1 - t) ** 2 * t, 3 * (1 - t) * t * t, t ** 3
    return tuple(a * p + b * q + c * r + d * s for p, q, r, s in zip(*edge))


def outline(edges):
    points = []
    for edge in edges:
        steps = 1 if len(edge) == 2 else 48
        points += [bend(edge, i / steps) for i in range(steps)]
    return points


def eye(grow=1.0):
    """A round eye with one side cut straight, toward the brow."""
    x, y, r, turn, cut = EYE
    r, cut = r * grow, cut * grow
    half = math.acos(cut / r)
    steps = 64
    return [(x + r * math.cos(turn + half + (2 * math.pi - 2 * half) * i / steps),
             y + r * math.sin(turn + half + (2 * math.pi - 2 * half) * i / steps)) for i in range(steps + 1)]


def shrunk(edges, by):
    """Nearer to its own middle, which widens the gaps to its neighbours."""
    points = outline(edges)
    cx, cy = sum(p[0] for p in points) / len(points), sum(p[1] for p in points) / len(points)
    return [[(cx + (x - cx) * by, cy + (y - cy) * by) for x, y in edge] for edge in edges]


# How much detail a size can show.
FULL, SMALL, TINY = "full", "small", "tiny"


def detail(size):
    return TINY if size <= 20 else SMALL if size <= 40 else FULL


def fish(level):
    """The parts of the first fish, each a list of edges, and its eye if it has one."""
    if level == FULL:
        return [BODY, FIN, TAIL], [eye()]
    # Without the loose fin and the mouth, which starts and ends at the jaw.
    closed = BODY[:MOUTH] + [[BODY[MOUTH][0], BODY[-1][-1]]]
    by = 0.95 if level == SMALL else 0.86
    return [shrunk(closed, by), shrunk(TAIL, by)], [eye(1.7)] if level == SMALL else []


def turned(point, third):
    c, s = math.cos(third * 2 * math.pi / 3), math.sin(third * 2 * math.pi / 3)
    return c * point[0] - s * point[1], s * point[0] + c * point[1]


def ring(size, width, level=None):
    """The polygons of the whole mark, `width` across, in the middle of a square of `size`."""
    parts, eyes = fish(level or detail(size))
    scale = width / 2 / REACH
    return [[(size / 2 + x * scale, size / 2 + y * scale) for x, y in (turned(p, third) for p in shape)]
            for third in range(3) for shape in [outline(p) for p in parts] + eyes]


def tile(size):
    """The rounded square of a Mac app's icon, on Apple's grid."""
    side, r = size * 824 / 1024, size * 185.4 / 1024
    low, high = (size - side) / 2, (size + side) / 2
    # A superellipse corner: it leaves the straight side without a visible seam.
    points = []
    for cx, cy, start in ((high - r, high - r, 0), (low + r, high - r, 1), (low + r, low + r, 2), (high - r, low + r, 3)):
        for i in range(41):
            a = math.pi / 2 * i / 40
            u, v = math.cos(a) ** (2 / 2.3), math.sin(a) ** (2 / 2.3)
            u, v = ((u, v), (-v, u), (-u, -v), (v, -u))[start]
            points.append((cx + r * u, cy + r * v))
    return points


# MARK: - Drawing

def coverage(polygons, width, height=None):
    """How much of each pixel the polygons cover, 0 to 1, by the even-odd rule."""
    height = height or width
    lines = 16 if height <= 256 else 5
    rows = [[] for _ in range(height * lines)]
    for polygon in polygons:
        for (ax, ay), (bx, by) in zip(polygon, polygon[1:] + polygon[:1]):
            if ay == by:
                continue
            if ay > by:
                ax, ay, bx, by = bx, by, ax, ay
            first = max(0, math.ceil(ay * lines - 0.5))
            last = min(height * lines - 1, math.ceil(by * lines - 0.5) - 1)
            for line in range(first, last + 1):
                rows[line].append(ax + (bx - ax) * ((line + 0.5) / lines - ay) / (by - ay))
    out = []
    for y in range(height):
        row = [0.0] * width
        for crossings in rows[y * lines:(y + 1) * lines]:
            crossings.sort()
            for left, right in zip(crossings[::2], crossings[1::2]):
                left, right = max(0.0, left), min(float(width), right)
                if right <= left:
                    continue
                i, j = int(left), min(int(right), width - 1)
                if i == j:
                    row[i] += right - left
                    continue
                row[i] += i + 1 - left
                for x in range(i + 1, j):
                    row[x] += 1
                row[j] += right - j
        out.append([min(1.0, value / lines) for value in row])
    return out


def painted(size, layers):
    """RGBA rows of colours laid over each other, each with its coverage."""
    rows = []
    for y in range(size):
        row = bytearray()
        for x in range(size):
            r = g = b = a = 0.0
            for (cr, cg, cb), cover in layers:
                c = cover[y][x]
                r, g, b, a = cr * c + r * (1 - c), cg * c + g * (1 - c), cb * c + b * (1 - c), c + a * (1 - c)
            row += bytes((round(r / a), round(g / a), round(b / a), round(a * 255)) if a > 0 else (0, 0, 0, 0))
        rows.append(bytes(row))
    return rows


def png(rows):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    width, height = len(rows[0]) // 4, len(rows)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)) + chunk(b"sRGB", b"\0")
            + chunk(b"IDAT", zlib.compress(b"".join(b"\0" + row for row in rows), 9)) + chunk(b"IEND", b""))


def dot(size, radius):
    return [(size / 2 + radius * math.cos(i * math.pi / 32), size / 2 + radius * math.sin(i * math.pi / 32)) for i in range(64)]


def mark(size, color=RED, width=0.98, level=None, working=False):
    """The mark alone, with a dot in the middle of the ring for the menu bar while agents work."""
    shapes = ring(size, size * width, level) + ([dot(size, size * 0.11)] if working else [])
    return painted(size, [(color, coverage(shapes, size))])


def icon(size):
    width = size * (0.64 if detail(size) == FULL else 0.70)
    return painted(size, [(CREAM, coverage([tile(size)], size)), (RED, coverage(ring(size, width), size))])


def argb(rows):
    """How an icns file keeps its two smallest pictures: each channel packed by itself."""
    def packed(data):
        out, i = bytearray(), 0
        while i < len(data):
            run = 1
            while i + run < len(data) and run < 130 and data[i + run] == data[i]:
                run += 1
            if run >= 3:
                out += bytes((run + 125, data[i]))
                i += run
                continue
            start = i
            while i < len(data) and i - start < 128 and not (i + 2 < len(data) and data[i] == data[i + 1] == data[i + 2]):
                i += 1
            out += bytes((i - start - 1,)) + data[start:i]
        return bytes(out)
    pixels = b"".join(rows)
    return b"ARGB" + b"".join(packed(pixels[channel::4]) for channel in (3, 0, 1, 2))


def icns():
    drawn = {size: icon(size) for size in (16, 32, 64, 128, 256, 512, 1024)}
    kinds = [(b"ic04", argb(drawn[16])), (b"ic05", argb(drawn[32])), (b"ic11", png(drawn[32])), (b"ic12", png(drawn[64])),
             (b"ic07", png(drawn[128])), (b"ic13", png(drawn[256])), (b"ic08", png(drawn[256])),
             (b"ic14", png(drawn[512])), (b"ic09", png(drawn[512])), (b"ic10", png(drawn[1024]))]
    body = b"".join(kind + struct.pack(">I", len(data) + 8) + data for kind, data in kinds)
    return b"icns" + struct.pack(">I", len(body) + 8) + body


# MARK: - SVG

def number(value):
    return f"{round(value, 2) + 0:g}"


def path(edges):
    text = "M" + " ".join(map(number, edges[0][0]))
    for edge in edges:
        text += ("L" if len(edge) == 2 else "C") + " ".join(number(v) for point in edge[1:] for v in point)
    return text + "Z"


def svg(color, level=FULL, background=False):
    parts, eyes = fish(level)
    one = "".join(path(part) for part in parts)
    if eyes:
        x, y, r, turn, cut = EYE
        grow, half = (1 if level == FULL else 1.7), math.acos(cut / r)
        (ax, ay), (bx, by) = [(x + r * grow * math.cos(turn + k * half), y + r * grow * math.sin(turn + k * half)) for k in (1, -1)]
        one += f"M{number(ax)} {number(ay)}A{number(r * grow)} {number(r * grow)} 0 1 1 {number(bx)} {number(by)}Z"
    scale = 1024 * (0.32 if background else 0.49) / REACH
    corners = tile(1024)
    back = f'<path fill="#{bytes(CREAM).hex()}" d="{path([[a, b] for a, b in zip(corners, corners[1:])])}"/>' if background else ""
    turns = "".join(f'<use href="#fish" transform="rotate({angle})"/>' for angle in (120, 240))
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">{back}'
            f'<g fill="{color}" fill-rule="evenodd" transform="translate(512 512) scale({scale:.4f})">'
            f'<path id="fish" d="{one}"/>{turns}</g></svg>\n').encode()


def files():
    red = f"#{bytes(RED).hex()}"
    black = (0, 0, 0)
    return {
        "docs/brand/mark-sandtrout.svg": svg(red),
        "docs/brand/mark-sandtrout-small.svg": svg(red, SMALL),
        "docs/brand/sandtrout-icon.svg": svg(red, background=True),
        "docs/brand/sandtrout-template.svg": svg("#000", SMALL),
        "docs/brand/sandtrout.png": png(mark(1024)),
        "docs/icon.png": png(icon(256)),
        "Resources/Mark/sandtrout.png": png(mark(256)),
        "Resources/Mark/sandtrout-small.png": png(mark(64, level=SMALL)),
        "Resources/Mark/menubar.png": png(mark(18, black)),
        "Resources/Mark/menubar@2x.png": png(mark(36, black)),
        "Resources/Mark/menubar-working.png": png(mark(18, black, working=True)),
        "Resources/Mark/menubar-working@2x.png": png(mark(36, black, working=True)),
        "Resources/AppIcon.icns": icns(),
    }


def main():
    wrong = []
    for name, data in files().items():
        place = ROOT / name
        if "--check" in sys.argv:
            wrong += [] if place.exists() and place.read_bytes() == data else [name]
        else:
            place.parent.mkdir(parents=True, exist_ok=True)
            place.write_bytes(data)
    if wrong:
        sys.exit("Not what scripts/make-mark.py draws: " + ", ".join(wrong) + ". Run it again.")
    print("The mark's files are " + ("as drawn." if "--check" in sys.argv else "written."))


if __name__ == "__main__":
    main()
