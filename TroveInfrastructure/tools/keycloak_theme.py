# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Write the design tokens of the Keycloak theme from the dashboard's color tokens.

The dashboard defines its colors in TroveWeb/src/styles/color.css: a primitive ramp, semantic
tokens for the light appearance and the overrides of the dark appearance. This script resolves
them and writes the login theme's tokens.css and the email theme's palette.ftl. The component
styles in the login theme's trove.css use only these tokens.

Keycloak serves theme resources under a path that changes only with its own version, with a
cache lifetime of 30 days, so the script also writes a hash of the stylesheets to the login
theme's stylesVersion, which template.ftl appends to their addresses. Run it after changing
color.css or trove.css; tests/test_keycloak_theme.py fails while the written files differ from
its output.
"""

import hashlib
import math
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
COLORS = ROOT.parent / "TroveWeb/src/styles/color.css"
THEME = ROOT / "infrastructure/base/keycloak/theme"
TOKENS = THEME / "login/resources/css/tokens.css"
PALETTE = THEME / "email/html/palette.ftl"
STYLES = THEME / "login/resources/css/trove.css"
PROPERTIES = THEME / "login/theme.properties"

# Tailwind CSS 4 defaults that the dashboard uses without redefining them: the hues that color.css
# references from Tailwind's palette, and the type, radius and shadow scale of its components.
TAILWIND_COLORS = {
    "red-400": "oklch(70.4% 0.191 22.216)",
    "red-600": "oklch(57.7% 0.245 27.325)",
    "red-700": "oklch(50.5% 0.213 27.518)",
    "yellow-500": "oklch(79.5% 0.184 86.047)",
    "green-500": "oklch(72.3% 0.219 149.579)",
    "blue-500": "oklch(62.3% 0.214 259.815)",
}
TAILWIND_SCALE = {
    "font-sans": "ui-sans-serif, system-ui, sans-serif, \"Apple Color Emoji\", \"Segoe UI Emoji\", \"Segoe UI Symbol\", "
                 "\"Noto Color Emoji\"",
    "font-serif": "ui-serif, Georgia, Cambria, \"Times New Roman\", Times, serif",
    "text-xs": "0.75rem",
    "text-xs--line-height": "calc(1 / 0.75)",
    "text-sm": "0.875rem",
    "text-sm--line-height": "calc(1.25 / 0.875)",
    "text-base": "1rem",
    "text-base--line-height": "1.5",
    "text-xl": "1.25rem",
    "text-xl--line-height": "1.375",
    "text-2xl": "1.5rem",
    "font-weight-medium": "500",
    "font-weight-semibold": "600",
    "radius-sm": "0.25rem",
    "radius-md": "0.375rem",
    "radius-xl": "0.75rem",
    "shadow": "0 1px 3px 0 rgb(0 0 0 / 0.1), 0 1px 2px -1px rgb(0 0 0 / 0.1)",
    "inset-shadow-sm": "inset 0 2px 4px rgb(0 0 0 / 0.05)",
    "text-shadow-xs": "0 1px 1px rgb(0 0 0 / 0.2)",
}
# The semantic tokens that the theme uses. The dashboard's Grove aliases map primary to fill-brand,
# ring to border-focus and input to border.
SEMANTIC = ("bg", "bg-secondary", "bg-secondary-hover", "layer", "fill-brand", "fill-critical", "fill-info", "fill-success", "fill-warning",
            "border", "border-secondary", "border-focus", "text", "text-secondary", "text-tertiary", "text-critical",
            "text-brand-on-fill", "brand-50", "brand-500")
# Tokens of the theme in the light and the dark appearance, from the brand ramp. Text on the
# dashboard's primary fill, brand-500, and brand-500 text on the background stay below the WCAG AA
# contrast of 4.5:1, and its brand-500 focus ring below 3:1 in light, so buttons, links and the
# focus ring use darker or lighter steps of the same ramp.
DERIVED = {
    "link": ("brand-800", "brand-400"),
    "button": ("brand-700", "brand-700"),
    "button-hover": ("brand-800", "brand-800"),
    "focus": ("brand-700", "brand-400"),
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
    light, dark = ({name: resolve(light, name) for name in light}, {name: resolve(combined, name) for name in combined})
    for name, (light_step, dark_step) in DERIVED.items():
        light[f"color-{name}"], dark[f"color-{name}"] = light[f"color-{light_step}"], dark[f"color-{dark_step}"]
    return light, dark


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


def tokens_css(light, dark):
    names = [f"color-{name}" for name in (*SEMANTIC, *DERIVED)]
    changed = [name for name in names if dark[name] != light[name]]
    lines = ["/*", "", HEADER, "", *LICENSE, "", "*/", "", ":root {", "  color-scheme: light dark;"]
    lines += [f"  --{name}: {value};" for name, value in TAILWIND_SCALE.items()]
    lines += [f"  --{name}: {light[name]};" for name in names]
    lines += ["}", "", "/* The dark appearance applies on screens only, so pages print in the light palette. */",
              "@media screen and (prefers-color-scheme: dark) {", "  :root {"]
    lines += [f"    --{name}: {dark[name]};" for name in changed]
    lines += ["  }", "}", "", "@media print {", "  :root {", "    color-scheme: light;", "  }", "}", ""]
    return "\n".join(lines)


def email_palette(appearance):
    """Hexadecimal colors for email clients, which do not all support oklch() or custom properties."""
    page = appearance["color-bg"]
    colors = {"background": page, "text": appearance["color-text"], "textSecondary": appearance["color-text-secondary"],
              "textTertiary": appearance["color-text-tertiary"],
              "brand": appearance["color-brand-500"], "brandText": appearance["color-brand-50"],
              "button": appearance["color-button"], "buttonText": appearance["color-text-brand-on-fill"],
              "link": appearance["color-link"]}
    return {name: hex_color(composite(value, page)) for name, value in colors.items()}


def palette_ftl(light, dark):
    def mapping(colors):
        return "{" + ", ".join(f'"{name}": "{value}"' for name, value in colors.items()) + "}"
    lines = ["<#--", HEADER, *LICENSE, "-->", f"<#assign light = {mapping(email_palette(light))}>",
             f"<#assign dark = {mapping(email_palette(dark))}>", ""]
    return "\n".join(lines)


def theme_properties(tokens):
    """The login theme's properties with the hash of both stylesheets as stylesVersion."""
    version = hashlib.sha256(tokens.encode() + STYLES.read_bytes()).hexdigest()[:12]
    text, count = re.subn(r"^stylesVersion=.*$", f"stylesVersion={version}", PROPERTIES.read_text(), flags=re.MULTILINE)
    if count != 1:
        raise ValueError(f"{PROPERTIES.name} needs one stylesVersion line")
    return text


def outputs():
    light, dark = appearances()
    tokens = tokens_css(light, dark)
    return {TOKENS: tokens, PALETTE: palette_ftl(light, dark), PROPERTIES: theme_properties(tokens)}


def main():
    for path, text in outputs().items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        print(f"Wrote {path.relative_to(ROOT.parent)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
