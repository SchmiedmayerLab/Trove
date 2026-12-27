#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Require the complete set of App Store screenshots in the sizes that Apple accepts."""

import io
from pathlib import Path
import unittest

from PIL import Image


SCREENSHOTS = Path(__file__).resolve().parents[2] / "TroveiOS/fastlane/screenshots"
NAMES = ("01-Studies", "02-Study", "03-Consent", "04-Health-Data")
SIZES = {
    "iPhone 18 Pro Max": (1320, 2868),
    "iPad Pro 13-inch (M5)": (2752, 2064),
    "iPhone Duo Outer": (1398, 2034),
    "iPhone Duo Inner": (2853, 2007),
}


def decode(source: object) -> tuple[str, str, tuple[int, int]]:
    """Format, color mode and size of an image whose pixels can all be decoded."""
    with Image.open(source) as image:
        image.load()
        return image.format, image.mode, image.size


class StoreScreenshotTests(unittest.TestCase):
    def test_the_set_is_complete_and_has_the_required_format_and_sizes(self) -> None:
        expected = {f"en-US/{display}-{name}.jpg": size for display, size in SIZES.items() for name in NAMES}
        files = {path.relative_to(SCREENSHOTS).as_posix() for path in SCREENSHOTS.rglob("*") if path.is_file() and path.name != ".DS_Store"}
        self.assertEqual(files, set(expected))
        for name, size in expected.items():
            with self.subTest(name=name):
                self.assertEqual(decode(SCREENSHOTS / name), ("JPEG", "RGB", size))

    def test_a_truncated_image_is_refused(self) -> None:
        size = SIZES["iPhone 18 Pro Max"]
        buffer = io.BytesIO()
        Image.new("RGB", size).save(buffer, "JPEG")
        self.assertEqual(decode(io.BytesIO(buffer.getvalue())), ("JPEG", "RGB", size))
        header = buffer.getvalue().index(b"\xff\xda")
        for length in (header, len(buffer.getvalue()) // 2):
            with self.subTest(length=length), self.assertRaises(OSError):
                decode(io.BytesIO(buffer.getvalue()[:length]))


if __name__ == "__main__":
    unittest.main()
