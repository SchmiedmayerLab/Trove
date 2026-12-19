# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Offline controls for the candidate failure summary used by the Compose smoke."""

import json
from pathlib import Path
import subprocess
import unittest


FILTER = Path(__file__).resolve().parents[2] / "TroveInfrastructure/authoring/candidate-failure.jq"


class CandidateFailureTests(unittest.TestCase):
    def summary(self, *documents):
        result = subprocess.run(
            ["jq", "--compact-output", "--slurp", "--from-file", str(FILTER)],
            input="\n".join(json.dumps(document) for document in documents), text=True, capture_output=True, check=True,
        )
        self.assertEqual(result.stderr, "")
        return json.loads(result.stdout)

    def test_only_fixed_statuses_ordinals_and_booleans_survive(self):
        marker = "synthetic-private-marker"
        reply = {"candidate": {
            "validation": "valid", "diagnostics": [{"message": marker}], "proposal": marker,
            "evidence": [
                {"status": "valid", "behaviorMatched": True, "responseDigest": marker},
                {"status": "unavailable", "behaviorMatched": False, "diagnostics": [{"path": marker}]},
                {"status": marker, "behaviorMatched": marker, "validatorIdentity": marker},
                marker,
            ] + [{"status": "invalid", "behaviorMatched": False, "id": marker}] * 8,
        }}
        summary = self.summary(reply)
        self.assertEqual(summary, {"validation": "valid", "scenarios": [
            {"ordinal": 1, "status": "valid", "behaviorMatched": True},
            {"ordinal": 2, "status": "unavailable", "behaviorMatched": False},
            {"ordinal": 3, "status": "unknown", "behaviorMatched": False},
            {"ordinal": 4, "status": "unknown", "behaviorMatched": False},
        ] + [{"ordinal": i, "status": "invalid", "behaviorMatched": False} for i in range(5, 9)]})

    def test_unexpected_summary_shape_is_fixed(self):
        summary = {"validation": "unknown", "scenarios": []}
        self.assertEqual(self.summary({"candidate": {"validation": "private", "evidence": "private"}}), summary)
        self.assertEqual(self.summary({"candidate": "private"}), summary)
        self.assertEqual(self.summary({"candidate": {"validation": "valid"}}, "private"), summary)
