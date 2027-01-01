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


def executable(path: Path, script: str) -> None:
    path.write_text(f"#!/bin/bash\n{script}\n")
    path.chmod(0o755)


class StoreScreenshotStackTests(unittest.TestCase):
    launcher = ["/bin/bash", str(ROOT / "TroveiOS/scripts/store-screenshot-stack.sh")]
    # Settings of a developer's shell that must not reach the synthetic stack.
    inherited = {"PROVIDER_CONFIGURATION_FILE": "/providers.json", "PROVIDER_SECRETS_FILE": "/secrets.json", "SERVER_URL": "https://api.example.org",
                 "KEYCLOAK_URL": "https://id.example.org", "KEYCLOAK_ISSUER": "https://id.example.org/realms/trove", "KEYCLOAK_CLIENT_SECRET": "secret",
                 "TROVE_UI_TEST_SERVER_CLIENT_SECRET": "secret", "KC_DB_URL": "jdbc:h2:file:/tmp/developer/keycloakdb", "KC_HOSTNAME": "id.example.org",
                 "JAVA_TOOL_OPTIONS": "-Dkc.db-url=jdbc:h2:file:/tmp/developer/keycloakdb", "JAVA_OPTS_APPEND": "-Dkc.db=postgres"}

    def test_start_passes_on_no_setting_of_the_caller(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "keycloak").mkdir()
            (root / "tools").write_text(f"export KEYCLOAK_HOME={root / 'keycloak'}\n")
            fakes = root / "bin"
            fakes.mkdir()
            executable(fakes / "bash", f'{{ echo "run $1"; env | cut -d= -f1 | sed "s/^/variable /"; }} >> {root / "log"}')
            executable(fakes / "python3", "exit 0")
            subprocess.run([*self.launcher, "start", directory], check=True, capture_output=True,
                           env={"PATH": f"{fakes}:{os.environ['PATH']}", "HOME": directory, **self.inherited})
            lines = (root / "log").read_text().splitlines()
        self.assertEqual([line for line in lines if line.startswith("run ")],
                         ["run TroveiOS/scripts/start-ui-test-stack.sh", *["run TroveiOS/scripts/seed-ui-test.sh"] * 4])
        self.assertEqual({line.removeprefix("variable ") for line in lines if line.startswith("variable ")} & set(self.inherited), set())

    def prepare_fixture(self, root: Path, checksum_matches: bool) -> tuple[Path, dict[str, str], str]:
        """Fakes for the Keycloak download, its checksum, the server build, Keycloak, the server and the network.

        Keycloak and the server record where they run, then wait under a name that only this test uses.
        """
        workflow = (ROOT / ".github/workflows/build-and-test.yml").read_text()
        version, checksum = (re.search(rf"^ *{key}: (.+)$", workflow, re.MULTILINE).group(1) for key in ("KEYCLOAK_VERSION", "KEYCLOAK_SHA256"))
        work, fakes, release, developer = root / "work", root / "bin", root / "release", root / "developer"
        for folder in (work, fakes, release / f"keycloak-{version}/bin", developer / "bin", developer / "conf"):
            folder.mkdir(parents=True)
        marker = f"trove-stack-test-{root.name}"
        executable(release / f"keycloak-{version}/bin/kc.sh", f'echo "$(cd "$(dirname "$0")/.." && pwd -P) $*" > {root}/keycloak.log; '
                   f'env | grep -E "^(KC_|JAVA_)" | grep -v -E "^(KC_BOOTSTRAP_|JAVA_HOME=)" | sort >> {root}/keycloak.log; exec -a {marker} sleep 60')
        executable(root / "server", f'{{ pwd -P; ls -A; }} > {root}/server.log; exec -a {marker} sleep 60')
        executable(developer / "bin/kc.sh", f"echo developer > {root}/keycloak.log; exec -a {marker} sleep 60")
        (developer / "conf/keycloak.conf").write_text("db-url=jdbc:h2:file:/tmp/developer/keycloakdb\n")
        subprocess.run(["tar", "--create", "--gzip", "--file", str(root / "release.tar.gz"), "--directory", str(release), "."], check=True)
        url = f"https://github.com/keycloak/keycloak/releases/download/{version}/keycloak-{version}.tar.gz"
        executable(fakes / "curl", f"""for argument; do case "${{previous:-}}" in --output) output=$argument ;; esac; previous=$argument; done
            case "$*" in
                *" {url}") cp {root}/release.tar.gz "$output" ;;
                *releases*) exit 22 ;;
                *--output*) echo 'id="username"' > "$output" ;;
            esac""")
        expected = f"{checksum}  {work}/keycloak.tar.gz"
        executable(fakes / "shasum", f"""if [ "$*" = "--algorithm 256 --check" ]; then
                read -r line; [ "$line" = "{expected}" ] && [ {int(checksum_matches)} = 1 ]; exit
            fi
            exec /usr/bin/shasum "$@\"""")
        # prepare must build the server; `swift run` would start it from TroveServer and its .env file.
        executable(fakes / "swift", f"""case "$*" in
                "build --package-path TroveServer --force-resolved-versions --product TroveServer") mkdir -p {root}/products; cp {root}/server {root}/products/TroveServer ;;
                "build --package-path TroveServer --show-bin-path") echo {root}/products ;;
                *) exit 1 ;;
            esac""")
        executable(fakes / "python3", "exit 0")
        executable(fakes / "bash", 'case "$1" in *seed-ui-test.sh) exit 0 ;; esac; exec /bin/bash "$@"')
        return work, {"PATH": f"{fakes}:{os.environ['PATH']}", "HOME": str(root), "JAVA_HOME": "/java", "KEYCLOAK_HOME": str(developer),
                      **self.inherited}, marker

    def test_a_failed_checksum_stops_the_preparation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            work, environment, _ = self.prepare_fixture(Path(directory), checksum_matches=False)
            result = subprocess.run([*self.launcher, "prepare", str(work)], capture_output=True, text=True, timeout=60, env=environment)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sorted(path.name for path in work.iterdir()), ["keycloak.tar.gz"])

    def test_a_walk_starts_the_pinned_keycloak_and_the_built_server_and_stops_both(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            work, environment, marker = self.prepare_fixture(root, checksum_matches=True)
            sentinel = subprocess.Popen(["sleep", "60"])
            environment["TROVE_SERVER_PID"] = str(sentinel.pid)
            try:
                for command in ("prepare", "start"):
                    result = subprocess.run([*self.launcher, command, str(work)], capture_output=True, text=True, timeout=60, env=environment)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                for _ in range(50):
                    if (root / "server.log").exists() and (root / "keycloak.log").exists():
                        break
                    time.sleep(0.1)
                keycloak = (root / "keycloak.log").read_text().splitlines()
                self.assertEqual(keycloak[0].split(" ")[0], str((work / next(work.glob("keycloak-*/")).name).resolve()))
                self.assertIn("--db=dev-file", keycloak[0].split())
                self.assertEqual(keycloak[1:], [])
                # Vapor reads .env files from the working directory, so the server starts in a new empty one.
                server = (root / "server.log").read_text().splitlines()
                self.assertEqual(len(server), 1)
                self.assertRegex(server[0], rf"^{re.escape(str((work / 'trove-ui-test-stack').resolve()))}/server\.\w+$")
                owned = [int(line.split("=", 1)[1]) for line in (work / "environment").read_text().splitlines()]
                self.assertEqual(len(owned), 2)
                result = subprocess.run([*self.launcher, "stop", str(work)], capture_output=True, text=True, timeout=120, env=environment)
                self.assertEqual(result.returncode, 0, result.stderr)
                for pid in owned:
                    self.assertEqual(subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode, 1)
                self.assertIsNone(sentinel.poll())
            finally:
                sentinel.kill()
                sentinel.wait()
                # Only the fakes of this test carry its marker.
                subprocess.run(["pkill", "-f", marker], capture_output=True)


if __name__ == "__main__":
    unittest.main()
