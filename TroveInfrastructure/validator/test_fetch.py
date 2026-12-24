"""Public artifact fetching preserves the offline validator pins."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import hashlib
import json
from pathlib import Path
import tempfile
import subprocess
import unittest
from unittest.mock import patch

import fetch


class FetchTests(unittest.TestCase):
    def test_manifest_urls_preserve_prerelease_versions(self):
        manifest = json.loads((fetch.HERE / "manifest.json").read_bytes())
        urls = {name: url for name, _, url in fetch.artifacts(manifest)}
        self.assertEqual(
            urls["packages/hl7.fhir.uv.extensions.r4-5.3.0-ballot-tc1.tgz"],
            "https://packages.fhir.org/hl7.fhir.uv.extensions.r4/5.3.0-ballot-tc1",
        )
        self.assertEqual(len(urls), 1 + len(manifest["bootstrap"]) + len(manifest["guides"]))

    def test_released_guides_match_all_manifest_pins(self):
        manifest = json.loads((fetch.HERE / "manifest.json").read_bytes())
        release = manifest["guideRelease"]
        self.assertEqual(release["sourceRevision"], manifest["contractRevision"])
        base = f"https://github.com/{release['repository']}/releases/download/{release['tag']}"
        self.assertEqual(list(fetch.artifacts(manifest))[-len(manifest["guides"]):], [
            (f"packages/{guide['file']}", guide["sha256"],
             f"{base}/{guide['packageId']}-{release['tag']}.tgz")
            for guide in manifest["guides"]
        ])

    def test_snapshot_archives_are_verified_without_download(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            revision = "a" * 40
            source = root / "snapshot" / revision / "guide.tgz"
            source.parent.mkdir(parents=True)
            source.write_bytes(b"snapshot")
            checksum = hashlib.sha256(source.read_bytes()).hexdigest()
            manifest = {
                "contractRevision": revision, "guideSnapshot": {"packageVersion": "0.9.0"},
                "validatorSHA256": "a", "validatorVersion": "1", "bootstrap": [],
                "guides": [{"file": "guide.tgz", "sha256": checksum}],
            }
            with patch.object(fetch, "HERE", root):
                guide = list(fetch.artifacts(manifest))[-1]
                self.assertEqual(guide, ("packages/guide.tgz", checksum, source))
                with patch.object(fetch, "artifacts", return_value=[guide]), patch.object(fetch.subprocess, "run") as download:
                    fetch.fetch(manifest, root / "output")
                    download.assert_not_called()
            self.assertEqual((root / "output/packages/guide.tgz").read_bytes(), source.read_bytes())

    def test_fetch_rejects_missing_and_ambiguous_sources_before_any_transfer(self):
        for manifest in ({}, {"guideSnapshot": {}, "guideRelease": {}}):
            with self.subTest(manifest=manifest), tempfile.TemporaryDirectory() as directory, patch.object(fetch.subprocess, "run") as download:
                with self.assertRaisesRegex(ValueError, "exactly one"):
                    fetch.fetch(manifest, Path(directory))
                download.assert_not_called()
                self.assertEqual(list(Path(directory).iterdir()), [])

    def test_release_guides_use_the_tagged_package_asset(self):
        manifest = {"validatorSHA256": "a", "validatorVersion": "1", "bootstrap": [],
                    "guideRelease": {"repository": "example/guides", "tag": "0.9.0"},
                    "guides": [{"file": "guide.tgz", "packageId": "org.example.guide", "sha256": "b"}]}
        self.assertEqual(list(fetch.artifacts(manifest))[-1],
                         ("packages/guide.tgz", "b", "https://github.com/example/guides/releases/download/0.9.0/org.example.guide-0.9.0.tgz"))

    def test_only_verified_cached_bytes_are_reused(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            cached = output / "validator_cli.jar"
            cached.write_bytes(b"verified")
            checksum = hashlib.sha256(b"verified").hexdigest()
            with patch.object(fetch, "artifacts", return_value=[(cached.name, checksum, "https://example.org/tool")]), \
                    patch.object(fetch.subprocess, "run") as download:
                fetch.fetch({}, output)
                download.assert_not_called()
                cached.write_bytes(b"tampered")
                with self.assertRaisesRegex(ValueError, "Cached artifact checksum mismatch"):
                    fetch.fetch({}, output)
                download.assert_not_called()

    def test_downloaded_bytes_must_match_the_pin(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)

            def download(command, **_):
                Path(command[command.index("--output") + 1]).write_bytes(b"wrong")

            with patch.object(fetch, "artifacts", return_value=[("tool", "0" * 64, "https://example.org/tool")]), \
                    patch.object(fetch.subprocess, "run", side_effect=download):
                with self.assertRaisesRegex(ValueError, "Pinned artifact checksum mismatch"):
                    fetch.fetch({}, output)
            self.assertEqual(list(output.iterdir()), [])

    def test_failed_transfer_does_not_poison_the_next_attempt(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            checksum = hashlib.sha256(b"verified").hexdigest()

            def interrupted(command, **_):
                Path(command[command.index("--output") + 1]).write_bytes(b"partial")
                raise subprocess.CalledProcessError(7, command)

            def downloaded(command, **kwargs):
                self.assertIn("--retry-all-errors", command)
                self.assertEqual(command[command.index("--retry") + 1], "3")
                self.assertEqual(command[command.index("--retry-max-time") + 1], "600")
                self.assertEqual(kwargs["timeout"], 930)
                Path(command[command.index("--output") + 1]).write_bytes(b"verified")

            with patch.object(fetch, "artifacts", return_value=[("tool", checksum, "https://example.org/tool")]):
                with patch.object(fetch.subprocess, "run", side_effect=interrupted):
                    with self.assertRaises(subprocess.CalledProcessError):
                        fetch.fetch({}, output)
                self.assertEqual(list(output.iterdir()), [])
                with patch.object(fetch.subprocess, "run", side_effect=downloaded):
                    fetch.fetch({}, output)
                self.assertEqual((output / "tool").read_bytes(), b"verified")
                self.assertEqual(list(output.iterdir()), [output / "tool"])


if __name__ == "__main__":
    unittest.main()
