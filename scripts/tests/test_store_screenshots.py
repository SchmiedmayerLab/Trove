#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Require the complete set of App Store screenshots in the sizes that Apple accepts, and a stack that only shows synthetic data."""

import io
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import unittest

from PIL import Image


ROOT = Path(__file__).resolve().parents[2]
SCREENSHOTS = ROOT / "TroveiOS/fastlane/screenshots"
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


class StoreScreenshotStackTests(unittest.TestCase):
    def run_stack(self, command: str, environment: dict[str, str], owned: str | None = None) -> list[str]:
        """Runs the launcher with the scripts it starts replaced, and returns what each of them received."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "keycloak").mkdir()
            (root / "tools").write_text(f"export KEYCLOAK_HOME={root / 'keycloak'}\n")
            if owned is not None:
                (root / "environment").write_text(owned)
            fakes = root / "bin"
            fakes.mkdir()
            for name, script in (("bash", '{ echo "run $1"; env | grep -E "^(PROVIDER_|KC_|TROVE_(SERVER|KEYCLOAK)_PID=)" | sort || true; } >> "$LOG"'),
                                 ("python3", "exit 0")):
                (fakes / name).write_text(f"#!/bin/bash\n{script}\n")
                (fakes / name).chmod(0o755)
            subprocess.run(["/bin/bash", str(ROOT / "TroveiOS/scripts/store-screenshot-stack.sh"), command, directory], check=True,
                           capture_output=True, env={"PATH": f"{fakes}:{os.environ['PATH']}", "LOG": str(root / "log"), **environment})
            return (root / "log").read_text().splitlines()

    def test_the_stack_ignores_the_provider_and_database_settings_of_the_caller(self) -> None:
        calls = self.run_stack("start", {"PROVIDER_CONFIGURATION_FILE": "/providers.json", "PROVIDER_SECRETS_FILE": "/secrets.json",
                                         "KC_DB": "postgres", "KC_DB_URL": "jdbc:postgresql://localhost/keycloak", "KC_HOSTNAME": "id.example.org"})
        self.assertEqual(calls, ["run TroveiOS/scripts/start-ui-test-stack.sh", *["run TroveiOS/scripts/seed-ui-test.sh"] * 4])

    def test_cleanup_stops_only_the_processes_of_this_stack(self) -> None:
        inherited = {"TROVE_SERVER_PID": "1", "TROVE_KEYCLOAK_PID": "2"}
        stop = "run TroveiOS/scripts/stop-ui-test-stack.sh"
        for owned, expected in (("TROVE_KEYCLOAK_PID=4242\n", ["TROVE_KEYCLOAK_PID=4242"]), ("TROVE_SERVER_PID=4243\n", ["TROVE_SERVER_PID=4243"]),
                                ("", [])):
            with self.subTest(owned=owned):
                self.assertEqual(self.run_stack("stop", inherited, owned=owned), [stop, *expected])

    def test_a_walk_starts_a_clean_keycloak_and_the_prepared_server_in_an_empty_directory(self) -> None:
        """Runs prepare, start and stop of the launcher and the real stack scripts, with fakes for Keycloak, the server and the network."""
        version = re.search(r"^ *KEYCLOAK_VERSION: (.+)$", (ROOT / ".github/workflows/build-and-test.yml").read_text(), re.MULTILINE)
        assert version is not None
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            work, fakes, release, developer = root / "work", root / "bin", root / "release", root / "developer"
            for folder in (work, fakes, release / f"keycloak-{version.group(1)}/bin", developer / "bin", developer / "conf", root / "products"):
                folder.mkdir(parents=True)
            # Keycloak records where it runs, its arguments and its settings. The server records its directory and contents.
            keycloak = 'echo "$(cd "$(dirname "$0")/.." && pwd -P) $*" > "$LOG.keycloak"; env | grep "^KC_" | sort >> "$LOG.keycloak"; exec sleep 60'
            for path, script in ((release / f"keycloak-{version.group(1)}/bin/kc.sh", keycloak),
                                 (developer / "bin/kc.sh", 'echo developer > "$LOG.keycloak"; exec sleep 60'),
                                 (root / "products/TroveServer", '{ pwd -P; ls -A; } > "$LOG.server"; exec sleep 60'),
                                 # prepare builds the server and hands its path to start; `swift run` would start it in TroveServer.
                                 (fakes / "swift", f'case "$*" in *--show-bin-path*) echo {root / "products"} ;; run*) echo swift > "$LOG.server"; exit 1 ;; esac'),
                                 (fakes / "python3", "exit 0"),
                                 (fakes / "bash", 'case "$1" in *seed-ui-test.sh) exit 0 ;; esac; exec /bin/bash "$@"'),
                                 (fakes / "shasum", 'case "$*" in *--check*) exit 0 ;; esac; exec /usr/bin/shasum "$@"'),
                                 (fakes / "curl", """for argument; do
                                      case "${previous:-}" in --output) output=$argument ;; esac; previous=$argument
                                  done
                                  case "$*" in
                                      *keycloak/releases/download*) cp "$RELEASE" "$output" ;;
                                      *--output*) echo 'id="username"' > "$output" ;;
                                  esac""")):
                path.write_text(f"#!/bin/bash\n{script}\n")
                path.chmod(0o755)
            (developer / "conf/keycloak.conf").write_text("db-url=jdbc:h2:file:/tmp/developer/keycloakdb\n")
            subprocess.run(["tar", "--create", "--gzip", "--file", str(root / "release.tar.gz"), "--directory", str(release), "."], check=True)
            environment = {"PATH": f"{fakes}:{os.environ['PATH']}", "LOG": str(root / "log"), "RELEASE": str(root / "release.tar.gz"),
                           "KEYCLOAK_HOME": str(developer), "KC_DB_URL": "jdbc:h2:file:/tmp/developer/keycloakdb", "JAVA_HOME": "/java"}
            launcher = ["/bin/bash", str(ROOT / "TroveiOS/scripts/store-screenshot-stack.sh")]
            try:
                for command in ("prepare", "start"):
                    result = subprocess.run([*launcher, command, str(work)], capture_output=True, text=True, timeout=60, env=environment)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                for _ in range(50):
                    if (root / "log.server").exists() and (root / "log.keycloak").exists():
                        break
                    time.sleep(0.1)
                installation = (work / f"keycloak-{version.group(1)}").resolve()
                self.assertEqual((root / "log.keycloak").read_text().splitlines()[0].split(" ")[0], str(installation))
                self.assertIn("--db=dev-file", (root / "log.keycloak").read_text().split())
                self.assertEqual([line for line in (root / "log.keycloak").read_text().splitlines()[1:] if not line.startswith("KC_BOOTSTRAP_")], [])
                # Vapor reads .env files from the working directory, so the server starts in an empty one.
                self.assertEqual((root / "log.server").read_text().splitlines(), [str((work / "trove-ui-test-stack/server").resolve())])
            finally:
                # The stack stops the processes that it recorded, which are the fakes above.
                subprocess.run([*launcher, "stop", str(work)], capture_output=True, timeout=120, env=environment)


if __name__ == "__main__":
    unittest.main()
