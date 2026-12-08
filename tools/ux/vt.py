"""A small VT100/xterm screen emulator with scrollback, used by tuicap.py.

pyte could not be installed in the audit sandbox (network installs were refused), so this module
is the terminal model.  It covers what Pi (pi-tui) and pz emit: cursor addressing, erase, SGR
(16/256/truecolour), scroll regions, IL/DL/ICH/DCH/ECH, SU/SD, save/restore cursor, autowrap with
deferred wrap, wide and combining characters, the alternate screen, DEC private modes (cursor
visibility, bracketed paste, synchronized output 2026, mouse, focus), OSC titles.  It also
keeps a scrollback of lines that scrolled off the top of the main screen and counts events that
matter for a UX audit (full clears, scrollback clears, unhandled sequences, U+FFFD).
"""
import codecs
import unicodedata
from collections import Counter

BOLD, DIM, ITALIC, UNDERLINE, BLINK, INVERSE, HIDDEN, STRIKE = 1, 2, 4, 8, 16, 32, 64, 128
FLAG_NAMES = [(BOLD, "b"), (DIM, "dim"), (ITALIC, "i"), (UNDERLINE, "u"), (BLINK, "blink"),
              (INVERSE, "inv"), (HIDDEN, "hid"), (STRIKE, "s")]
DEF = (None, None, 0)  # fg, bg, flags
BLANK = (" ", DEF)
ANSI16 = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white",
          "brblack", "brred", "brgreen", "bryellow", "brblue", "brmagenta", "brcyan", "brwhite"]


def cwidth(ch):
    o = ord(ch)
    if o < 0x300:
        return 1 if o >= 0x20 else 0
    cat = unicodedata.category(ch)
    if cat in ("Mn", "Me", "Cf") or o in (0x200B, 0x200C, 0x200D, 0xFE0F):
        return 0
    if unicodedata.east_asian_width(ch) in ("W", "F"):
        return 2
    return 1


def color_name(c):
    if c is None:
        return "-"
    if isinstance(c, int):
        return ANSI16[c] if c < 16 else f"#{c}"
    return "rgb" + c


class VT:
    def __init__(self, cols=120, rows=40, scrollback=20000, reply=None):
        self.cols, self.rows = cols, rows
        self.reply = reply or (lambda b: None)  # write bytes back to the application
        self.max_scrollback = scrollback
        self.dec = codecs.getincrementaldecoder("utf-8")(errors="replace")
        self.stats = Counter()
        self.unhandled = Counter()
        self.title = ""
        self.sync = False          # inside a synchronized-output (?2026) block
        self.modes = {}            # DEC private mode -> bool (as last set)
        self.kitty_flags = []      # pushed kitty keyboard flags
        self.alt = False
        self.scrollback = []       # list of rows scrolled off the main screen
        self.main = self._blank_screen()
        self.altbuf = self._blank_screen()
        self.buf = self.main
        self._saved_main_cursor = None
        self._reset_state()
        self.state = "ground"
        self.params_buf = ""
        self.osc_buf = ""
        self.pending_csi = ""

    # ---- state ---------------------------------------------------------------------------
    def _blank_screen(self):
        return [[BLANK] * self.cols for _ in range(self.rows)]

    def _reset_state(self):
        self.r = self.c = 0
        self.pen = DEF
        self.wrap_pending = False
        self.top, self.bottom = 0, self.rows - 1
        self.autowrap = True
        self.cursor_visible = True
        self.insert_mode = False
        self.origin = False
        self.saved = (0, 0, DEF, False)
        self.tabs = set(range(0, self.cols, 8))

    def resize(self, cols, rows):
        def fit(buf):
            out = []
            for row in buf[-rows:] if len(buf) > rows else buf:
                row = row[:cols] + [BLANK] * (cols - len(row))
                out.append(row)
            while len(out) < rows:
                out.append([BLANK] * cols)
            return out
        # a shrinking window pushes the top rows into scrollback on the main screen
        if rows < self.rows and not self.alt:
            drop = max(0, min(self.rows - rows, self.r - rows + 1))
            for _ in range(drop):
                self.scrollback.append(self.main.pop(0))
                self.r -= 1
        self.main = fit(self.main)
        self.altbuf = fit(self.altbuf)
        self.buf = self.altbuf if self.alt else self.main
        self.cols, self.rows = cols, rows
        self.top, self.bottom = 0, rows - 1
        self.r = min(self.r, rows - 1)
        self.c = min(self.c, cols - 1)
        self.wrap_pending = False
        self.tabs = set(range(0, cols, 8))
        self.stats["resizes"] += 1

    # ---- feeding -------------------------------------------------------------------------
    def feed(self, data: bytes):
        text = self.dec.decode(data)
        self.stats["bytes"] += len(data)
        self.stats["fffd"] += text.count("\ufffd")
        for ch in text:
            self._ch(ch)

    def _ch(self, ch):
        st = self.state
        o = ord(ch)
        if st == "ground":
            if o < 0x20 or o == 0x7F:
                self._c0(ch)
            else:
                self._put(ch)
        elif st == "esc":
            self._esc(ch)
        elif st == "csi":
            if o < 0x20:
                self._c0(ch)            # C0 inside CSI executes
            elif 0x20 <= o <= 0x3F:
                self.params_buf += ch
            elif 0x40 <= o <= 0x7E:
                self.state = "ground"
                self._csi(self.params_buf, ch)
            else:
                self.state = "ground"
        elif st == "esc_inter":          # ESC ( B etc.: swallow one final byte
            self.state = "ground"
        elif st == "osc":
            if ch == "\x07":
                self.state = "ground"
                self._osc(self.osc_buf)
            elif ch == "\x1b":
                self.state = "osc_esc"
            else:
                self.osc_buf += ch
        elif st == "osc_esc":
            self.state = "ground"
            self._osc(self.osc_buf)
            if ch != "\\":
                self._esc(ch)
        elif st == "str":                # DCS/APC/PM/SOS: ignore up to ST
            if ch == "\x1b":
                self.state = "str_esc"
            elif ch == "\x07":
                self.state = "ground"
        elif st == "str_esc":
            self.state = "ground"

    def _c0(self, ch):
        if ch == "\x1b":
            self.state = "esc"
        elif ch == "\n" or ch == "\x0b" or ch == "\x0c":
            self._index()
        elif ch == "\r":
            self.c = 0
            self.wrap_pending = False
        elif ch == "\b":
            if self.c > 0:
                self.c -= 1
            self.wrap_pending = False
        elif ch == "\t":
            nxt = [t for t in sorted(self.tabs) if t > self.c]
            self.c = nxt[0] if nxt else self.cols - 1
            self.wrap_pending = False
        elif ch == "\x07":
            self.stats["bell"] += 1

    def _esc(self, ch):
        self.state = "ground"
        if ch == "[":
            self.state = "csi"
            self.params_buf = ""
        elif ch == "]":
            self.state = "osc"
            self.osc_buf = ""
        elif ch in "PX^_":
            self.state = "str"
        elif ch in "()*+-./#%":
            self.state = "esc_inter"
        elif ch == "7":
            self.saved = (self.r, self.c, self.pen, self.wrap_pending)
        elif ch == "8":
            self.r, self.c, self.pen, self.wrap_pending = self.saved
        elif ch == "M":
            self._rindex()
        elif ch == "D":
            self._index()
        elif ch == "E":
            self.c = 0
            self._index()
        elif ch == "c":
            self.main = self._blank_screen()
            self.altbuf = self._blank_screen()
            self.buf = self.main
            self.alt = False
            self.scrollback = []
            self._reset_state()
            self.stats["ris"] += 1
        elif ch in "=>\\H":
            if ch == "H":
                self.tabs.add(self.c)
        elif ch == "\x1b":
            self.state = "esc"
        else:
            self.unhandled["ESC " + ch] += 1

    # ---- text ----------------------------------------------------------------------------
    def _put(self, ch):
        w = cwidth(ch)
        if w == 0:
            # combining: attach to previous cell
            r, c = self.r, self.c - (0 if self.wrap_pending else 1)
            if c >= 0:
                cell = self.buf[r][c]
                if cell[0] == "" and c > 0:
                    c -= 1
                    cell = self.buf[r][c]
                self.buf[r][c] = (cell[0] + ch, cell[1])
            return
        if self.wrap_pending and self.autowrap:
            self.c = 0
            self._index()
            self.stats["autowraps"] += 1
        self.wrap_pending = False
        if w == 2 and self.c == self.cols - 1:
            if self.autowrap:
                self.buf[self.r][self.c] = BLANK
                self.c = 0
                self._index()
            else:
                return
        row = self.buf[self.r]
        if self.insert_mode:
            row[self.c:self.c] = [BLANK] * w
            del row[self.cols:]
        row[self.c] = (ch, self.pen)
        if w == 2:
            row[self.c + 1] = ("", self.pen)
        self.c += w
        if self.c >= self.cols:
            self.c = self.cols - 1
            self.wrap_pending = True

    def _index(self):
        if self.r == self.bottom:
            self._scroll_up(1)
        elif self.r < self.rows - 1:
            self.r += 1
        self.wrap_pending = False

    def _rindex(self):
        if self.r == self.top:
            self._scroll_down(1)
        elif self.r > 0:
            self.r -= 1
        self.wrap_pending = False

    def _blank_row(self):
        return [(" ", (None, self.pen[1], 0))] * self.cols if self.pen[1] is not None else [BLANK] * self.cols

    def _scroll_up(self, n):
        n = min(n, self.bottom - self.top + 1)
        for _ in range(n):
            line = self.buf.pop(self.top)
            if self.top == 0 and not self.alt:
                self.scrollback.append(line)
                if len(self.scrollback) > self.max_scrollback:
                    del self.scrollback[0]
                self.stats["scrolled_lines"] += 1
            self.buf.insert(self.bottom, self._blank_row())

    def _scroll_down(self, n):
        n = min(n, self.bottom - self.top + 1)
        for _ in range(n):
            self.buf.pop(self.bottom)
            self.buf.insert(self.top, self._blank_row())

    # ---- OSC -----------------------------------------------------------------------------
    def _osc(self, s):
        num, _, rest = s.partition(";")
        if num in ("0", "2"):
            self.title = rest
        elif num == "8":
            self.stats["osc8"] += 1
        elif num in ("10", "11") and rest == "?":
            self.stats["osc_color_query"] += 1
        else:
            self.stats["osc_" + num] += 1

    # ---- CSI -----------------------------------------------------------------------------
    def _csi(self, pbuf, final):
        prefix = ""
        inter = ""
        body = pbuf
        while body and body[0] in "?<=>":
            prefix += body[0]
            body = body[1:]
        j = len(body)
        while j > 0 and body[j - 1] in " !\"#$%&'()*+,-./":
            j -= 1
        inter, body = body[j:], body[:j]
        params = []
        for p in body.split(";") if body else []:
            sub = p.split(":")
            try:
                params.append(int(sub[0]) if sub[0] != "" else None)
            except ValueError:
                params.append(None)
        if body.count(":"):
            sub_params = [p.split(":") for p in body.split(";")]
        else:
            sub_params = None

        def P(i, d=1):
            if i < len(params) and params[i] is not None:
                return params[i] if params[i] != 0 or d == 0 else d
            return d

        r, c = self.r, self.c
        f = final
        key = prefix + inter + f
        if prefix == "" and inter == "":
            if f == "A":
                self.r = max(self.top if r >= self.top else 0, r - P(0)); self.wrap_pending = False
            elif f == "B" or f == "e":
                self.r = min(self.bottom if r <= self.bottom else self.rows - 1, r + P(0)); self.wrap_pending = False
            elif f == "C" or f == "a":
                self.c = min(self.cols - 1, c + P(0)); self.wrap_pending = False
            elif f == "D":
                self.c = max(0, c - P(0)); self.wrap_pending = False
            elif f == "E":
                self.r = min(self.rows - 1, r + P(0)); self.c = 0; self.wrap_pending = False
            elif f == "F":
                self.r = max(0, r - P(0)); self.c = 0; self.wrap_pending = False
            elif f == "G" or f == "`":
                self.c = min(self.cols - 1, P(0) - 1); self.wrap_pending = False
            elif f == "d":
                self.r = min(self.rows - 1, P(0) - 1); self.wrap_pending = False
            elif f in "Hf":
                self.r = min(self.rows - 1, P(0) - 1)
                self.c = min(self.cols - 1, P(1) - 1)
                self.wrap_pending = False
                self.stats["cup"] += 1
            elif f == "J":
                self._erase_display(P(0, 0))
            elif f == "K":
                self._erase_line(P(0, 0))
            elif f == "L":
                if self.top <= r <= self.bottom:
                    n = min(P(0), self.bottom - r + 1)
                    for _ in range(n):
                        self.buf.pop(self.bottom)
                        self.buf.insert(r, self._blank_row())
                    self.c = 0; self.wrap_pending = False
            elif f == "M":
                if self.top <= r <= self.bottom:
                    n = min(P(0), self.bottom - r + 1)
                    for _ in range(n):
                        self.buf.pop(r)
                        self.buf.insert(self.bottom, self._blank_row())
                    self.c = 0; self.wrap_pending = False
            elif f == "@":
                n = min(P(0), self.cols - c)
                row = self.buf[r]
                row[c:c] = [BLANK] * n
                del row[self.cols:]
            elif f == "P":
                n = min(P(0), self.cols - c)
                row = self.buf[r]
                del row[c:c + n]
                row.extend([BLANK] * n)
            elif f == "X":
                n = min(P(0), self.cols - c)
                for k in range(n):
                    self.buf[r][c + k] = BLANK
            elif f == "S":
                self._scroll_up(P(0))
            elif f == "T":
                self._scroll_down(P(0))
            elif f == "b":
                pass
            elif f == "m":
                self._sgr(params, sub_params)
            elif f == "r":
                top = P(0) - 1
                bot = P(1, self.rows) - 1
                if 0 <= top < bot < self.rows:
                    self.top, self.bottom = top, bot
                    self.r = self.c = 0
                    self.wrap_pending = False
                    self.stats["decstbm"] += 1
            elif f == "s":
                self.saved = (self.r, self.c, self.pen, self.wrap_pending)
            elif f == "u":
                self.r, self.c, self.pen, self.wrap_pending = self.saved
            elif f == "h" or f == "l":
                for p in params or [None]:
                    if p == 4:
                        self.insert_mode = (f == "h")
            elif f == "n":
                p0 = params[0] if params else None
                if p0 == 6:
                    self.reply(f"\x1b[{self.r + 1};{self.c + 1}R".encode())
                elif p0 == 5:
                    self.reply(b"\x1b[0n")
            elif f == "c":
                self.reply(b"\x1b[?62;4c")
            elif f == "g":
                if (params[0] if params else 0) == 3:
                    self.tabs.clear()
            elif f == "t":
                self.stats["xtwinops"] += 1
            else:
                self.unhandled["CSI " + key] += 1
        elif prefix == "?" and inter == "" and f in "hl":
            on = f == "h"
            for p in params:
                self._dec(p, on)
        elif prefix == "?" and inter == "" and f == "u":
            self.stats["kitty_query"] += 1
        elif prefix == "?" and inter == "$" and f == "p":
            self.stats["decrqm"] += 1
        elif prefix == ">" and f == "u":
            self.kitty_flags.append(params[0] if params else 0)
            self.stats["kitty_push"] += 1
        elif prefix == "<" and f == "u":
            if self.kitty_flags:
                self.kitty_flags.pop()
        elif prefix == ">" and f == "m":
            self.stats["modifyotherkeys"] += 1
        elif prefix == ">" and f == "q":
            self.stats["xtversion_query"] += 1
        elif prefix == ">" and f == "c":
            self.reply(b"\x1b[>0;0;0c")
        elif inter == " " and f == "q":
            self.stats["cursor_shape"] += 1
        elif inter == "!" and f == "p":
            self._esc("c")
        else:
            self.unhandled["CSI " + key] += 1

    def _dec(self, p, on):
        self.modes[p] = on
        if p == 25:
            self.cursor_visible = on
        elif p == 7:
            self.autowrap = on
        elif p in (1049, 1047, 47):
            if on and not self.alt:
                self._saved_main_cursor = (self.r, self.c, self.pen)
                self.alt = True
                self.altbuf = self._blank_screen()
                self.buf = self.altbuf
                if p == 1049:
                    self.r = self.c = 0
                self.stats["alt_enter"] += 1
            elif not on and self.alt:
                self.alt = False
                self.buf = self.main
                if p == 1049 and self._saved_main_cursor:
                    self.r, self.c, self.pen = self._saved_main_cursor
                self.stats["alt_exit"] += 1
            self.wrap_pending = False
        elif p == 2026:
            self.sync = on
            if on:
                self.stats["sync_blocks"] += 1
        elif p == 6:
            self.origin = on
        elif p == 2004:
            pass
        elif p in (1000, 1002, 1003, 1006, 1004, 1, 12, 2027, 2031, 9001, 1015, 1005, 1007):
            pass
        else:
            self.stats[f"dec_{p}"] += 1

    def _erase_display(self, mode):
        self.stats[f"ed{mode}"] += 1
        blank = self._blank_row
        if mode == 0:
            self._erase_line(0)
            for i in range(self.r + 1, self.rows):
                self.buf[i] = blank()
        elif mode == 1:
            for i in range(0, self.r):
                self.buf[i] = blank()
            self._erase_line(1)
        elif mode == 2:
            for i in range(self.rows):
                self.buf[i] = blank()
        elif mode == 3:
            self.scrollback.clear()

    def _erase_line(self, mode):
        row = self.buf[self.r]
        fill = (" ", (None, self.pen[1], 0)) if self.pen[1] is not None else BLANK
        if mode == 0:
            for i in range(self.c, self.cols):
                row[i] = fill
        elif mode == 1:
            for i in range(0, self.c + 1):
                row[i] = fill
        elif mode == 2:
            for i in range(self.cols):
                row[i] = fill
        self.stats[f"el{mode}"] += 1

    def _sgr(self, params, sub):
        if not params:
            params = [0]
        fg, bg, fl = self.pen
        i = 0
        while i < len(params):
            p = params[i] if params[i] is not None else 0
            if p == 0:
                fg, bg, fl = DEF
            elif p == 1: fl |= BOLD
            elif p == 2: fl |= DIM
            elif p == 3: fl |= ITALIC
            elif p == 4: fl |= UNDERLINE
            elif p == 5 or p == 6: fl |= BLINK
            elif p == 7: fl |= INVERSE
            elif p == 8: fl |= HIDDEN
            elif p == 9: fl |= STRIKE
            elif p == 21: fl |= UNDERLINE
            elif p == 22: fl &= ~(BOLD | DIM)
            elif p == 23: fl &= ~ITALIC
            elif p == 24: fl &= ~UNDERLINE
            elif p == 25: fl &= ~BLINK
            elif p == 27: fl &= ~INVERSE
            elif p == 28: fl &= ~HIDDEN
            elif p == 29: fl &= ~STRIKE
            elif 30 <= p <= 37: fg = p - 30
            elif p == 39: fg = None
            elif 40 <= p <= 47: bg = p - 40
            elif p == 49: bg = None
            elif 90 <= p <= 97: fg = p - 90 + 8
            elif 100 <= p <= 107: bg = p - 100 + 8
            elif p in (38, 48, 58):
                col = None
                if sub and ":" in ";".join(":".join(s) for s in sub):
                    # colon form 38:2::r:g:b / 38:5:n  (all in one param group)
                    grp = sub[i] if i < len(sub) else []
                    try:
                        if len(grp) >= 3 and grp[1] == "5":
                            col = int(grp[2])
                        elif len(grp) >= 5 and grp[1] == "2":
                            vals = [int(x or 0) for x in grp[-3:]]
                            col = "%02x%02x%02x" % tuple(vals)
                    except ValueError:
                        pass
                elif i + 1 < len(params) and params[i + 1] == 5 and i + 2 < len(params):
                    col = params[i + 2] or 0
                    i += 2
                elif i + 1 < len(params) and params[i + 1] == 2 and i + 4 < len(params):
                    col = "%02x%02x%02x" % tuple((x or 0) & 255 for x in params[i + 2:i + 5])
                    i += 4
                if p == 38:
                    fg = col
                elif p == 48:
                    bg = col
            else:
                self.unhandled[f"SGR {p}"] += 1
            i += 1
        self.pen = (fg, bg, fl)

    # ---- inspection ------------------------------------------------------------------------
    def line_text(self, row):
        return "".join(ch for ch, _ in row).rstrip()

    def screen_text(self):
        return [self.line_text(r) for r in self.buf]

    def fingerprint(self):
        return hash(tuple(tuple(r) for r in self.buf))

    def row_tuples(self):
        return [tuple(r) for r in self.buf]

    def attr_runs(self, row):
        """Runs of non-default attributes on one row: list of (c0, c1, 'b inv fg:red bg:blue')."""
        runs = []
        start = None
        cur = None
        for i, (_, a) in enumerate(row + [(" ", DEF)]):
            if a != cur:
                if cur is not None and cur != DEF:
                    runs.append((start, i - 1, cur))
                cur, start = a, i
        out = []
        for c0, c1, (fg, bg, fl) in runs:
            names = [n for bit, n in FLAG_NAMES if fl & bit]
            if fg is not None:
                names.append("fg:" + color_name(fg))
            if bg is not None:
                names.append("bg:" + color_name(bg))
            out.append((c0, c1, " ".join(names)))
        return out
