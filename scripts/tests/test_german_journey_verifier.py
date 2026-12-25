# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the bilingual journey check against exported attachment manifests, without Xcode."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "TroveiOS/scripts/verify-ui-test-german.sh"
JOURNEY = "TroveUITests/testParticipantCanSignInEnrollAndWithdraw()"


class GermanJourneyVerifierTests(unittest.TestCase):
    def verify(self, manifest):
        with tempfile.TemporaryDirectory() as directory:
            xcrun = Path(directory) / "xcrun"
            xcrun.write_text('#!/bin/bash\nset -eu\nmkdir "${@: -1}"\nprintf "%s" "$MANIFEST" > "${@: -1}/manifest.json"\n')
            xcrun.chmod(0o755)
            return subprocess.run(
                ["bash", str(SCRIPT), "Result.xcresult"],
                env={**os.environ, "PATH": f"{directory}:{os.environ['PATH']}", "TMPDIR": directory, "MANIFEST": json.dumps(manifest)},
                capture_output=True, text=True, check=False,
            )

    @staticmethod
    def attached(test, *names):
        return {"testIdentifier": test, "attachments": [{"suggestedHumanReadableName": f"{name}_0_1.png"} for name in names]}

    def test_only_the_answered_questionnaire_passes(self):
        passed = self.verify([self.attached(JOURNEY, "German Questionnaire", "English Questionnaire")])
        self.assertEqual(passed.returncode, 0, passed.stderr)
        for manifest in (
            [],
            [self.attached(JOURNEY, "Health Data Setup")],
            [self.attached(JOURNEY, "German Questionnaire")],
            [self.attached(JOURNEY, "English Questionnaire")],
            [self.attached("TroveUITests/testOther()", "German Questionnaire", "English Questionnaire")],
        ):
            with self.subTest(manifest=manifest):
                refused = self.verify(manifest)
                self.assertEqual(refused.returncode, 1)
                self.assertIn("did not answer the Questionnaire in German and English", refused.stderr)


if __name__ == "__main__":
    unittest.main()
