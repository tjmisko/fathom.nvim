"""Render `tmux capture-pane -e -p` output (ANSI truecolor) to a PNG.

    python3 -I proto/ansi2png.py capture.ansi out.png
"""
import re
from typing import Any
import sys

from PIL import Image, ImageDraw, ImageFont

FONT_DIR = "/home/tjmisko/.local/share/fonts/jetbrains-mono/"
SIZE = 15
DEFAULT_FG = (205, 214, 244)  # catppuccin mocha text
DEFAULT_BG = (30, 30, 46)  # catppuccin mocha base
PALETTE16 = [
    (69, 71, 90), (243, 139, 168), (166, 227, 161), (249, 226, 175),
    (137, 180, 250), (245, 194, 231), (148, 226, 213), (186, 194, 222),
    (88, 91, 112), (243, 139, 168), (166, 227, 161), (249, 226, 175),
    (137, 180, 250), (245, 194, 231), (148, 226, 213), (166, 173, 200),
]


def xterm256(n):
    if n < 16:
        return PALETTE16[n]
    if n < 232:
        n -= 16
        steps = [0, 95, 135, 175, 215, 255]
        return (steps[n // 36], steps[(n // 6) % 6], steps[n % 6])
    v = 8 + (n - 232) * 10
    return (v, v, v)


def load_fonts():
    def f(name):
        return ImageFont.truetype(FONT_DIR + name, SIZE)

    return {
        (False, False): f("JetBrainsMono-Regular.otf"),
        (True, False): f("JetBrainsMono-Bold.otf"),
        (False, True): f("JetBrainsMono-Italic.otf"),
        (True, True): f("JetBrainsMono-BoldItalic.otf"),
    }


SGR = re.compile(r"\x1b\[([0-9;:]*)m")


def parse(text):
    """Yield rows of cells: (char, fg, bg, bold, italic, underline)."""
    rows = []
    state: dict[str, Any] = dict(fg=None, bg=None, bold=False, italic=False, under=False, rev=False)
    for line in text.split("\n"):
        cells = []
        pos = 0
        for m in SGR.finditer(line):
            for ch in line[pos:m.start()]:
                cells.append((ch, dict(state)))
            pos = m.end()
            params = [p for p in re.split("[;:]", m.group(1))] or ["0"]
            i = 0
            while i < len(params):
                p = int(params[i] or 0)
                if p == 0:
                    state.update(fg=None, bg=None, bold=False, italic=False, under=False, rev=False)
                elif p == 1:
                    state["bold"] = True
                elif p == 3:
                    state["italic"] = True
                elif p == 4:
                    state["under"] = True
                elif p == 7:
                    state["rev"] = True
                elif p == 22:
                    state["bold"] = False
                elif p == 23:
                    state["italic"] = False
                elif p == 24:
                    state["under"] = False
                elif p == 27:
                    state["rev"] = False
                elif p in (38, 48):
                    key = "fg" if p == 38 else "bg"
                    mode = int(params[i + 1])
                    if mode == 2:
                        state[key] = tuple(int(x) for x in params[i + 2:i + 5])
                        i += 4
                    elif mode == 5:
                        state[key] = xterm256(int(params[i + 2]))
                        i += 2
                elif p == 39:
                    state["fg"] = None
                elif p == 49:
                    state["bg"] = None
                elif 30 <= p <= 37:
                    state["fg"] = PALETTE16[p - 30]
                elif 40 <= p <= 47:
                    state["bg"] = PALETTE16[p - 40]
                elif 90 <= p <= 97:
                    state["fg"] = PALETTE16[p - 90 + 8]
                elif 100 <= p <= 107:
                    state["bg"] = PALETTE16[p - 100 + 8]
                i += 1
        for ch in line[pos:]:
            cells.append((ch, dict(state)))
        rows.append(cells)
    while rows and not rows[-1]:
        rows.pop()
    return rows


FALLBACK = ImageFont.truetype("/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf", SIZE)


def render(text, out):
    fonts = load_fonts()
    regular = fonts[(False, False)]
    cell_w = round(regular.getlength("M"))
    ascent, descent = regular.getmetrics()
    cell_h = int((ascent + descent) * 1.2)
    rows = parse(text)
    cols = max((len(r) for r in rows), default=1)
    pad = 12
    img = Image.new("RGB", (cols * cell_w + 2 * pad, len(rows) * cell_h + 2 * pad), DEFAULT_BG)
    draw = ImageDraw.Draw(img)
    for y, row in enumerate(rows):
        for x, (ch, st) in enumerate(row):
            fg = st["fg"] or DEFAULT_FG
            bg = st["bg"]
            if st["rev"]:
                fg, bg = (bg or DEFAULT_BG), fg
            px, py = pad + x * cell_w, pad + y * cell_h
            if bg:
                draw.rectangle([px, py, px + cell_w, py + cell_h], fill=bg)
            if ch != " ":
                if ch in "▌│─╭╮╰╯":
                    draw_box(draw, ch, px, py, cell_w, cell_h, fg)
                else:
                    font = fonts[(st["bold"], st["italic"])]
                    if 0x2800 <= ord(ch) <= 0x28FF:  # braille: JetBrains Mono lacks it
                        font = FALLBACK
                    draw.text((px, py + (cell_h - ascent - descent) // 2), ch, font=font, fill=fg)
            if st["under"]:
                draw.line([px, py + cell_h - 2, px + cell_w, py + cell_h - 2], fill=fg)
    img.save(out)


def draw_box(draw, ch, x, y, w, h, color):
    """Box drawing by hand, so lines join across cells like in a terminal."""
    cx, cy = x + w // 2, y + h // 2
    if ch == "▌":
        draw.rectangle([x, y, x + w // 2 - 1, y + h], fill=color)
    elif ch == "│":
        draw.line([cx, y, cx, y + h], fill=color)
    elif ch == "─":
        draw.line([x, cy, x + w, cy], fill=color)
    elif ch == "╭":
        draw.line([cx, cy, x + w, cy], fill=color)
        draw.line([cx, cy, cx, y + h], fill=color)
    elif ch == "╮":
        draw.line([x, cy, cx, cy], fill=color)
        draw.line([cx, cy, cx, y + h], fill=color)
    elif ch == "╰":
        draw.line([cx, y, cx, cy], fill=color)
        draw.line([cx, cy, x + w, cy], fill=color)
    elif ch == "╯":
        draw.line([cx, y, cx, cy], fill=color)
        draw.line([x, cy, cx, cy], fill=color)


if __name__ == "__main__":
    with open(sys.argv[1], encoding="utf-8") as fh:
        render(fh.read(), sys.argv[2])
