"""Original Relay HUD artwork. No installed fonts, image files or renderer required."""
from collections.abc import Callable
from struct import pack


# Five columns per row, upper left at bit 4 of the first row. The wider
# counters and clipped corners are intended for small console text.
_ROWS = {
    # Underline for insertion, open block for overtyping a visible letter.
    "\x0a": (0, 0, 0, 0, 0, 0, 31), "\x0b": (31, 17, 17, 17, 17, 17, 31),
    "!": (4, 4, 4, 4, 4, 0, 4), '"': (10, 10, 10, 0, 0, 0, 0),
    "#": (10, 10, 31, 10, 31, 10, 10), "$": (4, 15, 20, 14, 5, 30, 4),
    "%": (25, 26, 2, 4, 8, 11, 19), "&": (12, 18, 20, 8, 21, 18, 13),
    "'": (4, 4, 8, 0, 0, 0, 0), "(": (2, 4, 8, 8, 8, 4, 2),
    ")": (8, 4, 2, 2, 2, 4, 8), "*": (0, 4, 21, 14, 21, 4, 0),
    "+": (0, 4, 4, 31, 4, 4, 0), ",": (0, 0, 0, 0, 6, 4, 8),
    "-": (0, 0, 0, 31, 0, 0, 0), ".": (0, 0, 0, 0, 0, 6, 6),
    "/": (1, 2, 2, 4, 8, 8, 16),
    "0": (14, 17, 19, 21, 25, 17, 14), "1": (4, 12, 20, 4, 4, 4, 31),
    "2": (30, 1, 1, 14, 16, 16, 31), "3": (30, 1, 1, 14, 1, 1, 30),
    "4": (2, 6, 10, 18, 31, 2, 2), "5": (31, 16, 16, 30, 1, 1, 30),
    "6": (14, 16, 16, 30, 17, 17, 14), "7": (31, 1, 2, 4, 8, 8, 8),
    "8": (14, 17, 17, 14, 17, 17, 14), "9": (14, 17, 17, 15, 1, 1, 14),
    ":": (0, 6, 6, 0, 6, 6, 0), ";": (0, 6, 6, 0, 6, 4, 8),
    "<": (1, 2, 4, 8, 4, 2, 1), "=": (0, 0, 31, 0, 31, 0, 0),
    ">": (16, 8, 4, 2, 4, 8, 16), "?": (14, 17, 1, 2, 4, 0, 4),
    "@": (14, 17, 23, 21, 23, 16, 14),
    "A": (14, 17, 17, 31, 17, 17, 17), "B": (30, 17, 17, 30, 17, 17, 30),
    "C": (15, 16, 16, 16, 16, 16, 15), "D": (28, 18, 17, 17, 17, 18, 28),
    "E": (31, 16, 16, 30, 16, 16, 31), "F": (31, 16, 16, 30, 16, 16, 16),
    "G": (15, 16, 16, 23, 17, 17, 15), "H": (17, 17, 17, 31, 17, 17, 17),
    "I": (14, 4, 4, 4, 4, 4, 14), "J": (7, 2, 2, 2, 2, 18, 12),
    "K": (17, 18, 20, 24, 20, 18, 17), "L": (16, 16, 16, 16, 16, 16, 31),
    "M": (17, 27, 21, 21, 17, 17, 17), "N": (17, 25, 25, 21, 19, 19, 17),
    "O": (14, 17, 17, 17, 17, 17, 14), "P": (30, 17, 17, 30, 16, 16, 16),
    "Q": (14, 17, 17, 17, 21, 18, 13), "R": (30, 17, 17, 30, 20, 18, 17),
    "S": (15, 16, 16, 14, 1, 1, 30), "T": (31, 4, 4, 4, 4, 4, 4),
    "U": (17, 17, 17, 17, 17, 17, 14), "V": (17, 17, 17, 17, 10, 10, 4),
    "W": (17, 17, 17, 21, 21, 21, 10), "X": (17, 17, 10, 4, 10, 17, 17),
    "Y": (17, 17, 10, 4, 4, 4, 4), "Z": (31, 1, 2, 4, 8, 16, 31),
    "[": (14, 8, 8, 8, 8, 8, 14), "\\": (16, 8, 8, 4, 2, 2, 1),
    "]": (14, 2, 2, 2, 2, 2, 14), "^": (4, 10, 17, 0, 0, 0, 0),
    "_": (0, 0, 0, 0, 0, 0, 31), "`": (8, 4, 2, 0, 0, 0, 0),
    "a": (0, 0, 14, 1, 15, 17, 15), "b": (16, 16, 30, 17, 17, 17, 30),
    "c": (0, 0, 15, 16, 16, 16, 15), "d": (1, 1, 15, 17, 17, 17, 15),
    "e": (0, 0, 14, 17, 31, 16, 15), "f": (3, 4, 4, 15, 4, 4, 4),
    "g": (0, 0, 15, 17, 15, 1, 14), "h": (16, 16, 30, 17, 17, 17, 17),
    "i": (4, 0, 12, 4, 4, 4, 14), "j": (2, 0, 6, 2, 2, 18, 12),
    "k": (16, 16, 18, 20, 24, 20, 18), "l": (12, 4, 4, 4, 4, 4, 14),
    "m": (0, 0, 26, 21, 21, 21, 21), "n": (0, 0, 30, 17, 17, 17, 17),
    "o": (0, 0, 14, 17, 17, 17, 14), "p": (0, 0, 30, 17, 30, 16, 16),
    "q": (0, 0, 15, 17, 15, 1, 1), "r": (0, 0, 22, 25, 16, 16, 16),
    "s": (0, 0, 15, 16, 14, 1, 30), "t": (0, 8, 30, 8, 8, 8, 6),
    "u": (0, 0, 17, 17, 17, 17, 15), "v": (0, 0, 17, 17, 17, 10, 4),
    "w": (0, 0, 17, 17, 21, 21, 10), "x": (0, 0, 17, 10, 4, 10, 17),
    "y": (0, 0, 17, 17, 15, 1, 14), "z": (0, 0, 31, 2, 4, 8, 31),
    "{": (3, 4, 4, 8, 4, 4, 3), "|": (4, 4, 4, 4, 4, 4, 4),
    "}": (24, 4, 4, 2, 4, 4, 24), "~": (0, 0, 9, 21, 18, 0, 0),
}

_WHITE = b"\xff\xff\xff\xff"
_CLEAR = b"\xff\xff\xff\x00"  # Preserve white when filtered before tinting.
_INK = bytes((34, 24, 17, 255))
_PANEL = bytes((56, 44, 32, 255))
_TEAL = bytes((222, 226, 43, 255))
_AMBER = bytes((45, 183, 255, 255))
_RED = bytes((79, 83, 255, 255))
_GREEN = bytes((135, 243, 85, 255))


def _tga(pixel: Callable[[int, int], bytes], size: int = 64) -> bytes:
    """Sample top-down coordinates and emit bottom-up straight BGRA pixels."""
    header = pack("<2xB9xHHBB", 2, size, size, 32, 8)
    return header + b"".join(pixel(x, y) for y in reversed(range(size)) for x in range(size))


def _letter(x: int, y: int) -> bytes:
    code = (y // 16 * 16 + x // 16) & 127
    rows = _ROWS.get(chr(code))
    col, row = (x % 16 - 3) // 2, (y % 16 - 1) // 2
    if rows and 0 <= col < 5 and 0 <= row < 7 and rows[row] & (16 >> col):
        return _WHITE
    return _CLEAR


# Seven indicators, clockwise from the top, then the center bridge.
_NUMBERS = {
    "zero": "abcdef", "one": "bc", "two": "abdeg", "three": "abcdg",
    "four": "bcfg", "five": "acdfg", "six": "acdefg", "seven": "abc",
    "eight": "abcdefg", "nine": "abcdfg", "minus": "g",
}


def _number(active: str) -> bytes:
    def pixel(x: int, y: int) -> bytes:
        # Sample at pixel centers so opposing bevels match exactly.
        dx, dy = abs(x - 31.5), abs(y - 31.5)
        edge = abs(dy - 24)
        if edge < 4 and dx + edge < 19 and ("a" if y < 32 else "d") in active:
            return _WHITE
        if dy < 4 and dx + dy < 19 and "g" in active:
            return _WHITE
        side = ("f" if y < 32 else "e") if x < 32 else ("b" if y < 32 else "c")
        if abs(dx - 20) < 4 and abs(dy - 12) + abs(dx - 20) < 12 and side in active:
            return _WHITE
        return _CLEAR

    return _tga(pixel)


def _reticle(style: str) -> bytes:
    def mark(x: int, y: int) -> bool:
        u, v = abs(x - 31.5), abs(y - 31.5)
        near, far = min(u, v), max(u, v)
        radius = u*u + v*v
        dot = radius < 10
        tick = near < 2 and 8 < far < 24
        if style == "a":
            return tick or dot
        if style == "b":
            return tick
        if style == "c":
            return radius < 19
        if style == "d":
            return dot or 225 < radius < 324
        if style == "e":
            return near >= 8 and 17 < far < 21
        if style == "f":
            return 15 < u + v < 20
        if style == "g":
            return dot or (near >= 6 and far < 18 and far - near < 3)
        if style == "h":
            return tick and y >= 30
        if style == "i":
            return tick or (near >= 5 and 289 < radius < 400)
        return dot or (y > 37 and u < 18 and abs(y - 39 - u) < 3)

    # Outline the tiny strokes so they stay visible against a bright sky.
    points = {(x, y) for y in range(64) for x in range(64) if mark(x, y)}
    border = {(x+i, y+j) for x, y in points for i in (-1, 0, 1) for j in (-1, 0, 1)}
    return _tga(lambda x, y: _WHITE if (x, y) in points else _INK if (x, y) in border else _CLEAR)


# Cutouts on a 44 px square faceplate. Each lit module is four pixels wide.
_WEAPONS = {
    "gauntlet": (
        "....##.....",
        ".##.##.##..",
        ".##.##.##.#",
        ".##.##.##.#",
        "..........#",
        "#####.#####",
        ".####.#####",
        "..########.",
        "...######..",
        "...........",
        "...######..",
    ),
    "machinegun": (
        "...........",
        "...........",
        "...###.....",
        "..########.",
        "######...##",
        "##########.",
        "##.#.##....",
        "...#..##...",
        "..##..##...",
        "...........",
        "...........",
    ),
    "shotgun": (
        "...........",
        "...........",
        "..........#",
        "...########",
        "..##.......",
        ".##########",
        "###..###...",
        "##.........",
        "#..........",
        "...........",
        "...........",
    ),
    "grenade": (
        "...####....",
        "...##..##..",
        ".........#.",
        "..##.###...",
        ".###.####..",
        ".###.####..",
        "...........",
        ".###.####..",
        ".###.####..",
        "..##.###...",
        "...####....",
    ),
    "rocket": (
        ".....#.....",
        "....###....",
        "...#####...",
        "...##.##...",
        "...#####...",
        "...#####...",
        "..#######..",
        ".#########.",
        ".##.....##.",
        "....###....",
        ".....#.....",
    ),
    "lightning": (
        ".....####..",
        "....####...",
        "...####....",
        "..####.....",
        ".#########.",
        ".########..",
        ".....###...",
        "....###....",
        "...###.....",
        "...##......",
        "..#........",
    ),
    "railgun": (
        "...........",
        "....###....",
        "..##...##..",
        ".##.....##.",
        ".#.......#.",
        "###########",
        ".#.......#.",
        ".##.....##.",
        "..##...##..",
        "....###....",
        "...........",
    ),
    "plasma": (
        "...#####...",
        "..##...##..",
        ".##.....##.",
        "##..###..##",
        "#..#####..#",
        "#..#####..#",
        "#..#####..#",
        "##..###..##",
        ".##.....##.",
        "..##...##..",
        "...#####...",
    ),
    "bfg": (
        ".....#.....",
        "..#.###.#..",
        ".#########.",
        "..##...##..",
        ".##..#..##.",
        "###.###.###",
        ".##..#..##.",
        "..##...##..",
        ".#########.",
        "..#.###.#..",
        ".....#.....",
    ),
    "grapple": (
        "....###....",
        "....#.#....",
        "....###....",
        ".....#.....",
        ".....#.....",
        "#....#....#",
        "##...#...##",
        "###..#..###",
        ".##..#..##.",
        "..#######..",
        "....###....",
    ),
}
_HEART = (
    "...........",
    ".###...###.",
    "#####.#####",
    "###########",
    "###########",
    ".#########.",
    "..#######..",
    "...#####...",
    "....###....",
    ".....#.....",
    "...........",
)
_SHIELD = (
    "....###....",
    "..#######..",
    "####...####",
    "##.......##",
    "##...#...##",
    ".##..#..##.",
    ".##..#..##.",
    "..##...##..",
    "...#####...",
    "....###....",
    ".....#.....",
)
_SHARD = (
    ".....#.....",
    "....###....",
    "...##.##...",
    "..##..###..",
    ".##..#####.",
    "..#######..",
    "..#######..",
    "...#####...",
    "....###....",
    "....###....",
    ".....#.....",
)


def _badge(shape: tuple[str, ...], accent: bytes, ammo: bool = False) -> bytes:
    def pixel(x: int, y: int) -> bytes:
        u, v = min(x, 63 - x), min(y, 63 - y)
        edge = min(u, v, u + v - 11)
        if edge < 1:
            return _CLEAR
        if edge < 4:
            return _INK
        if edge < 7 or (27 <= x < 37 and v < 10):
            return accent
        if ammo:
            # Shrink the weapon mark and seat it above a three-cell magazine.
            if 46 <= y < 53 and 15 <= x < 48 and (x - 15) % 12 < 9:
                return accent
            if 15 <= x < 48 and 10 <= y < 43 and shape[(y-10)//3][(x-15)//3] == "#":
                return _WHITE
        elif u >= 10 and v >= 10 and shape[(y-10)//4][(x-10)//4] == "#":
            return _WHITE
        return _PANEL if y < 32 else _INK

    return _tga(pixel)


def resources() -> dict[str, bytes]:
    """Return caller-owned virtual files on any thread. Generation errors propagate."""
    assets = {"gfx/2d/bigchars.tga": _tga(_letter, 256)}
    for name, active in _NUMBERS.items():
        assets[f"gfx/2d/numbers/{name}_32b.tga"] = _number(active)
    for style in "abcdefghij":
        assets[f"gfx/2d/crosshair{style}.tga"] = _reticle(style)
    for name, shape in _WEAPONS.items():
        assets[f"icons/iconw_{name}.tga"] = _badge(shape, _TEAL)
        if name not in ("gauntlet", "grapple"):
            assets[f"icons/icona_{name}.tga"] = _badge(shape, _AMBER, ammo=True)
    for name, color in (("green", _GREEN), ("yellow", _AMBER), ("red", _RED), ("mega", _TEAL)):
        assets[f"icons/iconh_{name}.tga"] = _badge(_HEART, color)
    assets["icons/iconr_shard.tga"] = _badge(_SHARD, _TEAL)
    assets["icons/iconr_yellow.tga"] = _badge(_SHIELD, _AMBER)
    assets["icons/iconr_red.tga"] = _badge(_SHIELD, _RED)
    return assets
