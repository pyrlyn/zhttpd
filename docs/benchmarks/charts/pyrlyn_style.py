#!/usr/bin/env python3
"""Shared Pyrlyn benchmark chart style (Python standard library only).

This file is the same in every repository that publishes benchmark charts
(pyrlyn/zgc, pyrlyn/zhttpd, pyrlyn/zkotlin, ...). Keep the copies identical: change the style here
first, then copy the file. Each repository keeps its own small script that reads that repository's
benchmark data and calls this module.

Design
------
* Brand: the Pyrlyn palette (pyrlyn/brand: accent blue `#4C8DFF` on dark / `#2F6BDB` on light, ink
  `#0C0E11`, paper `#F4F2ED`) and the brand type (IBM Plex Mono, with JetBrains Mono and system
  monospace fallbacks; every size in the charts is monospace so widths are the same in every font).
* Our project is drawn in the brand accent, the baseline we compare with (Boehm GC, nginx, Kotlin/Native)
  in neutral gray.
* One transparent graphic that reads on both GitHub themes: mid-tone colours only (the accent has
  3.9:1 contrast on white and 4.9:1 on #0d1117, the baseline gray 3.1:1 and 6.2:1, the text gray
  4.3:1 and 4.4:1). There is no `prefers-color-scheme` CSS: inside an `<img>` it follows the operating
  system, not the GitHub theme setting, so the two can disagree.
* Plain SVG presentation attributes only (no `<style>`, no web fonts, no scripts), so every renderer
  (browsers, GitHub, rsvg, resvg) draws the same picture.
* Output is deterministic: the same data gives byte-identical SVG.

Typical use
-----------
    from pyrlyn_style import Chart, Panel, Group, Bar, OURS, BASE, fmt_value
    chart = Chart("zhttpd vs nginx", "subtitle", legend=[("zhttpd", OURS), ("nginx", BASE)])
    chart.add(Panel("Throughput", "requests/s, higher is better", [Group(None, [Bar(...), ...])]))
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
RULE = "#8B949E"       # hairlines, drawn at low opacity
FONT = ("'IBM Plex Mono', 'JetBrains Mono', ui-monospace, 'SF Mono', SFMono-Regular, Menlo, "
        "Consolas, 'DejaVu Sans Mono', 'Liberation Mono', monospace")
CHAR = 0.6             # monospace advance, in em (IBM Plex, JetBrains, SF Mono, Menlo, Consolas)

FS_TITLE, FS_SUB, FS_PANEL, FS_LABEL, FS_TICK = 20, 12, 13, 12, 11
MARGIN = 28
BOLD = ' font-weight="700"'


def esc(s):
    return str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def text_w(s, size, bold=False):
    return len(str(s)) * CHAR * size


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
    """Pick (unit, factor) for durations given in ms: µs below 1 ms, otherwise ms."""
    vals = [v for v in values_ms if v is not None]
    if vals and max(vals) < 1.0:
        return "µs", 1000.0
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

    def label(self, fmt):
        if self.paired:
            if self.value is None and self.inner is None:
                return "n/a"
            return f"{fmt(self.value)} / {fmt(self.inner)}"
        return fmt(self.value)


class Group:
    """Bars that belong together. `label` is drawn once, vertically centred on the group."""

    def __init__(self, label, bars, bold=False):
        self.label, self.bars, self.bold = label, bars, bold


class Header:
    """A small bold sub-heading between groups."""

    def __init__(self, text):
        self.text = text


class Panel:
    """Horizontal bar panel with a shared linear axis.

    items: list of Group / Header. unit: axis unit text. note: second title line.
    fmt: value formatter (v) -> str. bar_h: bar thickness in px.
    """

    def __init__(self, title, note, items, unit="", fmt=fmt_value, bar_h=14, bar_gap=2, group_gap=7,
                 range_note=False):
        self.title, self.note, self.items, self.unit = title, note, items, unit
        self.fmt, self.bar_h, self.bar_gap, self.group_gap = fmt, bar_h, bar_gap, group_gap
        self.range_note = range_note

    # -- geometry
    HEAD_H = 54
    AXIS_H = 44
    KICKER_H = 22

    def _bars(self):
        return [b for g in self.items if isinstance(g, Group) for b in g.bars]

    def _group_h(self, g):
        rail = 7 if any(b.lo is not None for b in g.bars) else 0
        return len(g.bars) * (self.bar_h + self.bar_gap) - self.bar_gap + rail * len(g.bars) + self.group_gap

    def body_h(self):
        h = 0
        for it in self.items:
            h += self.KICKER_H if isinstance(it, Header) else self._group_h(it)
        return h

    def height(self):
        return self.HEAD_H + self.body_h() + self.AXIS_H

    # -- drawing
    def draw(self, out, x, y, w):
        fs = FS_LABEL
        bars = self._bars()
        labels = [g.label for g in self.items if isinstance(g, Group) and g.label] + \
                 [b.name for b in bars if b.name]
        gutter = max([text_w(s, fs) for s in labels] or [0]) + (14 if labels else 0)
        top = [b.hi if b.hi is not None else b.value for b in bars if b.value is not None]
        top += [b.inner for b in bars if b.inner is not None]
        vmax = max(top) if top else 1
        ticks = nice_ticks(vmax)
        tmax = ticks[-1]
        val_w = max([text_w(b.label(self.fmt), fs) for b in bars] or [0]) + 10
        px0 = x + gutter
        pw = max(w - gutter - val_w, 60)
        sx = lambda v: px0 + pw * v / tmax

        out.append(f'<line x1="{x}" y1="{y + 0.5}" x2="{x + w}" y2="{y + 0.5}" stroke="{RULE}" '
                   f'stroke-opacity="0.35"/>')
        out.append(f'<text x="{x}" y="{y + 22}" font-size="{FS_PANEL}" font-weight="700" fill="{TEXT}">'
                   f'{esc(self.title)}</text>')
        if self.note:
            out.append(f'<text x="{x}" y="{y + 39}" font-size="{FS_SUB}" fill="{TEXT}">{esc(self.note)}</text>')

        body_y = y + self.HEAD_H
        body_h = self.body_h() - self.group_gap  # no trailing gap before the axis
        for t in ticks:                                     # minimal grid: vertical hairlines
            gx = sx(t)
            out.append(f'<line x1="{gx:.1f}" y1="{body_y - 2}" x2="{gx:.1f}" y2="{body_y + body_h + 4}" '
                       f'stroke="{RULE}" stroke-opacity="{0.5 if t == 0 else 0.2}"/>')
            out.append(f'<text x="{gx:.1f}" y="{body_y + body_h + 19}" font-size="{FS_TICK}" '
                       f'text-anchor="middle" fill="{TEXT}">{esc(fmt_tick(t, tmax))}</text>')
        if self.unit:                                       # axis title, centred under the ticks
            out.append(f'<text x="{px0 + pw / 2:.1f}" y="{body_y + body_h + 38}" font-size="{FS_TICK}" '
                       f'text-anchor="middle" fill="{TEXT}">{esc(self.unit)}</text>')

        cy = body_y
        for it in self.items:
            if isinstance(it, Header):
                out.append(f'<text x="{x}" y="{cy + 15}" font-size="{FS_TICK}" font-weight="700" '
                           f'fill="{TEXT}">{esc(it.text)}</text>')
                cy += self.KICKER_H
                continue
            rail = 7 if any(b.lo is not None for b in it.bars) else 0
            gh = self._group_h(it) - self.group_gap
            if it.label:
                out.append(f'<text x="{px0 - 10}" y="{cy + gh / 2 + 4:.1f}" font-size="{fs}" '
                           f'text-anchor="end" fill="{TEXT}"{BOLD if it.bold else ""}>'
                           f'{esc(it.label)}</text>')
            by = cy
            for b in it.bars:
                col = COLORS[b.role]
                if b.name:
                    out.append(f'<text x="{px0 - 10}" y="{by + self.bar_h / 2 + 4:.1f}" font-size="{fs}" '
                               f'text-anchor="end" fill="{col if b.role == OURS else TEXT}" '
                               f'font-weight="700">{esc(b.name)}</text>')
                if b.value is None and not (b.paired and b.inner is not None):
                    out.append(f'<text x="{px0 + 6}" y="{by + self.bar_h / 2 + 4:.1f}" font-size="{fs}" '
                               f'fill="{TEXT}">n/a</text>')
                else:
                    end = px0
                    if b.paired:
                        bw = max(pw * (b.value or 0) / tmax, 1.5)
                        out.append(f'<rect x="{px0 + 0.75:.2f}" y="{by + 0.75:.2f}" width="{max(bw - 1.5, 0.5):.1f}" '
                                   f'height="{self.bar_h - 1.5}" rx="1.5" fill="{col}" fill-opacity="0.18" '
                                   f'stroke="{col}" stroke-width="1.5"/>')
                        end = px0 + bw
                        if b.inner is not None:
                            iw = max(pw * b.inner / tmax, 1.5)
                            out.append(f'<rect x="{px0:.1f}" y="{by + 3}" width="{iw:.1f}" height="{self.bar_h - 6}" '
                                       f'rx="1" fill="{col}"/>')
                            end = max(end, px0 + iw)
                    else:
                        bw = max(pw * b.value / tmax, 1.5)
                        if b.style == "outline":
                            out.append(f'<rect x="{px0 + 0.75:.2f}" y="{by + 0.75:.2f}" width="{max(bw - 1.5, 0.5):.1f}" '
                                       f'height="{self.bar_h - 1.5}" rx="1.5" fill="{col}" fill-opacity="0.18" '
                                       f'stroke="{col}" stroke-width="1.5"/>')
                        else:
                            out.append(f'<rect x="{px0:.1f}" y="{by}" width="{bw:.1f}" height="{self.bar_h}" '
                                       f'rx="1.5" fill="{col}"/>')
                        end = px0 + bw
                    if b.lo is not None and b.hi is not None:
                        ry = by + self.bar_h + 4
                        x0, x1 = sx(b.lo), sx(b.hi)
                        out.append(f'<path d="M{x0:.1f} {ry - 2.5}V{ry + 2.5}M{x0:.1f} {ry}H{x1:.1f}'
                                   f'M{x1:.1f} {ry - 2.5}V{ry + 2.5}" stroke="{col}" stroke-width="1.25" '
                                   f'fill="none"/>')
                        end = max(end, x1)
                    out.append(f'<text x="{end + 6:.1f}" y="{by + self.bar_h / 2 + 4:.1f}" font-size="{fs}" '
                               f'fill="{col if b.role == OURS else TEXT}"'
                               f'{BOLD if b.style == "solid" and not b.paired else ""}>{esc(b.label(self.fmt))}</text>')
                by += self.bar_h + self.bar_gap + (7 if rail else 0)
            cy += gh + self.group_gap


class Chart:
    """Title block, legend, a two-column grid of panels, optional footnote. Transparent background."""

    def __init__(self, title, subtitle, legend=(), footnote=None, width=960, columns=2, aria=None):
        self.title, self.subtitle, self.legend, self.footnote = title, subtitle, list(legend), footnote
        self.width, self.columns, self.aria = width, columns, aria or title
        self.panels = []

    def add(self, panel):
        self.panels.append(panel)
        return self

    def svg(self):
        W, gap = self.width, 32
        inner = W - 2 * MARGIN
        pw = (inner - gap * (self.columns - 1)) / self.columns
        o = []
        o.append(f'<text x="{MARGIN}" y="{MARGIN + 14}" font-size="{FS_TITLE}" font-weight="700" '
                 f'fill="{TEXT}">{esc(self.title)}</text>')
        o.append(f'<text x="{MARGIN}" y="{MARGIN + 36}" font-size="{FS_SUB}" fill="{TEXT}">{esc(self.subtitle)}</text>')
        lx, ly = MARGIN, MARGIN + 62
        for item in self.legend:
            if item is None:                                # separator between key groups
                o.append(f'<line x1="{lx}" y1="{ly - 11}" x2="{lx}" y2="{ly + 3}" stroke="{RULE}" stroke-opacity="0.5"/>')
                lx += 24
                continue
            name, role = item[0], item[1]
            style = item[2] if len(item) > 2 else "solid"
            col = COLORS[role]
            if style == "outline":
                o.append(f'<rect x="{lx + 0.75}" y="{ly - 9.25}" width="12.5" height="10.5" rx="1.5" fill="{col}" '
                         f'fill-opacity="0.18" stroke="{col}" stroke-width="1.5"/>')
            else:
                o.append(f'<rect x="{lx}" y="{ly - 10}" width="14" height="12" rx="1.5" fill="{col}"/>')
            o.append(f'<text x="{lx + 22}" y="{ly}" font-size="{FS_LABEL}" fill="{TEXT}">{esc(name)}</text>')
            lx += 22 + text_w(name, FS_LABEL) + 24
        y = MARGIN + 92
        rows = [self.panels[i:i + self.columns] for i in range(0, len(self.panels), self.columns)]
        for row in rows:
            for ci, p in enumerate(row):
                p.draw(o, MARGIN + ci * (pw + gap), y, pw)
            y += max(p.height() for p in row) + 18
        if self.footnote:
            for line in ([self.footnote] if isinstance(self.footnote, str) else self.footnote):
                o.append(f'<text x="{MARGIN}" y="{y + 12}" font-size="{FS_SUB}" fill="{TEXT}">{esc(line)}</text>')
                y += 18
            y += 4
        H = int(math.ceil(y + MARGIN - 18 if not self.footnote else y + MARGIN - 8))
        head = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
                f'role="img" aria-label="{esc(self.aria)}" font-family="{FONT}">\n'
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
