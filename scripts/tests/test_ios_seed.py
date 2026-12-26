#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Exercise the synthetic iOS seed against an exact, revision-bound HTTP contract."""

import http.server
import json
import os
import pathlib
import subprocess
import threading
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
CREATED = "11111111-1111-4111-8111-111111111111"
UPDATED = "22222222-2222-4222-8222-222222222222"
CANDIDATE = "33333333-3333-4333-8333-333333333333"


class IOSSeedTests(unittest.TestCase):
    def run_seed(self, patch_status=200, receipt_revision=UPDATED, close_collection=False, bilingual=False):
        calls = []
        routes = [
            ("POST", "/realms/trove/protocol/openid-connect/token", 200, {"access_token": "synthetic"}),
            ("POST", "/realms/trove/protocol/openid-connect/token", 200, {"access_token": "synthetic"}),
            ("GET", "/participant/profile", 404, {}),
            ("POST", "/participant/profile", 201, {}),
            ("GET", "/participant/enrollments", 200, []),
            ("GET", "/groups", 200, [{"id": "group"}]),
            ("GET", "/groups/group/studies", 200, [{"id": "old", "title": "Trove UI Test Study"}]),
            ("GET", "/studies/old", 200, {"draftRevision": CREATED}),
            ("DELETE", "/studies/old", 204, None),
            ("POST", "/groups/group/studies", 201, {"id": "new", "draftRevision": CREATED}),
            ("PATCH", "/studies/new", patch_status, {"draftRevision": UPDATED}),
            ("POST", "/studies/new/draft/validations", 201, {
                "status": "valid", "draftRevision": receipt_revision,
                "candidate": {"id": CANDIDATE, "publicationRevision": 1},
            }),
            ("POST", "/studies/new/publish", 201, {}),
            ("GET", "/participant/studies", 200, [{"studyId": "new"}]),
        ]
        if bilingual:
            component = "/studies/new/components/component"
            routes[11:11] = [
                ("POST", "/studies/new/components/questionnaire", 201, {"id": "component"}),
                ("POST", f"{component}/language-approvals", 201, {}),
                ("POST", f"{component}/language-approvals", 201, {}),
                ("GET", "/studies/new", 200, {"draftRevision": UPDATED}),
                ("POST", f"{component}/schedules", 201, {}),
                ("GET", "/studies/new", 200, {"draftRevision": UPDATED}),
            ]

        class Handler(http.server.BaseHTTPRequestHandler):
            def handle_request(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                calls.append((self.command, self.path, dict(self.headers), body))
                method, path, status, response = routes[len(calls) - 1]
                if (self.command, self.path) != (method, path):
                    self.send_error(500)
                    return
                self.send_response(status)
                self.end_headers()
                if response is not None:
                    self.wfile.write(json.dumps(response).encode())

            do_GET = do_POST = do_PATCH = do_DELETE = handle_request

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            endpoint = f"http://127.0.0.1:{server.server_port}"
            result = subprocess.run(
                ["bash", str(ROOT / "TroveiOS/scripts/seed-ui-test.sh")],
                env={**os.environ, "KEYCLOAK_URL": endpoint, "SERVER_URL": endpoint,
                     "KEYCLOAK_DEV_PASSWORD": "synthetic", "GITHUB_OUTPUT": "",
                     "TROVE_UI_TEST_COLLECTION_CLOSURE": "1" if close_collection else "0",
                     "TROVE_UI_TEST_BILINGUAL": "1" if bilingual else "0"},
                capture_output=True, timeout=15, check=False,
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join()
        return result, calls

    def test_seed_publishes_only_the_captured_validation_candidate(self):
        result, calls = self.run_seed()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 14)
        for index, revision in ((8, CREATED), (10, CREATED), (11, UPDATED), (12, UPDATED)):
            self.assertEqual(calls[index][2]["If-Match"], f'"{revision}"')
        self.assertEqual(json.loads(calls[12][3]), {"validationId": CANDIDATE})
        patch = json.loads(calls[10][3])
        self.assertEqual(set(patch), {"consent", "collectionRequirements", "readinessFacts"})
        self.assertFalse(any("questionnaire" in call[1] for call in calls))

    def test_closure_seed_retains_a_finite_enrollment(self):
        result, calls = self.run_seed(close_collection=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 14)
        patch = json.loads(calls[10][3])
        self.assertEqual(set(patch), {"consent", "collectionRequirements", "readinessFacts", "enrollmentPeriod"})
        self.assertEqual(patch["enrollmentPeriod"], {"calendar": "gregorian", "timeZone": "UTC", "duration": {"day": 30}})
        self.assertEqual(calls[10][2]["If-Match"], f'"{CREATED}"')
        self.assertEqual(calls[12][2]["If-Match"], f'"{UPDATED}"')
        self.assertEqual(json.loads(calls[12][3]), {"validationId": CANDIDATE})

    def test_bilingual_seed_schedules_the_questionnaire_daily(self):
        result, calls = self.run_seed(bilingual=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 20)
        self.assertEqual(json.loads(calls[11][3])["administrationLanguages"], ["en-US", "de"])
        self.assertEqual([json.loads(call[3])["language"] for call in calls[12:14]], ["en-US", "de"])
        self.assertEqual(calls[15][2]["If-Match"], f'"{UPDATED}"')
        self.assertEqual(json.loads(calls[15][3]), {
            "scheduleDefinition": {"type": "repeated", "pattern": {"type": "daily", "hour": 8}},
            "completionPolicy": "anytime",
            "notification": False,
        })

    def test_stale_patch_stops_without_refresh_or_publication(self):
        result, calls = self.run_seed(patch_status=412)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 11)

    def test_receipt_for_a_different_revision_is_never_published(self):
        result, calls = self.run_seed(receipt_revision=CREATED)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 12)

    def test_native_lane_pins_real_manifest_without_a_validator_bypass(self):
        launcher = (ROOT / "TroveiOS/scripts/start-ui-test-stack.sh").read_text()
        self.assertIn("shasum --algorithm 256 TroveInfrastructure/validator/manifest.json", launcher)
        self.assertIn('FHIR_VALIDATOR_IDENTITY="$validator_identity"', launcher)
        self.assertEqual(launcher.count('exec "${validator_environment[@]}" \\\n'), 1)
        start = launcher.index("validator_environment=(")
        selection = launcher[start:launcher.index("\nfi\n", start) + 4]
        # Outside the selection, the array is used only by the single server launch.
        self.assertEqual(launcher.count("validator_environment"), selection.count("validator_environment") + 1)
        self.assertEqual(launcher.count("FHIR_VALIDATOR_URL"), selection.count("FHIR_VALIDATOR_URL"))

        inherited = {key: value for key, value in os.environ.items()
                     if key not in ("FHIR_VALIDATOR_URL", "TROVE_UI_TEST_BILINGUAL")}

        def environment(**variables):
            result = subprocess.run(
                ["bash", "-c", "set -euo pipefail\n" + selection + 'printf "%s\\n" "${validator_environment[@]}"'],
                env={**inherited, **variables}, capture_output=True, text=True, timeout=10, check=False,
            )
            return result.stdout.splitlines() if result.returncode == 0 else None

        # The consent-only lane drops an inherited validator, so validation stays unavailable.
        self.assertEqual(environment(FHIR_VALIDATOR_URL="https://validator.example.test/validate"),
                         ["env", "-u", "FHIR_VALIDATOR_URL"])
        # The bilingual lane accepts only the pinned validator on a loopback port.
        for url in ("", "https://validator.example.test/validate", "http://127.0.0.1:18080/other",
                    "https://evil.example/?http://127.0.0.1:1/validate", "http://127.0.0.1:1@evil.example/validate",
                    "http://127.0.0.1:18080/validate/other", "http://127a0b0c1:80/validate",
                    "https://127.0.0.1:18080/validate", "http://localhost:18080/validate"):
            with self.subTest(url=url):
                self.assertIsNone(environment(TROVE_UI_TEST_BILINGUAL="1", FHIR_VALIDATOR_URL=url))
        self.assertEqual(
            environment(TROVE_UI_TEST_BILINGUAL="1", FHIR_VALIDATOR_URL="http://127.0.0.1:18080/validate"),
            ["env", "FHIR_VALIDATOR_URL=http://127.0.0.1:18080/validate",
             "TROVE_STUDY_CANONICAL_BASE=https://ui-study.example.test"],
        )
        client = (ROOT / "TroveServer/Sources/TroveServer/Modules/FHIR/FHIRValidationClient.swift").read_text()
        self.assertIn("guard let endpoint else { throw Self.unavailable }", client)


if __name__ == "__main__":
    unittest.main()
