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
    def test_the_email_palette_matches_the_dashboard_colors(self):
        for path, text in keycloak_theme.outputs().items():
            with self.subTest(path=path.name):
                self.assertEqual(path.read_text(), text, "Run python3 TroveInfrastructure/tools/keycloak_theme.py")

    def test_an_unknown_reference_or_a_missing_dark_appearance_is_refused(self):
        dark = ':root:has([data-grove-color-scheme="dark"]) { --color-bg: var(--color-zinc-950); }'
        with self.assertRaisesRegex(ValueError, "color-missing"):
            keycloak_theme.appearances("@theme { --color-text: var(--color-missing); }" + dark)
        with self.assertRaisesRegex(ValueError, "no dark appearance"):
            keycloak_theme.appearances("@theme { --color-text: oklch(50% 0 0); }")

    def test_text_keeps_wcag_aa_contrast_in_both_appearances(self):
        pairs = (("text", "bg"), ("text-secondary", "bg"), ("text-tertiary", "bg"))
        for name, appearance in zip(("light", "dark"), keycloak_theme.appearances()):
            for foreground, background in pairs:
                with self.subTest(appearance=name, foreground=foreground, background=background):
                    ratio = keycloak_theme.contrast(
                        keycloak_theme.composite(appearance[f"color-{foreground}"], appearance["color-bg"]),
                        keycloak_theme.composite(appearance[f"color-{background}"], appearance["color-bg"]))
                    self.assertGreaterEqual(ratio, 4.5)
            # The border of a field in an error state needs 3:1 against the background. Grove's error text uses the same
            # critical fill, as in the dashboard by the owner's decision, although as 12px text it stays below 4.5:1 in
            # the dark appearance.
            with self.subTest(appearance=name, invalid=True):
                self.assertGreaterEqual(keycloak_theme.contrast(
                    keycloak_theme.composite(appearance["color-fill-critical"], appearance["color-bg"]),
                    keycloak_theme.composite(appearance["color-bg"], appearance["color-bg"])), 3)

    def test_email_colors_are_hexadecimal_and_follow_the_dashboard(self):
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
            # By the owner's decision the button and links follow the dashboard's brand fill, as on the sign-in pages.
            brand = keycloak_theme.hex_color(keycloak_theme.composite(appearance["color-fill-brand"], appearance["color-bg"]))
            self.assertEqual((palette["button"], palette["link"]), (brand, brand))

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
        self.assertEqual((THEME / "login/resources/img/favicon.svg").read_bytes(),
                         (ROOT.parent / "TroveWeb/public/favicon.svg").read_bytes())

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
