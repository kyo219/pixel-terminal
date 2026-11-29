#!/usr/bin/env python3
"""Portrait office for the side pane (Pixel Agents layout format). Variant A: thin top wall for decor; B: no walls."""
import json, sys

variant = sys.argv[2] if len(sys.argv) > 2 else "A"  # the shipped layout is A
COLS = 12
TOP = 2 if variant == "A" else 1          # A: back wall rows; B: one free floor row (room for labels)
H = 19                                    # rows of the office below that
ROWS = H + TOP
WALL, WOOD, BLUE, CHECK = 0, 7, 1, 9
C_WALL = {"h": 30, "s": 18, "b": 18, "c": -30}
C_WOOD = {"h": 25, "s": 48, "b": -43, "c": -88}
C_BLUE = {"h": 209, "s": 39, "b": -25, "c": -80}
C_CHECK = {"h": 209, "s": 0, "b": -16, "c": -8}
C_RUG = {"h": 32, "s": 40, "b": -30, "c": -80}

tiles, colors = [], []
for r in range(ROWS):
    for c in range(COLS):
        rr = r - TOP
        if r < TOP: t, col = (WALL, C_WALL) if variant == "A" else (WOOD, C_WOOD)
        elif rr <= 11: t, col = WOOD, C_WOOD
        elif rr == 12: t, col = (WOOD, C_RUG)
        elif rr >= 16 and c >= 8: t, col = CHECK, C_CHECK
        else: t, col = BLUE, C_BLUE
        tiles.append(t); colors.append(col)

furniture = []
def put(t, c, r):
    furniture.append({"uid": f"pt-{len(furniture) + 1:02d}-{t.lower().replace(':', '-')}", "type": t, "col": c, "row": r + TOP})

if variant == "A":
    for t, c in (("HANGING_PLANT", 0), ("DOUBLE_BOOKSHELF", 1), ("CLOCK", 4), ("WHITEBOARD", 6), ("SMALL_PAINTING", 9), ("HANGING_PLANT", 11)):
        furniture.append({"uid": f"pt-w{c}", "type": t, "col": c, "row": 0})

def station(c, r):
    put("DESK_FRONT", c, r); put("PC_FRONT_OFF", c + 1, r); put("CUSHIONED_BENCH", c + 1, r + 2)

# Work area: 8 seats.
for r in (0, 4):
    station(0, r); station(8, r)
put("SMALL_TABLE_FRONT", 4, 0); put("PC_FRONT_OFF", 4, 0); put("CUSHIONED_BENCH", 4, 2)
put("SMALL_TABLE_FRONT", 5, 4); put("PC_FRONT_OFF", 6, 4); put("CUSHIONED_BENCH", 6, 6)
station(0, 8); station(8, 8)
put("PLANT", 7, 0); put("PLANT_2", 4, 9); put("CACTUS", 7, 8); put("BIN", 6, 10)
# Lounge.
tx, ty = 3, 14
put("COFFEE_TABLE", tx, ty); put("COFFEE", tx + 1, ty)
put("SOFA_FRONT", tx, ty - 1); put("SOFA_BACK", tx, ty + 2)
put("SOFA_SIDE", tx - 1, ty); put("SOFA_SIDE:left", tx + 2, ty)
put("LARGE_PLANT", 9, 12); put("PLANT_2", 0, 13); put("PLANT", 7, 13)
put("SMALL_TABLE_FRONT", 9, 16); put("COFFEE", 10, 16); put("POT", 11, 18); put("BIN", 0, 18); put("PLANT_2", 6, 17)

layout = {"version": 1, "cols": COLS, "rows": ROWS, "layoutRevision": 1, "tiles": tiles, "tileColors": colors, "furniture": furniture}
json.dump(layout, open(sys.argv[1], "w"), separators=(",", ":"))  # usage: gen-office-layout.py Resources/office-layout.json A
print(f"wrote {sys.argv[1]} variant {variant}: {COLS}x{ROWS}, {len(furniture)} items")
