#!/usr/bin/env python3
"""Replay a fake-TTY capture through a faithful screen + scrollback model.

ttty's grid lets `CSI A/B` walk into retained history, which a real terminal
never does (relative motion clamps to the visible screen). This model keeps
that split: `scrollback` rows are immutable once scrolled off, the cursor
lives only inside `screen`, and `OSC 9999;<cols>x<rows>` is the shim's
in-band resize marker.

Usage: fake_tty_model.py <capture.bin> [--dump] [--answer MARKER]
Prints row counts and a PASS/FAIL line for the duplicate-line contract: no
command-banner or streamed-output row may appear twice.
"""
import collections
import re
import sys

CSI = re.compile(r"\x1b\[([0-9;?]*)([@-~])")
OSC = re.compile(r"\x1b\]([0-9]+);(.*?)(\x07|\x1b\\)", re.S)

# Live chrome is legitimately repainted; duplicates there are not the bug.
CHROME = ("○", "❯", "…", "resize markers", "blocks output", "dist")


class Term:
    def __init__(self, width=80, height=24):
        self.width, self.height = width, height
        self.screen = [[" "] * width for _ in range(height)]
        self.scrollback = []
        self.row = 0
        self.col = 0
        self.pending_wrap = False

    def _scroll(self):
        self.scrollback.append("".join(self.screen[0]).rstrip())
        self.screen.pop(0)
        self.screen.append([" "] * self.width)

    def _newline(self):
        if self.row == self.height - 1:
            self._scroll()
        else:
            self.row += 1
        self.pending_wrap = False

    def _put(self, ch):
        if self.pending_wrap:
            self.col = 0
            self._newline()
        if self.col >= self.width:
            self.col = 0
            self._newline()
        self.screen[self.row][self.col] = ch
        self.col += 1
        if self.col >= self.width:
            self.pending_wrap = True

    def _erase_line(self):
        for c in range(self.col, self.width):
            self.screen[self.row][c] = " "

    def _erase_down(self):
        self._erase_line()
        for r in range(self.row + 1, self.height):
            self.screen[r] = [" "] * self.width

    def resize(self, width, height):
        self.width, self.height = width, height
        for r, row in enumerate(self.screen):
            self.screen[r] = (row + [" "] * width)[:width] if len(row) < width else row[:width]
        while len(self.screen) < height:
            self.screen.append([" "] * width)
        while len(self.screen) > height:
            self._scroll()
        self.row = min(self.row, height - 1)
        self.col = min(self.col, width - 1)
        self.pending_wrap = False

    def feed(self, data):
        i = 0
        while i < len(data):
            ch = data[i]
            if ch == "\x1b":
                m = OSC.match(data, i)
                if m:
                    if m.group(1) == "9999":
                        w, h = m.group(2).split("x")
                        self.resize(int(w), int(h))
                    i = m.end()
                    continue
                m = CSI.match(data, i)
                if m:
                    self._csi(m.group(1), m.group(2))
                    i = m.end()
                    continue
                i += 1
                continue
            if ch == "\r":
                self.col = 0
                self.pending_wrap = False
            elif ch == "\n":
                self._newline()
            elif ch == "\b":
                self.col = max(0, self.col - 1)
            else:
                self._put(ch)
            i += 1

    def _csi(self, params, final):
        try:
            n = int((params or "1").split(";")[0] or 1)
        except ValueError:
            n = 1
        if final == "A":
            self.row = max(0, self.row - n)
            self.pending_wrap = False
        elif final == "B":
            self.row = min(self.height - 1, self.row + n)
            self.pending_wrap = False
        elif final == "C":
            self.col = min(self.width - 1, self.col + n)
            self.pending_wrap = False
        elif final == "D":
            self.col = max(0, self.col - n)
            self.pending_wrap = False
        elif final == "G":
            self.col = min(self.width - 1, max(0, n - 1))
            self.pending_wrap = False
        elif final == "J":
            if params in ("2", "3"):
                self.screen = [[" "] * self.width for _ in range(self.height)]
            else:
                self._erase_down()
        elif final == "K":
            if params == "2":
                self.screen[self.row] = [" "] * self.width
            else:
                self._erase_line()

    def rows(self):
        return self.scrollback + ["".join(r).rstrip() for r in self.screen]


def main():
    path = sys.argv[1]
    answer = "DONE-MARKER"
    if "--answer" in sys.argv:
        answer = sys.argv[sys.argv.index("--answer") + 1]
    data = open(path, "rb").read().decode("utf-8", "replace")
    t = Term()
    t.feed(data)
    rows = t.rows()
    content = [r for r in rows if r.strip() and not any(c in r for c in CHROME)]
    counts = collections.Counter(content)
    dups = [(n, tx) for tx, n in counts.items() if n > 1]
    banners = [r for r in rows if "gh api" in r]
    answers = [r for r in rows if answer in r]
    print(f"scrollback rows: {len(t.scrollback)}  screen rows: {t.height}")
    print(f"content rows: {len(content)}  distinct: {len(counts)}")
    print(f"command banner rows: {len(banners)}")
    print(f"answer rows: {len(answers)}")
    if dups:
        print(f"DUPLICATED content rows: {len(dups)} groups")
        for n, tx in sorted(dups, reverse=True)[:5]:
            print(f"  x{n} {tx[:72]!r}")
    else:
        print("DUPLICATED content rows: 0")
    ok = not dups and len(answers) == 1
    print("RESULT: " + ("PASS" if ok else "FAIL"))
    if "--dump" in sys.argv:
        for i, r in enumerate(rows):
            print(f"{i:4d}|{r}")


if __name__ == "__main__":
    main()
