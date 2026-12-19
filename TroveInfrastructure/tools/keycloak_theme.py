# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Write the colors of the Keycloak theme's emails from the dashboard's color tokens.

The dashboard defines its colors in TroveWeb/src/styles/color.css: a primitive ramp, semantic
tokens for the light appearance and the overrides of the dark appearance. Email clients do not all
support oklch() or custom properties, so this script resolves the tokens and writes the email
theme's palette.ftl in hexadecimal. TroveWeb/scripts/keycloak-theme.ts writes the stylesheet of the
sign-in pages. Run this script after changing color.css; tests/test_keycloak_theme.py fails while
palette.ftl differs from its output.
"""

import math
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
COLORS = ROOT.parent / "TroveWeb/src/styles/color.css"
THEME = ROOT / "infrastructure/base/keycloak/theme"
PALETTE = THEME / "email/html/palette.ftl"

# Tailwind CSS 4 defaults that color.css references without defining them.
TAILWIND_COLORS = {
    "red-400": "oklch(70.4% 0.191 22.216)",
    "red-600": "oklch(57.7% 0.245 27.325)",
    "red-700": "oklch(50.5% 0.213 27.518)",
    "yellow-500": "oklch(79.5% 0.184 86.047)",
    "green-500": "oklch(72.3% 0.219 149.579)",
    "blue-500": "oklch(62.3% 0.214 259.815)",
}
HEADER = "This file is written by TroveInfrastructure/tools/keycloak_theme.py from TroveWeb/src/styles/color.css. Do not edit it."
LICENSE = ("SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)",
           "SPDX-License-Identifier: MIT")


def blocks(text):
    """Return the declarations of each top-level block of color.css by selector, without comments."""
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    result = []
    for selector, body in re.findall(r"([^{}]+)\{([^{}]*)\}", text):
        declarations = dict(re.findall(r"--([\w-]+)\s*:\s*([^;]+);", body))
        result.append((" ".join(selector.split()), declarations))
    return result


def appearances(text=None):
    """Return the resolved light and dark values of every color token of color.css."""
    light, dark = {f"color-{name}": value for name, value in TAILWIND_COLORS.items()}, {}
    for selector, declarations in blocks(COLORS.read_text() if text is None else text):
        target = dark if "dark" in selector else light
        target.update(declarations)
    if not dark:
        raise ValueError("color.css defines no dark appearance")

    def resolve(tokens, name, seen=()):
        if name in seen:
            raise ValueError(f"The token {name} refers to itself")
        if name not in tokens:
            raise ValueError(f"color.css refers to {name}, which neither it nor Tailwind's palette here defines")
        value = tokens[name].strip()
        match = re.fullmatch(r"var\(--([\w-]+)\)", value)
        return resolve(tokens, match.group(1), (*seen, name)) if match else value

    combined = {**light, **dark}
    return {name: resolve(light, name) for name in light}, {name: resolve(combined, name) for name in combined}


def oklch(value):
    """Return the lightness, chroma, hue and alpha of an oklch() color."""
    match = re.fullmatch(r"oklch\(\s*([\d.]+)%\s+([\d.]+)\s+([\d.]+)\s*(?:/\s*([\d.]+)%)?\s*\)", value)
    if not match:
        raise ValueError(f"Not an oklch color: {value}")
    lightness, chroma, hue, alpha = match.groups()
    return float(lightness) / 100, float(chroma), float(hue), 1.0 if alpha is None else float(alpha) / 100


def linear_srgb(value):
    """Convert an oklch() color to linear sRGB components, clipped to the gamut, and its alpha."""
    lightness, chroma, hue, alpha = oklch(value)
    a, b = chroma * math.cos(math.radians(hue)), chroma * math.sin(math.radians(hue))
    l, m, s = (component ** 3 for component in (lightness + 0.3963377774 * a + 0.2158037573 * b,
                                                 lightness - 0.1055613458 * a - 0.0638541728 * b,
                                                 lightness - 0.0894841775 * a - 1.2914855480 * b))
    rgb = (4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
           -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
           -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    return tuple(min(1.0, max(0.0, component)) for component in rgb), alpha


def encode(component):
    return 12.92 * component if component <= 0.0031308 else 1.055 * component ** (1 / 2.4) - 0.055


def decode(component):
    return component / 12.92 if component <= 0.04045 else ((component + 0.055) / 1.055) ** 2.4


def composite(value, background):
    """Return the linear sRGB color of a token over an opaque background token, blended like browsers do in sRGB."""
    rgb, alpha = linear_srgb(value)
    base, _ = linear_srgb(background)
    return tuple(decode(alpha * encode(component) + (1 - alpha) * encode(under)) for component, under in zip(rgb, base))


def hex_color(rgb):
    return "#" + "".join(f"{round(encode(component) * 255):02x}" for component in rgb)


def contrast(first, second):
    """Return the WCAG contrast ratio of two linear sRGB colors."""
    def luminance(rgb):
        return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
    lighter, darker = sorted((luminance(first), luminance(second)), reverse=True)
    return (lighter + 0.05) / (darker + 0.05)


def email_palette(appearance):
    """Hexadecimal colors for email clients, which do not all support oklch() or custom properties."""
    page = appearance["color-bg"]
    colors = {"background": page, "text": appearance["color-text"], "textSecondary": appearance["color-text-secondary"],
              "textTertiary": appearance["color-text-tertiary"],
              "brand": appearance["color-brand-500"], "brandText": appearance["color-brand-50"],
              # The dashboard's primary button (bg-primary) and link button (text-primary) use the brand fill.
              "button": appearance["color-fill-brand"], "buttonText": appearance["color-text-brand-on-fill"],
              "link": appearance["color-fill-brand"]}
    return {name: hex_color(composite(value, page)) for name, value in colors.items()}


def palette_ftl(light, dark):
    def mapping(colors):
        return "{" + ", ".join(f'"{name}": "{value}"' for name, value in colors.items()) + "}"
    lines = ["<#--", HEADER, *LICENSE, "-->", f"<#assign light = {mapping(email_palette(light))}>",
             f"<#assign dark = {mapping(email_palette(dark))}>", ""]
    return "\n".join(lines)


def outputs():
    light, dark = appearances()
    return {PALETTE: palette_ftl(light, dark)}


def main():
    for path, text in outputs().items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        print(f"Wrote {path.relative_to(ROOT.parent)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
