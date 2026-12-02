#!/usr/bin/env python3
"""Shared Pyrlyn benchmark chart style (Python standard library only).

This file is the same in every repository that publishes benchmark charts
(pyrlyn/zgc, pyrlyn/zhttpd, pyrlyn/zkotlin, ...). Keep the copies identical: change the style here
first, then copy the file. Each repository keeps its own small script that reads that repository's
benchmark data and calls this module.

Design
------
* Brand: the Pyrlyn palette (pyrlyn/brand: accent blue `#4C8DFF` on dark / `#2F6BDB` on light) and the
  brand type: IBM Plex Mono for every number and identifier (falling back to JetBrains Mono and the
  system monospace), a system sans (Inter, then the OS UI font) for titles and captions.
* Our project is drawn in the brand accent, the baseline we compare with (Boehm GC, nginx, Kotlin/Native)
  in neutral gray. A small accent badge on each bar of ours gives the ratio to the baseline.
* One transparent graphic that reads on both GitHub themes: mid-tone colours only (the accent has
  3.9:1 contrast on white and 4.9:1 on #0d1117, the baseline gray 3.1:1 and 6.2:1, the text gray
  4.3:1 and 4.4:1) and hairline cards whose outline is a low-alpha gray. There is no
  `prefers-color-scheme` CSS: inside an `<img>` it follows the operating system, not the GitHub theme
  setting, so the two can disagree.
* Plain SVG presentation attributes only (no `<style>`, no web fonts, no scripts), so every renderer
  (browsers, GitHub, rsvg, resvg) draws the same picture.
* Output is deterministic: the same data gives byte-identical SVG.

Typical use
-----------
    from pyrlyn_style import Chart, Panel, Group, Bar, OURS, BASE, fmt_value
    chart = Chart("zhttpd vs nginx", "subtitle", legend=[("zhttpd", OURS), ("nginx", BASE)])
    chart.add(Panel("Throughput", "higher is better", [Group(None, [Bar(...), ...])], unit="requests per second"))
    chart.save("out.svg")             # always
    save_png("out.svg", "out.png")    # needs Chrome/Chromium, rsvg-convert, resvg or cairosvg
"""
import math
import os
import shutil
import subprocess
import sys
import tempfile

# ----------------------------------------------------------------------------- palette and type

OURS = "ours"        # the project being measured: brand accent
BASE = "base"        # the baseline it is compared with: neutral gray
KEY = "key"          # legend keys that explain an encoding (not a series): text gray
COLORS = {
    OURS: "#3B7DF0",   # between brand --accent-light #2F6BDB and --accent #4C8DFF
    BASE: "#8B949E",   # GitHub-neutral gray, 3.1:1 on white, 6.2:1 on #0d1117
    KEY: "#727B87",
}
TEXT = "#727B87"       # 4.3:1 on #ffffff, 4.4:1 on #0d1117
RULE = "#8B949E"       # hairlines and card outlines, always drawn at low opacity
MONO = ("'IBM Plex Mono', 'JetBrains Mono', ui-monospace, 'SF Mono', SFMono-Regular, Menlo, "
        "Consolas, 'DejaVu Sans Mono', 'Liberation Mono', monospace")
SANS = ("Inter, ui-sans-serif, system-ui, -apple-system, 'Segoe UI', Roboto, 'Helvetica Neue', "
        "Arial, sans-serif")
CHAR = 0.6             # monospace advance, in em
SANS_CHAR = 0.58       # conservative average sans advance, in em (used only to size legend chips)

MARGIN = 32
PAD = 20               # inside a card
CARD_GAP = 20
RX = 3.5               # bar end radius


def esc(s):
    return str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def mono_w(s, size):
    return len(str(s)) * CHAR * size


def sans_w(s, size, bold=False):
    return len(str(s)) * (SANS_CHAR + (0.03 if bold else 0)) * size


def txt(x, y, s, size, fill=TEXT, anchor="start", bold=False, sans=False, caps=False, opacity=None):
    """One text element. Mono (root font) by default; sans=True for titles and captions;
    caps=True draws muted small uppercase labels with tracking."""
    a = [f'x="{x:.1f}"' if isinstance(x, float) else f'x="{x}"', f'y="{y:.1f}"', f'font-size="{size}"']
    if sans:
        a.append(f'font-family="{SANS}"')
    if bold:
        a.append('font-weight="700"')
    if caps:
        a.append('letter-spacing="0.8"')
        s = str(s).upper()
    if anchor != "start":
        a.append(f'text-anchor="{anchor}"')
    a.append(f'fill="{fill}"')
    if opacity is not None:
        a.append(f'fill-opacity="{opacity}"')
    return f'<text {" ".join(a)}>{esc(s)}</text>'


# ----------------------------------------------------------------------------- number formatting

def fmt_value(v, decimals=None):
    """Compact exact label: 204,791 / 126 / 87.1 / 5.65 / 0.013."""
    if v is None:
        return "n/a"
    if decimals is not None:
        return f"{v:,.{decimals}f}"
    a = abs(v)
    if a >= 1000:
        return f"{v:,.0f}"
    if a >= 100:
        return f"{v:.0f}"
    if a >= 10:
        return f"{v:.1f}"
    if a >= 0.1:
        return f"{v:.2f}"
    if a == 0:
        return "0"
    return f"{v:.3g}"


def fmt_ratio(r):
    """Ratio to the baseline for the accent badge: 0.31x / 1.27x / 12x."""
    if r >= 10:
        return f"{r:.0f}\u00d7"
    if r < 0.01:
        return "<0.01\u00d7"
    return f"{r:.2f}\u00d7"


def fmt_tick(v, tick_max):
    """Axis tick: 0, 50k, 1.5M; plain with separators while the axis is small."""
    if v == 0:
        return "0"
    if tick_max >= 1e6:
        return f"{v / 1e6:g}M"
    if tick_max >= 1e4:
        return f"{v / 1e3:g}k"
    if abs(v - round(v)) < 1e-9:
        return f"{v:,.0f}"
    return f"{v:g}"


def time_unit(values_ms):
    """Pick (unit, factor) for durations given in ms: \u00b5s below 1 ms, otherwise ms."""
    vals = [v for v in values_ms if v is not None]
    if vals and max(vals) < 1.0:
        return "\u00b5s", 1000.0
    return "ms", 1.0


def nice_ticks(vmax, target=4):
    """Round ticks 0..tick_max with step 1/2/2.5/5 x 10^k, about `target` intervals."""
    if not vmax or vmax <= 0:
        return [0, 1]
    raw = vmax / target
    mag = 10 ** math.floor(math.log10(raw))
    step = next(m * mag for m in (1, 2, 2.5, 5, 10) if m * mag >= raw)
    n = math.ceil(vmax / step - 1e-9)
    return [round(i * step, 10) for i in range(n + 1)]


# ----------------------------------------------------------------------------- building blocks

class Bar:
    """One bar. role: OURS/BASE. style: 'solid' or 'outline'. lo/hi: optional min-max range rail.

    paired=True draws a range pair in one row: `value` (the larger, e.g. peak RSS, max pause) as a pale
    outlined bar and `inner` (the smaller, e.g. average RSS, p99 pause) as a solid bar inside it. The
    label reads "value / inner"."""

    def __init__(self, value, role=OURS, style="solid", name=None, lo=None, hi=None, paired=False, inner=None):
        self.value, self.role, self.style, self.name, self.lo, self.hi = value, role, style, name, lo, hi
        self.paired, self.inner = paired, inner

    def label(self, fmt, sep=" / "):
        if self.paired:
            if self.value is None and self.inner is None:
                return "n/a"
            return f"{fmt(self.value)}{sep}{fmt(self.inner)}"
        return fmt(self.value)


class Group:
    """Bars that belong together. `label` is drawn once, vertically centred on the group."""

    def __init__(self, label, bars, bold=False):
        self.label, self.bars, self.bold = label, bars, bold


class Header:
    """A small bold sub-heading between groups."""

    def __init__(self, text):
        self.text = text


def _card(out, x, y, w, h):
    out.append(f'<rect x="{x + 0.5}" y="{y + 0.5}" width="{w - 1}" height="{h - 1}" rx="12" fill="none" '
               f'stroke="{RULE}" stroke-opacity="0.32"/>')


def _card_head(out, x, y, title, note, mono_title):
    if mono_title:
        out.append(txt(x + PAD, y + PAD + 11, title, 13, bold=True))
    else:
        out.append(txt(x + PAD, y + PAD + 11, title, 14, bold=True, sans=True))
    if note:
        out.append(txt(x + PAD, y + PAD + 30, note, 10.5, sans=True, caps=True))


class Panel:
    """Horizontal bar panel (a card) with a shared linear axis.

    items: list of Group / Header. unit: axis title. note: muted caps line under the title.
    fmt: value formatter (v) -> str. bar_h: bar thickness in px. badges: draw the ratio to the
    baseline (a BASE bar in the same group, or the only BASE bar of the panel) for every OURS bar.
    """

    def __init__(self, title, note, items, unit="", fmt=fmt_value, bar_h=14, bar_gap=3, group_gap=8,
                 badges=True, title_mono=False):
        self.title, self.note, self.items, self.unit = title, note, items, unit
        self.fmt, self.bar_h, self.bar_gap, self.group_gap = fmt, bar_h, bar_gap, group_gap
        self.badges, self.title_mono = badges, title_mono

    HEAD_H = PAD + 46
    AXIS_H = 52
    KICKER_H = 26

    def _bars(self):
        return [b for g in self.items if isinstance(g, Group) for b in g.bars]

    def _group_h(self, g):
        rail = 8 if any(b.lo is not None for b in g.bars) else 0
        return len(g.bars) * (self.bar_h + self.bar_gap) - self.bar_gap + rail * len(g.bars) + self.group_gap

    def body_h(self):
        return sum(self.KICKER_H if isinstance(it, Header) else self._group_h(it) for it in self.items)

    def height(self):
        return self.HEAD_H + self.body_h() - self.group_gap + self.AXIS_H

    def _base_of(self, g):
        for b in g.bars:
            if b.role == BASE and b.value:
                return b.value
        bases = [b for b in self._bars() if b.role == BASE and b.value]
        return bases[0].value if len(bases) == 1 else None

    def draw(self, out, x, y, w, h=None):
        fs = 12
        bars = self._bars()
        _card(out, x, y, w, h or self.height())
        _card_head(out, x, y, self.title, self.note, self.title_mono)
        ix, iw = x + PAD, w - 2 * PAD
        labels = [g.label for g in self.items if isinstance(g, Group) and g.label] + \
                 [b.name for b in bars if b.name]
        gutter = max([mono_w(s, fs) for s in labels] or [0]) + (14 if labels else 0)
        top = [b.hi if b.hi is not None else b.value for b in bars if b.value is not None]
        top += [b.inner for b in bars if b.inner is not None]
        sep = "/" if any(b.paired for b in bars) and iw < 420 else " / "
        val_w = max([mono_w(b.label(self.fmt, sep), fs) for b in bars] or [0]) + 10
        chips = self.badges and any(b.role == OURS for b in bars) and any(b.role == BASE for b in bars)
        chip_w = 52 if chips else 0
        px0 = ix + gutter
        pw = max(iw - gutter - val_w - chip_w, 60)
        vmax = max(top) if top else 1
        for target in (4, 3, 2):                            # fewer ticks until the labels have room
            ticks = nice_ticks(vmax, target)
            tmax = ticks[-1]
            need = max(mono_w(fmt_tick(t, tmax), 10.5) for t in ticks) + 14
            if pw / tmax * (ticks[1] - ticks[0]) >= need:
                break
        sx = lambda v: px0 + pw * v / tmax

        body_y = y + self.HEAD_H
        body_h = self.body_h() - self.group_gap
        for t in ticks:                                     # dashed hairlines, solid zero line
            gx = sx(t)
            if t == 0:
                out.append(f'<line x1="{gx:.1f}" y1="{body_y - 4}" x2="{gx:.1f}" y2="{body_y + body_h + 4}" '
                           f'stroke="{RULE}" stroke-opacity="0.5"/>')
            else:
                out.append(f'<line x1="{gx:.1f}" y1="{body_y - 4}" x2="{gx:.1f}" y2="{body_y + body_h + 4}" '
                           f'stroke="{RULE}" stroke-opacity="0.28" stroke-dasharray="2 4"/>')
            out.append(txt(round(gx, 1), body_y + body_h + 20, fmt_tick(t, tmax), 10.5, anchor="middle"))
        if self.unit:
            out.append(txt(round(px0 + pw / 2, 1), body_y + body_h + 40, self.unit, 10.5, sans=True,
                           anchor="middle"))

        cy = body_y
        for it in self.items:
            if isinstance(it, Header):
                out.append(txt(ix, cy + 16, it.text, 11, bold=True, sans=True))
                cy += self.KICKER_H
                continue
            rail = 8 if any(b.lo is not None for b in it.bars) else 0
            gh = self._group_h(it) - self.group_gap
            base = self._base_of(it) if chips else None
            if it.label:
                out.append(txt(px0 - 10, cy + gh / 2 + 4, it.label, fs, anchor="end", bold=it.bold))
            by = cy
            for b in it.bars:
                col = COLORS[b.role]
                ty = by + self.bar_h / 2 + 4
                rx = min(RX, self.bar_h / 2)
                if b.name:
                    out.append(txt(px0 - 10, ty, b.name, fs, anchor="end", bold=True,
                                   fill=col if b.role == OURS else TEXT))
                if b.value is None and not (b.paired and b.inner is not None):
                    out.append(txt(px0 + 6, ty, "n/a", fs))
                else:
                    end = px0
                    if b.paired or b.style == "outline":
                        bw = max(pw * (b.value or 0) / tmax, 2)
                        out.append(f'<rect x="{px0 + 0.75:.2f}" y="{by + 0.75:.2f}" width="{max(bw - 1.5, 0.5):.1f}" '
                                   f'height="{self.bar_h - 1.5}" rx="{rx}" fill="{col}" fill-opacity="0.16" '
                                   f'stroke="{col}" stroke-width="1.5"/>')
                        end = px0 + bw
                        if b.paired and b.inner is not None:
                            iw2 = max(pw * b.inner / tmax, 2)
                            ih = max(self.bar_h - 6, 3)
                            out.append(f'<rect x="{px0:.1f}" y="{by + (self.bar_h - ih) / 2:.1f}" width="{iw2:.1f}" '
                                       f'height="{ih}" rx="{min(RX, ih / 2)}" fill="{col}"/>')
                            end = max(end, px0 + iw2)
                    else:
                        bw = max(pw * b.value / tmax, 2)
                        out.append(f'<rect x="{px0:.1f}" y="{by}" width="{bw:.1f}" height="{self.bar_h}" '
                                   f'rx="{rx}" fill="{col}"/>')
                        end = px0 + bw
                    if b.lo is not None and b.hi is not None:
                        ry = by + self.bar_h + 5
                        x0, x1 = sx(b.lo), sx(b.hi)
                        out.append(f'<path d="M{x0:.1f} {ry - 2.5}V{ry + 2.5}M{x0:.1f} {ry}H{x1:.1f}'
                                   f'M{x1:.1f} {ry - 2.5}V{ry + 2.5}" stroke="{col}" stroke-width="1.25" '
                                   f'stroke-linecap="round" fill="none"/>')
                        end = max(end, x1)
                    out.append(txt(round(end + 7, 1), ty, b.label(self.fmt, sep), fs,
                                   fill=col if b.role == OURS else TEXT, bold=not b.paired and b.style == "solid"))
                    if chips and b.role == OURS and base and b.value:
                        r = fmt_ratio(b.value / base)
                        cw = mono_w(r, 10.5) + 12
                        cxr = ix + iw
                        out.append(f'<rect x="{cxr - cw:.1f}" y="{by + self.bar_h / 2 - 8:.1f}" width="{cw:.1f}" '
                                   f'height="16" rx="8" fill="{COLORS[OURS]}" fill-opacity="0.14"/>')
                        out.append(txt(round(cxr - cw / 2, 1), by + self.bar_h / 2 + 3.8, r, 10.5,
                                       fill=COLORS[OURS], anchor="middle", bold=True))
                by += self.bar_h + self.bar_gap + (8 if rail else 0)
            cy += gh + self.group_gap


class MatrixPanel:
    """A compact card for results that vary along two axes (e.g. algorithm x build mode).

    rows / cols: labels. cells[row][col]: None (no such configuration), (value,) or (value, inner) for a
    pair drawn like Bar(paired=True). Every cell holds its value in text and a small data bar under it;
    all bars share one scale (the full cell width is the panel maximum). `best` marks the lowest
    value in accent bold ('min'), or nothing (None).
    """

    def __init__(self, title, note, rows, cols, cells, unit="", fmt=fmt_value, best="min", title_mono=True,
                 row_h=30):
        self.title, self.note, self.rows, self.cols, self.cells = title, note, rows, cols, cells
        self.unit, self.fmt, self.best, self.title_mono, self.row_h = unit, fmt, best, title_mono, row_h

    HEAD_H = PAD + 46
    COLS_H = 22

    def height(self):
        return self.HEAD_H + self.COLS_H + len(self.rows) * self.row_h + 36

    def draw(self, out, x, y, w, h=None):
        fs = 11
        _card(out, x, y, w, h or self.height())
        _card_head(out, x, y, self.title, self.note, self.title_mono)
        ix, iw = x + PAD, w - 2 * PAD
        gutter = max(mono_w(r, fs) for r in self.rows) + 10
        cw = (iw - gutter) / len(self.cols)
        paired = any(c is not None and len(c) > 1 for r in self.cells for c in r)
        sep = "/" if paired else ""
        vals = [v for r in self.cells for c in r if c for v in c if v is not None]
        vmax = max(vals) if vals else 1
        vmax = vmax or 1
        flat = [c[0] for r in self.cells for c in r if c and c[0] is not None]
        low = min(flat) if flat else None
        best = low if (self.best == "min" and low and flat.count(low) == 1) else None
        top = y + self.HEAD_H
        for ci, cl in enumerate(self.cols):
            out.append(txt(round(ix + gutter + ci * cw + 4, 1), top + 8, cl, 10.5, sans=True))
        out.append(f'<line x1="{ix}" y1="{top + 16}" x2="{ix + iw}" y2="{top + 16}" stroke="{RULE}" '
                   f'stroke-opacity="0.3"/>')
        for ri, rl in enumerate(self.rows):
            ry = top + self.COLS_H + ri * self.row_h
            out.append(txt(ix, ry + 13, rl, fs, bold=False))
            for ci in range(len(self.cols)):
                c = self.cells[ri][ci]
                cx = ix + gutter + ci * cw + 4
                if c is None:
                    out.append(txt(cx, ry + 13, "\u2013", fs, opacity=0.6))
                    continue
                if all(v is None for v in c):
                    out.append(txt(cx, ry + 13, "n/a", fs))
                    continue
                col = COLORS[OURS]
                label = (f"{self.fmt(c[0])}{sep}{self.fmt(c[1])}" if len(c) > 1 else self.fmt(c[0]))
                is_best = best is not None and c[0] == best
                out.append(txt(cx, ry + 13, label, 10.5 if paired else fs, fill=col if is_best else TEXT,
                               bold=is_best))
                bw = cw - 12
                if len(c) > 1:
                    w1 = max(bw * (c[0] or 0) / vmax, 2)
                    out.append(f'<rect x="{cx + 0.75:.2f}" y="{ry + 18.75:.2f}" width="{max(w1 - 1.5, 0.5):.1f}" '
                               f'height="7.5" rx="3.75" fill="{col}" fill-opacity="0.16" stroke="{col}" '
                               f'stroke-width="1.5"/>')
                    if c[1] is not None:
                        w2 = max(bw * c[1] / vmax, 2)
                        out.append(f'<rect x="{cx:.1f}" y="{ry + 20}" width="{w2:.1f}" height="4" rx="2" '
                                   f'fill="{col}"/>')
                elif c[0] is not None:
                    out.append(f'<rect x="{cx:.1f}" y="{ry + 19}" width="{max(bw * c[0] / vmax, 2):.1f}" height="6" '
                               f'rx="3" fill="{col}"/>')
        fy = top + self.COLS_H + len(self.rows) * self.row_h + 14
        out.append(txt(ix, fy, f"Full bar = {self.fmt(vmax)} {self.unit}", 10.5, sans=True))


class Chart:
    """Kicker, title, subtitle, one chip row, a two-column grid of cards, optional footnotes.
    Transparent background."""

    def __init__(self, title, subtitle, legend=(), footnote=None, width=960, columns=2, aria=None, kicker=None):
        self.title, self.subtitle, self.legend, self.footnote = title, subtitle, list(legend), footnote
        self.width, self.columns, self.aria, self.kicker = width, columns, aria or title, kicker
        self.panels = []

    def add(self, panel):
        self.panels.append(panel)
        return self

    def _legend(self, o, x, y):
        """One row of chips: [dot label] ... | [key glyph label]. y is the chip top."""
        for item in self.legend:
            if item is None:
                x += 6
                continue
            name, role = item[0], item[1]
            style = item[2] if len(item) > 2 else "solid"
            col = COLORS[role]
            cw = 34 + sans_w(name, 12)
            o.append(f'<rect x="{x + 0.5}" y="{y + 0.5}" width="{cw:.1f}" height="26" rx="13" fill="none" '
                     f'stroke="{RULE}" stroke-opacity="0.4"/>')
            if style == "outline":
                o.append(f'<rect x="{x + 12.75}" y="{y + 8.75}" width="10.5" height="8.5" rx="2.5" fill="{col}" '
                         f'fill-opacity="0.16" stroke="{col}" stroke-width="1.5"/>')
            elif role == KEY:
                o.append(f'<rect x="{x + 12}" y="{y + 11}" width="12" height="4" rx="2" fill="{col}"/>')
            else:
                o.append(f'<circle cx="{x + 18}" cy="{y + 13}" r="4.5" fill="{col}"/>')
            o.append(txt(x + 30, y + 17.2, name, 12, sans=True))
            x += cw + 8
        return x

    def svg(self):
        W = self.width
        inner = W - 2 * MARGIN
        cw = (inner - CARD_GAP * (self.columns - 1)) / self.columns
        o = []
        y = MARGIN
        if self.kicker:
            o.append(txt(MARGIN, y + 8, self.kicker, 10.5, fill=COLORS[OURS], sans=True, caps=True, bold=True))
        o.append(txt(MARGIN, y + 38, self.title, 24, sans=True, bold=True))
        o.append(txt(MARGIN, y + 62, self.subtitle, 13, sans=True))
        y += 82
        if self.legend:
            self._legend(o, MARGIN, y)
            y += 26
        y += 26
        rows = [self.panels[i:i + self.columns] for i in range(0, len(self.panels), self.columns)]
        for row in rows:
            h = max(p.height() for p in row)
            for ci, p in enumerate(row):
                p.draw(o, MARGIN + ci * (cw + CARD_GAP), y, cw, h)
            y += h + CARD_GAP
        if self.footnote:
            y += 2
            for line in ([self.footnote] if isinstance(self.footnote, str) else self.footnote):
                o.append(txt(MARGIN, y + 10, line, 12, sans=True))
                y += 19
        H = int(math.ceil(y - CARD_GAP + MARGIN if not self.footnote else y + MARGIN - 6))
        head = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
                f'role="img" aria-label="{esc(self.aria)}" font-family="{MONO}">\n'
                f'<title>{esc(self.title)}</title>\n')
        return head + "\n".join(o) + "\n</svg>\n"

    def save(self, path):
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(self.svg())


# ----------------------------------------------------------------------------- PNG export

_CHROME_CANDIDATES = (
    os.environ.get("CHROME", ""),
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "chrome",
)


def _find_chrome():
    for c in _CHROME_CANDIDATES:
        if c and (os.path.isfile(c) or shutil.which(c)):
            return c
    return None


def png_converter():
    """Name of the first available SVG -> PNG converter, or None."""
    if _find_chrome():
        return "chrome"
    for tool in ("rsvg-convert", "resvg"):
        if shutil.which(tool):
            return tool
    try:
        import cairosvg  # noqa: F401
        return "cairosvg"
    except ImportError:
        return None


def save_png(svg_path, png_path, scale=2):
    """Render an SVG to a transparent PNG at `scale`x. Returns the converter used, or None if there
    is none (the SVG is still the primary output; install Chrome/Chromium or librsvg for the PNG)."""
    import re
    src = open(svg_path, encoding="utf-8").read()
    m = re.search(r'width="(\d+)" height="(\d+)"', src)
    w, h = int(m.group(1)), int(m.group(2))
    conv = png_converter()
    if conv == "chrome":
        with tempfile.TemporaryDirectory() as td:
            html = os.path.join(td, "chart.html")
            with open(html, "w", encoding="utf-8") as f:
                f.write('<!doctype html><meta charset="utf-8"><style>html,body{margin:0;background:transparent}'
                        'svg{display:block}</style>' + src.split("?>")[-1])
            subprocess.run([_find_chrome(), "--headless=new", "--disable-gpu", "--hide-scrollbars",
                            "--no-sandbox", "--force-device-scale-factor=%d" % scale,
                            "--default-background-color=00000000", "--window-size=%d,%d" % (w, h),
                            "--screenshot=" + os.path.abspath(png_path), "file://" + html],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    elif conv == "rsvg-convert":
        subprocess.run(["rsvg-convert", "-z", str(scale), "-o", png_path, svg_path], check=True)
    elif conv == "resvg":
        subprocess.run(["resvg", "-z", str(scale), svg_path, png_path], check=True)
    elif conv == "cairosvg":
        import cairosvg
        cairosvg.svg2png(url=svg_path, write_to=png_path, scale=scale)
    else:
        print(f"warning: no SVG->PNG converter found (Chrome, Chromium, rsvg-convert, resvg, cairosvg); "
              f"skipped {png_path}", file=sys.stderr)
    return conv
