#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Verify that the server test shards together run every built test exactly once."""

import importlib.util
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), ROOT / f"scripts/{name}.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


SHARDS = load("server-test-shards")
REPORT = load("check-swift-test-report")

SWIFT = '''case "$*" in
  --version) echo 'Swift version 6.4.4 (test fixture)' ;;
  *--show-bin-path) echo "$PWD/.build/debug" ;;
  'package describe --type json') echo '{"name":"TroveServer","targets":[{"name":"TroveServerTests","type":"test"}]}' ;;
  'test list --skip-build '*) echo 'warning: fixture' >&2; cat "$FIXTURE_TESTS" ;;
  'build --build-tests '*) mkdir -p .build/debug; cp "$FIXTURE_BINARY" .build/debug/TroveServerPackageTests.xctest ;;
  *) exit 97 ;;
esac
'''
# Stands in for the test binary: selects listed tests with the filter and writes their report.
BINARY = '''#!/usr/bin/env python3
import os, re, sys
arguments = sys.argv[1:]
assert arguments[:3] == ["--testing-library", "swift-testing", "--no-parallel"]
values = dict(zip(arguments[3::2], arguments[4::2]))
tests = [line for line in open(os.environ["FIXTURE_TESTS"]).read().splitlines()
         if re.search(values["--filter"], line + "/Fixture.swift:1:2")]
cases = "".join('<testcase classname="{}" name="{}" />'.format(*test.replace("/", ".").rsplit(".", 1)) for test in tests)
with open(values["--xunit-output"], "w") as report:
    report.write(f'<testsuites><testsuite tests="{len(tests)}" skipped="0" failures="0" errors="0">{cases}</testsuite></testsuites>')
open(os.environ["LLVM_PROFILE_FILE"].replace("%m.%p", "fixture"), "w").close()
'''


class ServerTestShardTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="trove-server-shards-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.tests = self.root / "listed.txt"

    def write_tests(self, *extra):
        required = [f"{suite}/{name}" for suite, name in sorted(REPORT.FULL_VALIDATOR_TESTS)]
        self.tests.write_text("\n".join([*required, *extra]) + "\n")

    def test_every_suite_including_a_new_one_is_in_exactly_one_shard(self):
        suites = {*SHARDS.SUITE_SECONDS, *(f"TroveServerTests.New{index}Tests" for index in range(400))}
        for shards in (1, 4, 6):
            plan = SHARDS.assign(suites, shards)
            self.assertEqual(len(plan), shards)
            self.assertEqual(sorted(suite for shard in plan for suite in shard), sorted(suites))
        with self.assertRaisesRegex(ValueError, "at least one suite"):
            SHARDS.assign({"TroveServerTests.OneTests"}, 2)

    def test_the_filter_selects_only_direct_tests_of_its_suites(self):
        pattern = re.compile(SHARDS.suite_filter(["TroveServerTests.AuditTests", "TroveServerTests.Outer/Inner"]))
        for test, selected in {
            "TroveServerTests.AuditTests/reads(value:)": True, "TroveServerTests.Outer/Inner/reads()": True,
            "TroveServerTests.AuditTestsExtra/reads()": False, "TroveServerTests.Outer/reads()": False,
            "TroveServerTests.AuditTests/Nested/reads()": False, "OtherTests.AuditTests/reads()": False,
        }.items():
            with self.subTest(test=test):
                self.assertEqual(pattern.search(test + "/Fixture.swift:1:2") is not None, selected)

    def test_listed_tests_that_no_shard_could_select_are_rejected(self):
        for line in ("TroveServerTests.LegacyTests/testOld", "TroveServerTests.topLevel()", "Building for debugging...",
                     "TroveServerTests.AuditTests/same()/Fixture.swift:1:2"):
            with self.subTest(line=line):
                self.write_tests(line)
                with self.assertRaisesRegex(ValueError, "put the test in a suite or rename the overload"):
                    SHARDS.listed_suites(self.tests)

    def test_merged_coverage_adds_up_the_counts_of_each_line(self):
        first, second = self.root / "first.lcov", self.root / "second.lcov"
        first.write_text("SF:A.swift\nDA:1,2\nDA:2,0\nDA:3,0\nLF:3\nLH:1\nend_of_record\n")
        second.write_text("SF:A.swift\nDA:1,1\nDA:2,4\nDA:3,0\nLF:3\nLH:2\nend_of_record\nSF:B.swift\nLF:0\nLH:0\nend_of_record\n")
        self.assertEqual(SHARDS.merge_coverage([first, second]),
                         "SF:A.swift\nDA:1,3\nDA:2,4\nDA:3,0\nLF:3\nLH:2\nend_of_record\nSF:B.swift\nLF:0\nLH:0\nend_of_record\n")

    def test_build_shards_and_report_run_every_test_once(self):
        shutil.copytree(ROOT / "scripts", self.root / "scripts", ignore=shutil.ignore_patterns("tests", "__pycache__"))
        server = self.root / "TroveServer"
        server.mkdir()
        tools = self.root / "tools"
        tools.mkdir()
        binary = self.root / "binary"
        binary.write_text(BINARY)
        binary.chmod(0o755)
        for name, program in {
            "uname": "echo Linux\n", "pkg-config": "echo 3.45.1\n", "swift": SWIFT,
            "llvm-cov": "printf 'SF:/fixture.swift\\nDA:1,1\\nend_of_record\\n'\n",
            "llvm-profdata": '[[ -f "$3" && "$4" == -o ]]\ntouch "$5"\n',
        }.items():
            (tools / name).write_text("#!/bin/bash\nset -euo pipefail\n" + program)
            (tools / name).chmod(0o755)
        slow = [f"{suite}/slow()" for suite in SHARDS.SUITE_SECONDS]
        self.write_tests(*slow, "TroveServerTests.NewTests/reads()", "TroveServerTests.Outer/Inner/writes(value:)")

        def check(*arguments):
            required = re.search(r"for variable in ([A-Z0-9_ ]+); do", (ROOT / "scripts/check").read_text())
            return subprocess.run(
                ["/bin/bash", str(self.root / "scripts/check"), *map(str, arguments)], capture_output=True, text=True, check=False, timeout=30,
                env={**os.environ, **dict.fromkeys(required[1].split(), "fixture"), "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
                     "FIXTURE_TESTS": str(self.tests), "FIXTURE_BINARY": str(binary)},
            )

        verification = server / ".build/verification"
        result = check("server-test-build")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((verification / "tests.txt").read_text(), self.tests.read_text())
        for shard in (1, 2, 3):
            result = check("server-test-shard", shard, 3)
            self.assertEqual(result.returncode, 0, result.stderr)
            shutil.copytree(verification, self.root / f"results/{shard}")
            shutil.rmtree(next(verification.glob("execution.*")))
        report = ("server-test-report", self.root / "results", verification / "tests.txt", verification / "package.json",
                  self.root / "merged.lcov")
        result = check(*report)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"{len(REPORT.FULL_VALIDATOR_TESTS) + len(slow) + 2} executed, 0 skipped", result.stdout)
        self.assertIn("DA:1,3\n", (self.root / "merged.lcov").read_text())

        # A test that was built but is in no shard, a missing shard and a repeated shard fail.
        with (verification / "tests.txt").open("a") as tests:
            tests.write("TroveServerTests.UnassignedTests/reads()\n")
        self.assertIn("differ in 1 tests: TroveServerTests.UnassignedTests.reads()", check(*report).stderr)
        shutil.copyfile(self.tests, verification / "tests.txt")
        (self.root / "results/3").rename(self.root / "third")
        self.assertIn("The reports and the built tests differ", check(*report).stderr)
        for name in ("3", "4"):
            shutil.copytree(self.root / "third", self.root / "results" / name)
        self.assertIn("Duplicate test identities", check(*report).stderr)

    def test_the_workflow_runs_consecutive_shards_and_reports_under_one_name(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/swift-package.yml").read_text())["jobs"]
        shards = jobs["postgres"]["strategy"]["matrix"]["shard"]
        self.assertEqual(shards, list(range(1, len(shards) + 1)))
        # The job total is the number of shards only while the shard is the sole matrix dimension.
        self.assertEqual(set(jobs["postgres"]["strategy"]["matrix"]), {"shard"})
        run = next(step for step in jobs["postgres"]["steps"] if "server-test-shard" in step.get("run", ""))
        self.assertEqual(run["env"], {"SHARD": "${{ matrix.shard }}", "SHARDS": "${{ strategy.job-total }}"})
        report = jobs["postgres-report"]
        self.assertEqual(report["name"], "PostgreSQL, Timescale and Full Validator Tests")
        self.assertEqual(report["needs"], ["real-store-build", "postgres"])
        self.assertEqual(report["if"], "always() && inputs.path == 'TroveServer'")
        self.assertEqual(report["steps"][0]["run"], 'test "$RESULTS" = "success success"')

    def test_every_shard_requires_both_binaries_and_only_the_first_runs_the_extra_checks(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/swift-package.yml").read_text())["jobs"]
        steps = jobs["postgres"]["steps"]
        self.assertEqual([step["name"] for step in steps if step.get("if") == "matrix.shard == 1"],
                         ["Check resources that need unpinned packages with the offline validator",
                          "Check the recovered artifact query on PostgreSQL",
                          "Check the TLS policy of the database operator's client"])
        for step in steps:
            if step.get("if") == "matrix.shard == 1":
                self.assertIn("if grep -q 'skipped'", step["run"])
        self.assertEqual(jobs["real-store-build"]["strategy"]["matrix"]["product"], ["tests", "cli"])
        required = next(step for step in steps if step.get("name") == "Require the binaries of both builds")
        binaries = self.root / "binaries"
        for product, status in (("tests", 1), ("cli", 0)):
            archive = binaries / f"TroveServer-real-store-binaries-{product}/binaries.tar.zst"
            archive.parent.mkdir(parents=True)
            archive.touch()
            result = subprocess.run(["bash", "-e", "-c", required["run"]], capture_output=True, text=True, check=False,
                                    env={**os.environ, "RUNNER_TEMP": str(self.root)})
            self.assertEqual(result.returncode, status, result.stdout)
            self.assertEqual("binaries missing or expired, re-run all jobs" in result.stdout, status == 1)


if __name__ == "__main__":
    unittest.main()
