#!/usr/bin/env python3
"""Check the actual solid sRGB foreground/background pairs used by TVControls."""
from pathlib import Path
import re

VIEWS = Path(__file__).resolve().parents[1] / "Sources/Views"
theme = (VIEWS / "Theme.swift").read_text(encoding="utf-8")
controls = (VIEWS / "TVControls.swift").read_text(encoding="utf-8")
palette = {".white": (1, 1, 1)}
for name, r, g, b in re.findall(
    r"static let (\w+) = Color\(red: ([\d.]+), green: ([\d.]+), blue: ([\d.]+)\)", theme
):
    palette["Palette." + name] = tuple(map(float, (r, g, b)))


def luminance(name):
    def linear(c):
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4

    r, g, b = map(linear, palette[name])
    return r * 0.2126 + g * 0.7152 + b * 0.0722


def check(name, foreground, background):
    lo, hi = sorted((luminance(foreground), luminance(background)))
    contrast = (hi + 0.05) / (lo + 0.05)
    if contrast < 4.5:
        raise SystemExit(f"FAIL  {name}: {contrast:.2f}:1")
    print(f"PASS  {name}: {contrast:.2f}:1")


states = re.findall(r"(?:if (.+?) \{ )?return \(([.\w]+), ([.\w]+)\)", controls)
if {state for state, _, _ in states} != {
    "!enabled", "configuration.isPressed", "focused", "configuration.role == .destructive", "selected", ""
}:
    raise SystemExit("FAIL  Unexpected or missing TVButtonStyle states")
for state, text, fill in states:
    check(state or "unfocused", text, fill)
for name in ("secondary", "peach"):
    check(f"{name} on panel", "Palette." + name, "Palette.panel")
