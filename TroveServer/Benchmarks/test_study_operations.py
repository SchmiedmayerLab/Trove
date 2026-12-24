"""Paging and reporting of the study operations benchmark; its requests are checked against the API contract."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import argparse
import json
import unittest
from unittest.mock import patch

from authenticated import RequestTiming
from study_operations import Measurements, OperationsCheckpoint, even_events, markdown, paged, summarize


class StudyOperationsTests(unittest.TestCase):
    def read(self, *pages):
        remaining = iter(pages)
        return paged(lambda _: json.dumps(next(remaining)), page_size=2, items="items", cursor="next")

    def test_reads_every_page_and_rejects_a_page_above_its_limit(self):
        self.assertEqual(self.read({"items": [1, 2], "next": "a"}, {"items": [3]}), [1, 2, 3])
        for pages in (({"items": [1, 2, 3]},), ({"items": [1], "next": "a"},), ({"items": [1, 2], "next": "a"}, {"items": [3, 4], "next": "a"})):
            with self.subTest(pages=pages), self.assertRaises(RuntimeError):
                self.read(*pages)

    def test_report_keeps_phases_sizes_and_uploads_apart(self):
        reads = Measurements()
        self.assertEqual(reads.measure("status page", lambda: b"four"), b"four")
        phase = summarize({"reads": reads, "rounds": 1, "uploads": [RequestTiming(0, 1, 1.5)],
                           "memory": {"backendSampledMaxRSSBytes": 3 * 1024**2, "backendSamples": 1}})
        self.assertEqual(phase["operations"]["status page"]["largestResponseBytes"], 4)
        self.assertEqual(phase["operations"]["event upload"]["p99Milliseconds"], 500)
        table = markdown({"reads during uploads": phase})
        self.assertIn("| reads during uploads | event upload | 1 | 500.0 | 500.0 |  | 500.0 |  | 3 |", table)

    def test_summary_keeps_the_maxima_of_all_phases(self):
        stack = object.__new__(OperationsCheckpoint)
        stack.memory, stack.observed = {"backendSampledMaxRSSBytes": 0, "backendSamples": 0}, []
        for size in (30, 10):
            stack.memory.update(backendSampledMaxRSSBytes=size, backendSamples=2)
            self.assertEqual(stack.finish_phase()["backendSampledMaxRSSBytes"], size)
        with patch("study_operations.BenchmarkCheckpoint.cleanup"):
            stack.cleanup()
        self.assertEqual(stack.memory, {"backendSampledMaxRSSBytes": 30, "backendSamples": 4})

    def test_half_of_the_events_can_precede_the_reads(self):
        self.assertEqual(even_events("8"), 8)
        for value in ("0", "7", "66"):
            with self.subTest(value=value), self.assertRaises(argparse.ArgumentTypeError):
                even_events(value)


if __name__ == "__main__":
    unittest.main()
