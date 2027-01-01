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
import signal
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
            for name, script in (("bash", '{ echo "run $1"; env | grep -E "^(PROVIDER_|KC_DB|TROVE_(SERVER|KEYCLOAK)_PID=)" | sort || true; } >> "$LOG"'),
                                 ("python3", "exit 0")):
                (fakes / name).write_text(f"#!/bin/bash\n{script}\n")
                (fakes / name).chmod(0o755)
            subprocess.run(["/bin/bash", str(ROOT / "TroveiOS/scripts/store-screenshot-stack.sh"), command, directory], check=True,
                           capture_output=True, env={"PATH": f"{fakes}:{os.environ['PATH']}", "LOG": str(root / "log"), **environment})
            return (root / "log").read_text().splitlines()

    def test_the_stack_ignores_the_provider_and_database_settings_of_the_caller(self) -> None:
        calls = self.run_stack("start", {"PROVIDER_CONFIGURATION_FILE": "/providers.json", "PROVIDER_SECRETS_FILE": "/secrets.json",
                                         "KC_DB": "postgres", "KC_DB_URL": "jdbc:postgresql://localhost/keycloak", "KC_DB_PASSWORD": "secret"})
        self.assertEqual(calls, ["run TroveiOS/scripts/start-ui-test-stack.sh", *["run TroveiOS/scripts/seed-ui-test.sh"] * 4])

    def test_cleanup_stops_only_the_processes_of_this_stack(self) -> None:
        inherited = {"TROVE_SERVER_PID": "1", "TROVE_KEYCLOAK_PID": "2"}
        stop = "run TroveiOS/scripts/stop-ui-test-stack.sh"
        for owned, expected in (("TROVE_KEYCLOAK_PID=4242\n", ["TROVE_KEYCLOAK_PID=4242"]), ("TROVE_SERVER_PID=4243\n", ["TROVE_SERVER_PID=4243"]),
                                ("", [])):
            with self.subTest(owned=owned):
                self.assertEqual(self.run_stack("stop", inherited, owned=owned), [stop, *expected])

    def test_a_prepared_server_starts_without_deployment_files(self) -> None:
        """Runs the stack script with fakes for Keycloak, the server and the network, and records how both start."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fakes, keycloak = root / "bin", root / "keycloak"
            (keycloak / "bin").mkdir(parents=True)
            fakes.mkdir()
            for path, script in ((keycloak / "bin/kc.sh", 'echo "$@" > "$LOG.keycloak"; exec sleep 60'),
                                 (root / "server", '{ pwd -P; ls -A; } > "$LOG.server"; exec sleep 60'),
                                 (fakes / "python3", "exit 0"),
                                 (fakes / "curl", 'for argument; do [ "${previous:-}" != --output ] || echo \'id="username"\' > "$argument"; previous=$argument; done')):
                path.write_text(f"#!/bin/bash\n{script}\n")
                path.chmod(0o755)
            environment = root / "environment"
            result = subprocess.run(["bash", str(ROOT / "TroveiOS/scripts/start-ui-test-stack.sh")], cwd=ROOT, capture_output=True, text=True,
                                    timeout=60, env={"PATH": f"{fakes}:{os.environ['PATH']}", "LOG": str(root / "log"), "GITHUB_ENV": str(environment),
                                                     "KEYCLOAK_HOME": str(keycloak), "RUNNER_TEMP": directory, "TROVE_UI_TEST_SERVER_BINARY": str(root / "server")})
            try:
                self.assertEqual(result.returncode, 0, result.stderr)
                for _ in range(50):
                    if (root / "log.server").exists() and (root / "log.keycloak").exists():
                        break
                    time.sleep(0.1)
                self.assertIn("--db=dev-file", (root / "log.keycloak").read_text().split())
                # Vapor reads .env files from the working directory, so the server starts in an empty one.
                self.assertEqual((root / "log.server").read_text().splitlines(), [str((root / "trove-ui-test-stack/server").resolve())])
            finally:
                for line in environment.read_text().splitlines() if environment.exists() else []:
                    try:
                        os.kill(int(line.split("=", 1)[1]), signal.SIGKILL)
                    except ProcessLookupError:
                        pass


if __name__ == "__main__":
    unittest.main()
