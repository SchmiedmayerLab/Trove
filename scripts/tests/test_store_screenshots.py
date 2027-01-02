#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Require the complete set of App Store screenshots in the sizes that Apple accepts, and a stack that only shows synthetic data."""

import io
import json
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
                 "JAVA_TOOL_OPTIONS": "-Dkc.db-url=jdbc:h2:file:/tmp/developer/keycloakdb", "JAVA_OPTS_APPEND": "-Dkc.db=postgres",
                 # The variable that earlier versions used to skip the restart, and a value that the restart argument could take.
                 "TROVE_SCREENSHOT_STACK": "1", "TROVE_SCREENSHOT_STACK_ENVIRONMENT": "--fixed-environment"}

    def test_start_passes_on_no_deployment_provider_keycloak_or_java_setting(self) -> None:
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

    def test_cleanup_ignores_inherited_process_identifiers(self) -> None:
        # Runs the restarted form directly, as if inherited identifiers had survived the restart.
        for owned, expected in (("TROVE_KEYCLOAK_PID=4242\n", ["TROVE_KEYCLOAK_PID=4242"]), ("TROVE_SERVER_PID=4243\n", ["TROVE_SERVER_PID=4243"]),
                                ("", [])):
            with self.subTest(owned=owned), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / "environment").write_text(owned)
                fakes = root / "bin"
                fakes.mkdir()
                executable(fakes / "bash", f'{{ echo "run $1"; env | grep -E "^TROVE_(SERVER|KEYCLOAK)_PID=" | sort || true; }} >> {root / "log"}')
                subprocess.run([*self.launcher, "--fixed-environment", "stop", directory], check=True, capture_output=True,
                               env={"PATH": f"{fakes}:{os.environ['PATH']}", "TROVE_SERVER_PID": "1", "TROVE_KEYCLOAK_PID": "2"})
                self.assertEqual((root / "log").read_text().splitlines(), ["run TroveiOS/scripts/stop-ui-test-stack.sh", *expected])

    def prepare_fixture(self, root: Path, checksum_matches: bool) -> tuple[Path, dict[str, str], str]:
        """Fakes for the Keycloak download, its checksum, the server build, Keycloak, the server and the network.

        Keycloak and the server each append one record per start, with their own process identifier and where they run, then wait
        under a name that only this test uses.
        """
        workflow = (ROOT / ".github/workflows/build-and-test.yml").read_text()
        version, checksum = (re.search(rf"^ *{key}: (.+)$", workflow, re.MULTILINE).group(1) for key in ("KEYCLOAK_VERSION", "KEYCLOAK_SHA256"))
        work, fakes, release, developer = root / "work", root / "bin", root / "release", root / "developer"
        for folder in (work, fakes, release / f"keycloak-{version}/bin", developer / "bin", developer / "conf"):
            folder.mkdir(parents=True)
        marker = f"trove-stack-test-{root.name}"
        settings = 'env | grep -E "^(KC_|JAVA_)" | grep -v -E "^(KC_BOOTSTRAP_|JAVA_HOME=)" | cut -d= -f1 | sort | paste -s -d, -'
        executable(release / f"keycloak-{version}/bin/kc.sh",
                   f'home="$(cd "$(dirname "$0")/.." && pwd -P)"; cp -R "$home/data/import" {root}/import-$$ 2> /dev/null || true; echo "$$|$home|$({settings})|$*|$(ls -A "$home/data" 2> /dev/null | paste -s -d, -)" >> {root}/keycloak.log; '
                   f'exec -a {marker} sleep 60')
        executable(root / "server", f'echo "$$|$(pwd -P)|$(ls -A | paste -s -d, -)" >> {root}/server.log; exec -a {marker} sleep 60')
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
                "build --package-path TroveServer --force-resolved-versions --product TroveServer")
                    echo build >> {root}/builds; mkdir -p {root}/products; cp {root}/server {root}/products/TroveServer ;;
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

    def test_two_walks_start_the_pinned_keycloak_and_the_built_server_and_stop_both(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            work, environment, marker = self.prepare_fixture(root, checksum_matches=True)
            sentinel = subprocess.Popen(["sleep", "60"])
            environment["TROVE_SERVER_PID"] = str(sentinel.pid)

            def launch(command: str) -> None:
                result = subprocess.run([*self.launcher, command, str(work)], capture_output=True, text=True, timeout=120, env=environment)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

            def alive(pid: int) -> bool:
                return subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode == 0

            try:
                launch("prepare")
                self.assertTrue(os.access(root / "products/TroveServer", os.X_OK))
                directories = []
                for walk in (1, 2):
                    launch("start")
                    # Each start appends one complete record per process.
                    for _ in range(50):
                        if all(path.exists() and len(path.read_text().splitlines()) >= walk for path in (root / "keycloak.log", root / "server.log")):
                            break
                        time.sleep(0.1)
                    keycloak_pid, installation, settings, arguments, data = (root / "keycloak.log").read_text().splitlines()[walk - 1].split("|")
                    server_pid, server_directory, entries = (root / "server.log").read_text().splitlines()[walk - 1].split("|")
                    self.assertEqual(installation, str((work / next(work.glob("keycloak-*/")).name).resolve()))
                    self.assertIn("--db=dev-file", arguments.split())
                    # Keycloak imports the generated realm at startup.
                    self.assertIn("--import-realm", arguments.split())
                    imported = root / f"import-{keycloak_pid}"
                    self.assertEqual(sorted(path.name for path in imported.iterdir()) if imported.is_dir() else [], ["trove-realm.json"])
                    self.assertEqual(json.loads((imported / "trove-realm.json").read_text())["realm"], "trove")
                    self.assertEqual(settings, "")
                    # Each walk starts Keycloak with only the realm import in its data, so the second walk finds no database from the first.
                    self.assertEqual(data, "import")
                    # Each fake recorded its own identifier, so the stack's file must name both running processes.
                    pids = {"keycloak": int(keycloak_pid), "server": int(server_pid)}
                    self.assertNotEqual(pids["keycloak"], pids["server"])
                    self.assertTrue(all(alive(pid) for pid in pids.values()))
                    self.assertEqual(sorted((work / "environment").read_text().splitlines()),
                                     [f"TROVE_KEYCLOAK_PID={pids['keycloak']}", f"TROVE_SERVER_PID={pids['server']}"])
                    # Vapor reads .env files from the working directory, so every walk starts the server in a new empty one.
                    self.assertRegex(server_directory, rf"^{re.escape(str((work / 'trove-ui-test-stack').resolve()))}/server\.\w+$")
                    self.assertEqual(entries, "")
                    directories.append(server_directory)
                    Path(server_directory, "left-by-walk").touch()
                    Path(installation, "data").mkdir(exist_ok=True)
                    Path(installation, "data", "left-by-walk").touch()
                    launch("stop")
                    self.assertFalse(any(alive(pid) for pid in pids.values()))
                # prepare builds the server once for all walks.
                self.assertEqual((root / "builds").read_text().splitlines(), ["build"])
                self.assertNotEqual(directories[0], directories[1])
                self.assertIsNone(sentinel.poll())
            finally:
                sentinel.kill()
                sentinel.wait()
                # Only the fakes of this test carry its marker.
                subprocess.run(["pkill", "-f", marker], capture_output=True)


if __name__ == "__main__":
    unittest.main()
