#!/usr/bin/env python3
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Verify the collection capacity harness without building or running a workload."""

from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import collection_capacity
from collection_capacity import WORKLOADS, markdown, report, test_command


BACKLOG = WORKLOADS["large-backlog"]


class CollectionCapacityTests(unittest.TestCase):
    def test_reads_exactly_one_report(self):
        output = "Building\nTROVE_BACKLOG_WORKLOAD {\"recordCount\": 109, \"fillSeconds\": 1.5}\n✔ Test passed\n"
        self.assertEqual(report(output.splitlines(), BACKLOG.marker), {"recordCount": 109, "fillSeconds": 1.5})

    def test_skipped_repeated_or_malformed_reports_fail(self):
        for output in ("✔ Test skipped\n", "TROVE_BACKLOG_WORKLOAD {}\n", "TROVE_BACKLOG_WORKLOAD []\n",
                       "TROVE_BACKLOG_WORKLOAD {\"a\": 1}\nTROVE_BACKLOG_WORKLOAD {\"a\": 1}\n",
                       " TROVE_BACKLOG_WORKLOAD {\"a\": 1}\n"):
            with self.subTest(output=output), self.assertRaises(ValueError):
                report(output.splitlines(), BACKLOG.marker)

    def test_runs_the_one_opt_in_backlog_test_serially(self):
        command = test_command(BACKLOG)
        self.assertEqual(command[:4], ["swift", "test", "--package-path", "TroveAPI"])
        self.assertIn("--no-parallel", command)
        self.assertEqual(command[command.index("--jobs") + 1], "4")
        self.assertEqual(command[command.index("--filter") + 1], BACKLOG.test)
        self.assertEqual(BACKLOG.environment, {"TROVE_TEST_LARGE_BACKLOG": "1"})
        source = (Path(__file__).resolve().parents[2] / "TroveAPI/Tests/TroveAPITests/CollectionBacklogWorkloadTests.swift").read_text()
        self.assertIn(BACKLOG.test.split("/")[1], source)
        self.assertIn('environment["TROVE_TEST_LARGE_BACKLOG"] == "1"', source)
        self.assertIn(f'print("{BACKLOG.marker}', source)

    def test_the_event_maxima_run_in_separate_processes(self):
        source = (Path(__file__).resolve().parents[2] / "TroveAPI/Tests/TroveAPITests/EventMaximaWorkloadTests.swift").read_text()
        for shape in ("record", "batch"):
            workload = WORKLOADS[f"{shape}-maximum"]
            self.assertEqual(workload.environment, {"TROVE_TEST_EVENT_MAXIMUM": shape})
            self.assertIn(f"case {shape}\n", source)
            self.assertIn(f"func {workload.test.split('/')[1]}()", source)
            self.assertIn(f'print("{workload.marker}', source)

    def test_failed_workload_records_its_log_and_no_result(self):
        command = [sys.executable, "-c", "print('fixture build output', flush=True); raise SystemExit(1)"]
        with tempfile.TemporaryDirectory() as directory, patch.object(collection_capacity, "test_command", return_value=command):
            log = Path(directory) / "run.log"
            console = StringIO()
            with redirect_stdout(console), self.assertRaises(RuntimeError):
                collection_capacity.run(BACKLOG, log)
            self.assertEqual(log.read_text(), "fixture build output\n")
            self.assertEqual(console.getvalue(), log.read_text())

    def test_existing_results_are_preserved_and_block_a_rerun(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(collection_capacity, "run") as run:
            output = Path(directory) / "results.json"
            output.write_text("prior result")
            with redirect_stderr(StringIO()), self.assertRaises(SystemExit):
                collection_capacity.main(["--output", str(output)])
            run.assert_not_called()
            self.assertEqual(output.read_text(), "prior result")
            self.assertFalse(output.with_name("results-large-backlog.log").exists())

    def test_refuses_a_symlink_to_a_missing_report(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(collection_capacity, "run") as run:
            root = Path(directory)
            output = root / "results.json"
            actual = root / "next.json"
            output.symlink_to(actual)
            with redirect_stderr(StringIO()), self.assertRaises(SystemExit):
                collection_capacity.main(["--output", str(output)])
            run.assert_not_called()
            self.assertFalse(actual.exists())

    def test_markdown_names_the_host_and_every_measurement(self):
        results = {
            "host": {
                "machine": "arm64", "model": "Mac16,1", "processor": "Apple M4", "logicalProcessors": 10,
                "memoryBytes": 17179869184, "operatingSystem": "macOS 27.2 (27C1)", "swift": "Swift version 6.4.2",
                "buildConfiguration": "debug", "commit": "abc", "uncommittedChanges": False,
            },
            "measurementNotes": collection_capacity.MEASUREMENT_NOTES,
            "workloads": {"large-backlog": {"peakResidentBytes": 281886720, "drainSeconds": 299.25, "boundary": "synthetic"}},
        }
        text = markdown(results)
        self.assertIn("Mac16,1, Apple M4, 10 logical processors, 17,179,869,184 bytes of memory, macOS 27.2 (27C1)", text)
        self.assertIn("| `peakResidentBytes` | 281,886,720 |", text)
        self.assertIn("| `drainSeconds` | 299.2 |", text)
        self.assertIn("Source: `abc`.", text)
        self.assertIn("Includes the SQLite shared-memory file", text)


if __name__ == "__main__":
    unittest.main()
