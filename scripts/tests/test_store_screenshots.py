#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Require the complete set of App Store screenshots in the sizes that Apple accepts."""

from pathlib import Path
import struct
import unittest


SCREENSHOTS = Path(__file__).resolve().parents[2] / "TroveiOS/fastlane/screenshots"
NAMES = ("01-Studies", "02-Study", "03-Consent", "04-Health-Data")
SIZES = {
    "iPhone 18 Pro Max": (1320, 2868),
    "iPad Pro 13-inch (M5)": (2752, 2064),
    "iPhone Duo Outer": (1398, 2034),
    "iPhone Duo Inner": (2853, 2007),
}


def jpeg_format(data: bytes) -> tuple[int, int, int]:
    """Width, height and color components from the frame header. JPEG has no alpha channel."""
    if data[:2] != b"\xff\xd8":
        raise ValueError("Not a JPEG image")
    offset = 2
    while offset + 10 <= len(data) and data[offset] == 0xFF:
        marker, length = data[offset + 1], struct.unpack(">H", data[offset + 2:offset + 4])[0]
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            height, width, components = struct.unpack(">HHB", data[offset + 5:offset + 10])
            return width, height, components
        offset += 2 + length
    raise ValueError("The JPEG image has no frame header")


class StoreScreenshotTests(unittest.TestCase):
    def test_the_set_is_complete_and_has_the_required_sizes(self) -> None:
        expected = {f"en-US/{display}-{name}.jpg": size for display, size in SIZES.items() for name in NAMES}
        files = {path.relative_to(SCREENSHOTS).as_posix() for path in SCREENSHOTS.rglob("*") if path.is_file() and path.name != ".DS_Store"}
        self.assertEqual(files, set(expected))
        for name, size in expected.items():
            with self.subTest(name=name):
                # Three components are an RGB image.
                self.assertEqual(jpeg_format((SCREENSHOTS / name).read_bytes()), (*size, 3))

    def test_other_formats_are_refused(self) -> None:
        for data in (b"", b"\x89PNG\r\n\x1a\n" + b"\0" * 32, b"\xff\xd8\xff\xd9"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                jpeg_format(data)


if __name__ == "__main__":
    unittest.main()
