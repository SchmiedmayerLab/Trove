# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import importlib.util
from pathlib import Path
import re
import unittest


SPEC = importlib.util.spec_from_file_location("keycloak_theme", Path(__file__).resolve().parents[1] / "keycloak_theme.py")
keycloak_theme = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(keycloak_theme)
ROOT = Path(__file__).resolve().parents[2]
THEME = ROOT / "infrastructure/base/keycloak/theme"


class KeycloakThemeTests(unittest.TestCase):
    def test_the_written_tokens_match_the_dashboard_colors(self):
        for path, text in keycloak_theme.outputs().items():
            with self.subTest(path=path.name):
                self.assertEqual(path.read_text(), text, "Run python3 TroveInfrastructure/tools/keycloak_theme.py")

    def test_the_tokens_follow_each_appearance_of_color_css(self):
        light, dark = keycloak_theme.appearances()
        # The dark block of color.css changes the neutral ramp and keeps the brand.
        self.assertEqual(light["color-bg"], "oklch(98.5% 0 0)")
        self.assertEqual(dark["color-bg"], "oklch(14.08% 0 285.86)")
        self.assertEqual(light["color-fill-brand"], dark["color-fill-brand"])
        tokens = (THEME / "login/resources/css/tokens.css").read_text()
        self.assertIn(f"--color-bg: {light['color-bg']};", tokens)
        self.assertIn(f"    --color-bg: {dark['color-bg']};", tokens)
        # Printing uses the light palette: the dark values apply to screens only.
        self.assertIn("@media screen and (prefers-color-scheme: dark)", tokens)
        self.assertNotRegex(tokens, r"@media \(prefers-color-scheme: dark\)")

    def test_an_unknown_reference_or_a_missing_dark_appearance_is_refused(self):
        dark = ':root:has([data-grove-color-scheme="dark"]) { --color-bg: var(--color-zinc-950); }'
        with self.assertRaisesRegex(ValueError, "color-missing"):
            keycloak_theme.appearances("@theme { --color-text: var(--color-missing); }" + dark)
        with self.assertRaisesRegex(ValueError, "no dark appearance"):
            keycloak_theme.appearances("@theme { --color-text: oklch(50% 0 0); }")

    def test_buttons_links_and_focus_use_the_dashboard_colors(self):
        # By the owner's decision, the primary button, links and the focus ring follow the dashboard's Grove components
        # exactly, although white on brand-500 stays below 4.5:1 and the light focus ring below 3:1.
        for appearance in keycloak_theme.appearances():
            self.assertEqual(appearance["color-button"], appearance["color-fill-brand"])
            self.assertEqual(appearance["color-link"], appearance["color-fill-brand"])
            self.assertEqual(appearance["color-focus"], appearance["color-border-focus"])
            self.assertEqual(appearance["color-button-hover"], appearance["color-fill-brand"][:-1] + " / 80%)")

    def test_text_keeps_wcag_aa_contrast_in_both_appearances(self):
        pairs = (("text", "bg"), ("text-secondary", "bg"), ("text-tertiary", "bg"), ("text-critical", "bg"))
        for name, appearance in zip(("light", "dark"), keycloak_theme.appearances()):
            for foreground, background in pairs:
                with self.subTest(appearance=name, foreground=foreground, background=background):
                    ratio = keycloak_theme.contrast(
                        keycloak_theme.composite(appearance[f"color-{foreground}"], appearance["color-bg"]),
                        keycloak_theme.composite(appearance[f"color-{background}"], appearance["color-bg"]))
                    self.assertGreaterEqual(ratio, 4.5)
            # Field borders in an error state need 3:1 against the background.
            with self.subTest(appearance=name, invalid=True):
                self.assertGreaterEqual(keycloak_theme.contrast(
                    keycloak_theme.composite(appearance["color-text-critical"], appearance["color-bg"]),
                    keycloak_theme.composite(appearance["color-bg"], appearance["color-bg"])), 3)

    def test_email_colors_are_hexadecimal_and_keep_contrast(self):
        for appearance in keycloak_theme.appearances():
            palette = keycloak_theme.email_palette(appearance)
            self.assertTrue(all(re.fullmatch(r"#[0-9a-f]{6}", value) for value in palette.values()), palette)

            def ratio(first, second):
                return keycloak_theme.contrast(*(tuple(keycloak_theme.decode(int(palette[name][index:index + 2], 16) / 255)
                                                       for index in (1, 3, 5)) for name in (first, second)))
            for foreground, background in (("text", "background"), ("textSecondary", "background"),
                                           ("textTertiary", "background")):
                with self.subTest(foreground=foreground):
                    self.assertGreaterEqual(ratio(foreground, background), 4.5)

    def test_hexadecimal_conversion(self):
        self.assertEqual(keycloak_theme.hex_color(keycloak_theme.linear_srgb("oklch(100% 0 0)")[0]), "#ffffff")
        self.assertEqual(keycloak_theme.hex_color(keycloak_theme.linear_srgb("oklch(0% 0 0)")[0]), "#000000")
        # A translucent border over the background blends in encoded sRGB like a browser does: 90% of 255.
        self.assertIn(keycloak_theme.hex_color(keycloak_theme.composite("oklch(0% 0 0 / 10%)", "oklch(100% 0 0)")),
                      ("#e5e5e5", "#e6e6e6"))

    def test_the_theme_extends_the_base_theme_and_uses_the_dashboard_icon(self):
        for kind in ("login", "email"):
            properties = (THEME / kind / "theme.properties").read_text()
            self.assertIn("\nparent=base\n", properties)
        self.assertIn("\nstyles=css/tokens.css css/trove.css\n", (THEME / "login/theme.properties").read_text())
        self.assertEqual((THEME / "login/resources/img/favicon.svg").read_bytes(),
                         (ROOT.parent / "TroveWeb/public/favicon.svg").read_bytes())

    def test_component_styles_use_only_the_tokens(self):
        styles = (THEME / "login/resources/css/trove.css").read_text()
        tokens = set(re.findall(r"^\s*--([\w-]+):", (THEME / "login/resources/css/tokens.css").read_text(), re.MULTILINE))
        used = set(re.findall(r"var\(--([\w-]+)", styles)) - set(re.findall(r"^\s*--([\w-]+):", styles, re.MULTILINE))
        self.assertLessEqual(used, tokens)
        # Colors come from the tokens: no literal color values outside the icon masks.
        without_icons = re.sub(r'url\("data:image/svg\+xml,[^"]*"\)', "", styles)
        self.assertNotRegex(without_icons, r"#[0-9a-fA-F]{3,8}\b|\b(?:rgb|hsl|oklch)a?\(")

    def test_texts_are_plain_properties_without_dashes_or_arrows(self):
        for path in THEME.rglob("messages_*.properties"):
            with self.subTest(path=path.relative_to(THEME)):
                text = path.read_text(encoding="utf-8")
                self.assertTrue(text.isascii())
                entries = dict(line.split("=", 1) for line in text.splitlines() if line and not line.startswith("#"))
                self.assertTrue(entries)
                for key, value in entries.items():
                    self.assertNotRegex(value, "\u2014|\u00ab|\u00bb|--", key)
                    # MessageFormat reads a single quote as the start of a quoted part.
                    self.assertNotRegex(value, r"(?<!')'(?!')", key)


if __name__ == "__main__":
    unittest.main()
