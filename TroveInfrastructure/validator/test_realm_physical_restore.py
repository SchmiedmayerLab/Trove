"""Offline checks of the real realm fixture's evidence and orchestration."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import base64
from contextlib import closing
import hashlib
import json
import signal
import sqlite3
import subprocess
import unittest
from unittest.mock import ANY, patch

from verify_backup_restore import require_current_state
from verify_realm_physical_restore import (
    CATEGORIES, COUNTS, Fixture, FixtureFailure, FixtureInterrupted, GRANT, KEYCLOAK_ENTRYPOINT, KEYCLOAK_IMAGE, KEYCLOAK_LIFETIME, LOGOUT,
    OBSERVATION, RESTRICT, SESSION_CATEGORIES, SESSION_ID_LIMIT_SQL, TOKEN_LOGIN, granted_session_digest, keycloak_command, postgres_command,
    read_observation, read_session_id_limit, run_fixture, verify_authority,
)
from verify_process_restart import POSTGRES_IMAGE


def observations():
    base = dict(zip(CATEGORIES, "abcdef456789"))
    target = {**base, "authorization": "1", **{category: "2" for category in SESSION_CATEGORIES}}
    logout = {**base, "authorization": target["authorization"]}
    current = {**base, "enabled": "3"}
    return {phase: read_observation("\n".join(f"{category}|{count}|{digests[category] * 64}"
                                             for category, count in zip(CATEGORIES, COUNTS[phase if phase != "restored" else "target"])))
            for phase, digests in (("base", base), ("target", target), ("logout", logout), ("current", current), ("restored", target))}


SESSION_ID = "AzN1_UxqY-3Vb4M9XrT8sQ"
OTHER_SESSION = "AzN1_UxqY-3Vb4M9XrT8sR"
SESSION_MAX = 36
SCHEMA_LIMITS = "offline_client_session|255\noffline_user_session|36"
SUBJECT_ID = "00000000-0000-4000-8000-000000000003"
SUBJECT_DIGEST = hashlib.sha256(SUBJECT_ID.encode()).hexdigest()


def login_response(*, omit=(), response_session=True, header=None, response_fields=None, **overrides):
    claims = {"iss": "http://127.0.0.1:8080/realms/fixture-realm", "azp": "fixture-login", "sub": SUBJECT_ID,
              "preferred_username": "fixture-subject", "realm_access": {"roles": ["fixture-access"]}, "sid": SESSION_ID,
              **overrides}
    for field in omit:
        claims.pop(field, None)
    parts = [base64.urlsafe_b64encode(json.dumps(value).encode()).decode().rstrip("=")
             for value in (header if header is not None else {"alg": "RS256", "typ": "JWT"}, claims)]
    signature = base64.urlsafe_b64encode(bytes(range(256))).decode().rstrip("=")
    response = {"access_token": ".".join([*parts, signature]), "token_type": "Bearer", "scope": "openid profile"}
    if response_session:
        response["session_state"] = SESSION_ID
    response.update(response_fields or {})
    return json.dumps(response)


class RealmPhysicalRestoreTests(unittest.TestCase):
    def test_complete_observations_pass(self):
        verify_authority(observations())

    def test_missing_duplicate_unexpected_and_malformed_observations_fail(self):
        lines = [f"{category}|1|{'a' * 64}" for category in CATEGORIES]
        for broken in (lines[:-1], lines + lines[:1], lines + [f"raw|0|{'a' * 64}"], lines + ["bad"]):
            with self.subTest(broken=broken), self.assertRaises(RuntimeError):
                read_observation("\n".join(broken))

    def test_missing_restriction_session_or_historical_match_fails(self):
        for phase, category in (("target", "session"), ("current", "authorization"), ("current", "enabled"),
                                ("current", "session"), ("logout", "session"), ("logout", "enabled"), ("restored", "role")):
            with self.subTest(phase=phase, category=category), self.assertRaises(RuntimeError):
                states = observations()
                reference = "current" if phase == "logout" and category == "enabled" else "base" if phase == "target" else "target"
                states[phase][1][category] = "9" * 64 if phase == "restored" else states[reference][1][category]
                verify_authority(states)
        states = observations()
        states["target"][0]["session"] = 0
        with self.assertRaises(RuntimeError):
            verify_authority(states)

    def test_login_token_contains_effective_role_and_matching_session(self):
        expected = hashlib.sha256(SESSION_ID.encode()).hexdigest()
        # Direct grants can omit profile claims or expose session_state only in
        # the response. Every accepted shape remains subject and session bound.
        for response in (login_response(), login_response(omit=("preferred_username",)),
                         login_response(omit=("sid",)), login_response(response_session=False),
                         login_response(omit=("sid",), response_session=False, session_state=SESSION_ID)):
            self.assertEqual(granted_session_digest(response, SUBJECT_DIGEST, SESSION_MAX), expected)
        opaque = "local-user:fixture-opaque"
        self.assertEqual(granted_session_digest(login_response(sub=opaque), hashlib.sha256(opaque.encode()).hexdigest(), SESSION_MAX), expected)

    def test_login_diagnostics_name_fields_without_values(self):
        cases = (
            (login_response(omit=("sub",)), "Missing fixture login claims field sub"),
            (login_response(sub="other-private-subject"), "Unexpected fixture login claims field sub"),
            (login_response(sub=1), "Invalid fixture login claims field sub"),
            (login_response(omit=("iss",)), "Missing fixture login claims field iss"),
            (login_response(iss="wrong-realm"), "Unexpected fixture login claims field iss"),
            (login_response(omit=("azp",)), "Missing fixture login claims field azp"),
            (login_response(azp="wrong-client"), "Unexpected fixture login claims field azp"),
            (login_response(preferred_username="wrong-user"), "Unexpected fixture login claims field preferred_username"),
            (login_response(omit=("realm_access",)), "Missing fixture login claims field realm_access"),
            (login_response(realm_access={}), "Missing fixture login claims field realm_access.roles"),
            (login_response(realm_access={"roles": "fixture-access"}), "Invalid fixture login claims field realm_access.roles"),
            (login_response(realm_access={"roles": []}), "Missing fixture role in login claims field realm_access.roles"),
            (login_response(sid=1), "Invalid fixture login claims field sid"),
            (login_response(omit=("sid",), response_session=False), "Missing fixture login session fields sid/session_state"),
            (login_response(response_fields={"session_state": OTHER_SESSION}), "Conflicting fixture login session fields sid/session_state"),
            (login_response(response_fields={"session_state": None}), "Invalid fixture login response field session_state"),
            (login_response(header={}), "Missing fixture login header field alg"),
            (login_response(header={"alg": "unexpected"}), "Unexpected fixture login header field alg"),
            ("invalid response", "Invalid fixture login response JSON"),
            ("[]", "Invalid fixture login response object"),
            ("{}", "Missing fixture login response field access_token"),
            (login_response(response_fields={"access_token": "private-token"}), "Invalid fixture login response field access_token framing"),
            (login_response(response_fields={"access_token": "a.e30.sig"}), "Invalid fixture login token header encoding"),
            (login_response(response_fields={"access_token": "e30.a.sig"}), "Invalid fixture login token claims encoding"),
        )
        for response, diagnostic in cases:
            with self.subTest(diagnostic=diagnostic), self.assertRaises(RuntimeError) as failure:
                granted_session_digest(response, SUBJECT_DIGEST, SESSION_MAX)
            self.assertEqual(str(failure.exception), diagnostic)
            self.assertIsNone(failure.exception.__cause__)

    def test_duplicate_json_members_are_rejected_recursively(self):
        response_text = login_response()
        response = json.loads(response_text)
        parts = response["access_token"].split(".")
        header, claims = [base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)).decode() for part in parts[:2]]

        def duplicate_member(text, member):
            return text[:-1] + ", " + member + "}"

        def replace_part(index, text):
            segments = list(parts)
            segments[index] = base64.urlsafe_b64encode(text.encode()).decode().rstrip("=")
            return json.dumps({**response, "access_token": ".".join(segments)})

        nested_roles = claims.replace('"roles": ["fixture-access"]', '"roles": [], "roles": ["fixture-access"]')
        self.assertNotEqual(nested_roles, claims)
        cases = (
            ("response", duplicate_member(response_text, '"access_token": "private-value"')),
            ("response", duplicate_member(response_text, '"session_state": "private-value"')),
            ("response", duplicate_member(response_text, '"extra": [{"private-key": 1, "private-key": 2}]')),
            ("token header", replace_part(0, duplicate_member(header, '"alg": "private-value"'))),
            ("token header", replace_part(0, duplicate_member(header, '"extra": {"private-key": 1, "private-key": 2}'))),
            ("token claims", replace_part(1, duplicate_member(claims, '"sub": "private-value"'))),
            ("token claims", replace_part(1, duplicate_member(claims, r'"\u0073ub": "private-value"'))),
            ("token claims", replace_part(1, duplicate_member(claims, '"sid": "private-value"'))),
            ("token claims", replace_part(1, nested_roles)),
            ("token claims", replace_part(1, duplicate_member(claims, '"extra": [{"private-key": 1, "private-key": 2}]'))),
        )
        for stage, candidate in cases:
            with self.subTest(stage=stage), self.assertRaises(RuntimeError) as failure:
                granted_session_digest(candidate, SUBJECT_DIGEST, SESSION_MAX)
            self.assertEqual(str(failure.exception), f"Duplicate fixture login {stage} JSON member")
            self.assertIsNone(failure.exception.__cause__)

    def test_signature_requires_nonempty_canonical_base64url(self):
        response = json.loads(login_response())
        parts = response["access_token"].split(".")
        # One-character lengths, padding, non-URL alphabet, empty data and
        # nonzero trailing pad bits must all fail before accepting any claims.
        for signature in ("", "a", "fixture-signature", "AA=", "A+", "A/", "AB", "AA "):
            with self.subTest(signature_case=len(signature)), self.assertRaises(RuntimeError) as failure:
                candidate = json.dumps({**response, "access_token": ".".join([*parts[:2], signature])})
                granted_session_digest(candidate, SUBJECT_DIGEST, SESSION_MAX)
            self.assertEqual(str(failure.exception), "Invalid fixture login token signature encoding")
            self.assertIsNone(failure.exception.__cause__)
        expected = hashlib.sha256(SESSION_ID.encode()).hexdigest()
        self.assertEqual(granted_session_digest(json.dumps(response), SUBJECT_DIGEST, SESSION_MAX), expected)

    def test_session_limits_use_both_native_columns(self):
        with closing(sqlite3.connect(":memory:")) as db:
            db.executescript("""
                ATTACH DATABASE ':memory:' AS information_schema;
                CREATE TABLE information_schema.columns (table_schema, table_name, column_name, data_type, character_maximum_length);
                INSERT INTO information_schema.columns VALUES
                  ('public', 'offline_client_session', 'user_session_id', 'character varying', 255),
                  ('public', 'offline_user_session', 'user_session_id', 'character varying', 36),
                  ('other', 'offline_user_session', 'user_session_id', 'character varying', 1),
                  ('public', 'offline_user_session', 'offline_flag', 'character varying', 1);
            """)
            def limit_output():
                return "\n".join("|".join("" if value is None else str(value) for value in row)
                                 for row in db.execute(SESSION_ID_LIMIT_SQL))
            self.assertEqual(limit_output(), SCHEMA_LIMITS)
            self.assertEqual(read_session_id_limit(limit_output()), SESSION_MAX)
            db.execute("UPDATE information_schema.columns SET data_type='text' WHERE table_schema='public' "
                       "AND table_name='offline_user_session' AND column_name='user_session_id'")
            with self.assertRaisesRegex(RuntimeError, "Invalid fixture session identifier column limits"):
                read_session_id_limit(limit_output())
        for invalid in (None, "", "offline_user_session|36", "offline_client_session|36\noffline_client_session|36",
                        "offline_client_session|0\noffline_user_session|36", "offline_client_session|\noffline_user_session|36",
                        SCHEMA_LIMITS + "\noffline_user_session|36", "offline_client_session|unknown\noffline_user_session|36"):
            with self.subTest(invalid_schema=True), self.assertRaisesRegex(RuntimeError, "Invalid fixture session identifier column limits"):
                read_session_id_limit(invalid)
        self.assertEqual(read_session_id_limit("offline_client_session|12\noffline_user_session|36"), 12)

    def test_opaque_session_encoding_respects_character_bounds_without_normalization(self):
        for identifier in (SESSION_ID, "A" * SESSION_MAX, "😀" * SESSION_MAX, "é", "e\u0301", " A_b-9 "):
            candidate = login_response(sid=identifier, response_fields={"session_state": identifier})
            self.assertEqual(granted_session_digest(candidate, SUBJECT_DIGEST, SESSION_MAX),
                             hashlib.sha256(identifier.encode("utf-8")).hexdigest())
        for invalid in ("", None, 12, True, [], {}, "\x00", "\ud800", "a" * (SESSION_MAX + 1), "😀" * (SESSION_MAX + 1)):
            cases = (
                (login_response(sid=invalid), "Invalid fixture login claims field sid"),
                (login_response(omit=("sid",), session_state=invalid), "Invalid fixture login claims field session_state"),
                (login_response(response_fields={"session_state": invalid}), "Invalid fixture login response field session_state"),
            )
            for candidate, diagnostic in cases:
                with self.subTest(diagnostic=diagnostic), self.assertRaises(RuntimeError) as failure:
                    granted_session_digest(candidate, SUBJECT_DIGEST, SESSION_MAX)
                self.assertEqual(str(failure.exception), diagnostic)
                self.assertIsNone(failure.exception.__cause__)
        for sid, state in ((SESSION_ID, SESSION_ID.lower()), ("é", "e\u0301"), (SESSION_ID, SESSION_ID + " ")):
            with self.assertRaisesRegex(RuntimeError, "Conflicting fixture login session fields sid/session_state"):
                granted_session_digest(login_response(sid=sid, response_fields={"session_state": state}), SUBJECT_DIGEST, SESSION_MAX)
        with self.assertRaisesRegex(RuntimeError, "Conflicting fixture login session fields sid/session_state"):
            granted_session_digest(login_response(session_state=OTHER_SESSION), SUBJECT_DIGEST, SESSION_MAX)
        for invalid_limit in (0, -1, True, None, "36"):
            with self.assertRaisesRegex(RuntimeError, "Invalid fixture session identifier column limits"):
                granted_session_digest(login_response(), SUBJECT_DIGEST, invalid_limit)

    def test_fixture_login_requests_oidc_profile_and_uses_authoritative_subject(self):
        fixture = Fixture(["docker"], {})
        response = login_response(omit=("preferred_username", "sid"))
        with patch.object(fixture, "run", side_effect=[SCHEMA_LIMITS, response, SCHEMA_LIMITS, response]) as run:
            self.assertEqual(fixture.login(SUBJECT_DIGEST), hashlib.sha256(SESSION_ID.encode()).hexdigest())
            self.assertEqual(run.call_args_list[0].kwargs["data"], SESSION_ID_LIMIT_SQL)
            self.assertEqual(run.call_args_list[1].kwargs["data"], TOKEN_LOGIN)
            self.assertIn("scope=openid%20profile", TOKEN_LOGIN)
            with self.assertRaisesRegex(RuntimeError, "Unexpected fixture login claims field sub"):
                fixture.login("0" * 64)
        with patch.object(fixture, "run", return_value="offline_client_session|5\noffline_user_session|36") as run:
            run.side_effect = [run.return_value, response]
            with self.assertRaisesRegex(RuntimeError, "Invalid fixture login response field session_state"):
                fixture.login(SUBJECT_DIGEST)
        with patch.object(fixture, "run", return_value="offline_user_session|36") as run:
            with self.assertRaisesRegex(RuntimeError, "Invalid fixture session identifier column limits"):
                fixture.login(SUBJECT_DIGEST)
            run.assert_called_once()  # No token endpoint access with unknown schema bounds.

    def test_session_selection_rejects_missing_wrong_and_offline_clients(self):
        # Exercise the actual portable CTE predicates against minimal in-memory
        # tables. The pinned provider run still qualifies the PostgreSQL schema.
        ctes = OBSERVATION.read_text().split("), evidence(category, value) AS (", 1)[0] + ")"
        with closing(sqlite3.connect(":memory:")) as db:
            db.executescript("""
                CREATE TABLE realm (id, name);
                CREATE TABLE user_entity (id, username, enabled, realm_id);
                CREATE TABLE client (id, realm_id, client_id);
                CREATE TABLE keycloak_role (id, name, realm_id, client_role);
                CREATE TABLE user_role_mapping (user_id, role_id);
                CREATE TABLE offline_user_session (user_session_id, offline_flag, user_id, realm_id);
                CREATE TABLE offline_client_session (user_session_id, offline_flag, client_id);
                INSERT INTO realm VALUES ('realm', 'fixture-realm'), ('other-realm', 'other');
                INSERT INTO user_entity VALUES ('user', 'fixture-subject', 1, 'realm');
                INSERT INTO client VALUES ('right', 'realm', 'fixture-login'), ('wrong', 'realm', 'other'),
                                          ('other', 'other-realm', 'fixture-login');
            """)
            for user_flag, client, client_flag, expected in (
                ("0", "right", "0", (1, 1, 1, 1, 1, 1)), ("0", None, None, (0, 0, 0, 0, 1, 1)),
                ("0", "wrong", "0", (1, 0, 0, 0, 1, 1)), ("0", "other", "0", (1, 0, 0, 0, 1, 1)),
                ("1", "right", "1", (1, 0, 0, 1, 0, 1)), ("0", "right", "1", (1, 0, 0, 1, 1, 1)),
            ):
                with self.subTest(user_flag=user_flag, client=client, client_flag=client_flag):
                    db.execute("DELETE FROM offline_client_session")
                    db.execute("DELETE FROM offline_user_session")
                    db.execute("INSERT INTO offline_user_session VALUES (?, ?, 'user', 'realm')", (SESSION_ID, user_flag))
                    if client is not None:
                        db.execute("INSERT INTO offline_client_session VALUES (?, ?, ?)", (SESSION_ID, client_flag, client))
                    counts = db.execute(ctes + " SELECT (SELECT count(*) FROM client_records), "
                                        "(SELECT count(*) FROM client_sessions), (SELECT count(user_session_id) FROM client_sessions), "
                                        "(SELECT count(*) FROM login_client_records), "
                                        "(SELECT count(*) FROM online_sessions), (SELECT count(*) FROM sessions)").fetchone()
                    self.assertEqual(counts, expected)
                    states = observations()
                    states["target"][0].update(zip(SESSION_CATEGORIES, counts))
                    if counts == (1, 1, 1, 1, 1, 1):
                        verify_authority(states)
                        evidence_ctes = OBSERVATION.read_text().split("SELECT c.category, count(e.value)", 1)[0]
                        evidence_ctes = evidence_ctes.replace("jsonb_build_array", "json_array").replace("::text", "")
                        projections = db.execute(evidence_ctes + " SELECT category, value FROM evidence "
                                                 "WHERE category IN ('online_session', 'client_session_id')").fetchall()
                        fingerprints = {category: hashlib.sha256(value.encode("utf-8")).hexdigest() for category, value in projections}
                        token_digest = granted_session_digest(login_response(), SUBJECT_DIGEST, SESSION_MAX)
                        self.assertEqual(fingerprints, {"online_session": token_digest, "client_session_id": token_digest})
                    else:
                        with self.assertRaisesRegex(RuntimeError, "Unexpected target realm counts"):
                            verify_authority(states)

            db.execute("DELETE FROM offline_client_session")
            db.execute("DELETE FROM offline_user_session")
            db.execute("INSERT INTO offline_user_session VALUES (?, '0', 'user', 'realm')", (SESSION_ID,))
            db.execute("INSERT INTO offline_client_session VALUES (?, '0', 'right')", (SESSION_ID.lower(),))
            mismatch = db.execute(ctes + " SELECT (SELECT count(*) FROM online_sessions), "
                                  "(SELECT count(*) FROM client_sessions), (SELECT count(*) FROM login_client_records)").fetchone()
            self.assertEqual(mismatch, (1, 0, 1))
            for flag in ("0", "1"):
                with self.subTest(orphan_flag=flag):
                    db.execute("DELETE FROM offline_client_session")
                    db.execute("INSERT INTO offline_client_session VALUES (?, ?, 'right')", (SESSION_ID, flag))
                    db.execute("DELETE FROM offline_user_session")
                    counts = db.execute(ctes + " SELECT (SELECT count(*) FROM client_records), "
                                        "(SELECT count(*) FROM client_sessions), (SELECT count(user_session_id) FROM client_sessions), "
                                        "(SELECT count(*) FROM login_client_records), "
                                        "(SELECT count(*) FROM online_sessions), (SELECT count(*) FROM sessions)").fetchone()
                    self.assertEqual(counts, (0, 0, 0, 1, 0, 0))
                    state = observations()
                    state["logout"][0].update(zip(SESSION_CATEGORIES, counts))
                    with self.assertRaisesRegex(RuntimeError, "Unexpected logout realm counts"):
                        verify_authority(state)
            db.execute("DELETE FROM offline_client_session")
            self.assertEqual(db.execute(ctes + " SELECT count(*) FROM login_client_records").fetchone(), (0,))

    def test_unknown_or_stale_acceptance_fails_the_fixture(self):
        states = observations()
        for accepted in (None, states["current"][1]):
            def broken_gate(restored, current):
                if current != accepted:
                    require_current_state(restored, current)

            with self.subTest(accepted=accepted), patch("verify_realm_physical_restore.require_current_state", side_effect=broken_gate), \
                    self.assertRaisesRegex(RuntimeError, "authority was accepted"):
                verify_authority(states)

    def test_pinned_commands_share_only_private_loopback(self):
        docker = ["docker", "--host", "unix:///fixture/docker.sock"]
        postgres = postgres_command(docker, "pg-fixture")
        keycloak = keycloak_command(docker, "kc-fixture", "pg-fixture")
        for command, image, network in ((postgres, POSTGRES_IMAGE, "none"), (keycloak, KEYCLOAK_IMAGE, "container:pg-fixture")):
            self.assertEqual(command[command.index("--network") + 1], network)
            self.assertEqual(command[command.index("--pull") + 1], "never")
            self.assertIn(image, command)
            for flag in ("--privileged", "--volume", "--mount", "-p", "--publish"):
                self.assertNotIn(flag, command)
        self.assertIn("--http-host=127.0.0.1", keycloak)
        self.assertIn(KEYCLOAK_ENTRYPOINT, keycloak)
        self.assertIn(f"sleep {KEYCLOAK_LIFETIME}; kill -KILL", KEYCLOAK_ENTRYPOINT)
        self.assertIn("KC_DB_URL=jdbc:postgresql://127.0.0.1:5432/keycloak", keycloak)

    def test_provider_watchdog_terminates_its_own_process_without_launcher(self):
        script = KEYCLOAK_ENTRYPOINT.replace('/opt/keycloak/bin/kc.sh "$@"', "sleep 60").replace(
            f"sleep {KEYCLOAK_LIFETIME};", "sleep 0.05;")
        result = subprocess.run(["/bin/sh", "-c", script], capture_output=True, timeout=3)
        self.assertNotEqual(result.returncode, 0)

    def test_provider_is_removed_before_restore_and_gate(self):
        fixture = Fixture(["docker"], {})
        state = observations()
        events = []
        with patch.object(fixture, "run"), patch.object(fixture, "wait_admin"), \
                patch.object(fixture, "admin", side_effect=lambda _, script: events.append(script)), \
                patch.object(fixture, "login", return_value=state["target"][1]["online_session"]) as login, \
                patch.object(fixture, "physical", side_effect=lambda phase: events.append(phase) or
                             "target=0/ABC later=0/DEF targetWAL=" + "1" * 24 + " laterWAL=" + "2" * 24 +
                             " timeline=1 replay=paused native-system-identity=matched"), \
                patch.object(fixture, "wait_observation", side_effect=lambda phase: events.append(phase) or state[phase]), \
                patch.object(fixture, "checkpoint", side_effect=lambda phase: state[phase]), \
                patch.object(fixture, "observe", side_effect=lambda *, restored=False: state["restored" if restored else "current"]), \
                patch("verify_realm_physical_restore.cleanup_container", side_effect=lambda *_: events.append("provider removed")), \
                patch("verify_realm_physical_restore.verify_authority", side_effect=lambda _: events.append("gate")):
            fixture.qualify()
            login.assert_called_once_with(state["base"][1]["subject_id"])
        self.assertEqual(events, ["init", ANY, "base", "base", GRANT, LOGOUT, "logout", RESTRICT,
                                  "provider removed", "restore", "gate"])

    def test_unrelated_token_session_stops_before_logout(self):
        for category, diagnostic in (("online_session", "Target user session"), ("client_session_id", "Target client session")):
            with self.subTest(category=category):
                fixture = Fixture(["docker"], {})
                state = observations()
                token_digest = state["target"][1]["online_session"]
                state["target"][1][category] = "9" * 64
                with patch.object(fixture, "run"), patch.object(fixture, "wait_admin"), patch.object(fixture, "physical"), \
                        patch.object(fixture, "admin") as admin, \
                        patch.object(fixture, "login", return_value=token_digest), \
                        patch.object(fixture, "checkpoint", return_value=state["target"]), \
                        patch.object(fixture, "wait_observation", return_value=state["base"]):
                    with self.assertRaisesRegex(RuntimeError, diagnostic + " does not match issued access token"):
                        fixture.qualify()
                self.assertNotIn(LOGOUT, [call.args[1] for call in admin.call_args_list])
                with self.assertRaisesRegex(RuntimeError, "Target user and client session identifiers disagree"):
                    verify_authority(state)

    def test_changed_subject_after_login_stops_before_logout(self):
        fixture = Fixture(["docker"], {})
        state = observations()
        state["target"][1]["subject_id"] = "9" * 64
        with patch.object(fixture, "run"), patch.object(fixture, "wait_admin"), patch.object(fixture, "physical"), \
                patch.object(fixture, "admin") as admin, \
                patch.object(fixture, "login", return_value=state["target"][1]["online_session"]), \
                patch.object(fixture, "checkpoint", return_value=state["target"]), \
                patch.object(fixture, "wait_observation", return_value=state["base"]):
            with self.assertRaisesRegex(RuntimeError, "Target subject identity changed during login"):
                fixture.qualify()
        self.assertNotIn(LOGOUT, [call.args[1] for call in admin.call_args_list])

    def test_ineffective_logout_stops_before_disabling_subject(self):
        state = observations()
        orphan = (dict(state["logout"][0]), dict(state["logout"][1]))
        orphan[0]["login_client_record"] = 1
        orphan[1]["login_client_record"] = state["target"][1]["login_client_record"]
        for pending in (state["target"], orphan):
            with self.subTest(orphan_only=pending == orphan):
                fixture = Fixture(["docker"], {})
                with patch.object(fixture, "run"), patch.object(fixture, "wait_admin"), patch.object(fixture, "physical"), \
                        patch.object(fixture, "admin") as admin, \
                        patch.object(fixture, "login", return_value=state["target"][1]["online_session"]), \
                        patch.object(fixture, "checkpoint", return_value=state["target"]), \
                        patch.object(fixture, "observe", side_effect=[state["base"], pending]), \
                        patch("verify_realm_physical_restore.time.monotonic", side_effect=[0, 0, 31]):
                    with self.assertRaisesRegex(RuntimeError, "logout state did not converge"):
                        fixture.qualify()
                self.assertIn(LOGOUT, [call.args[1] for call in admin.call_args_list])
                self.assertNotIn(RESTRICT, [call.args[1] for call in admin.call_args_list])

    def test_replaced_login_client_stops_before_disabling_subject(self):
        fixture = Fixture(["docker"], {})
        state = observations()
        state["logout"][1]["login_client"] = "9" * 64
        with patch.object(fixture, "run"), patch.object(fixture, "wait_admin"), patch.object(fixture, "physical"), \
                patch.object(fixture, "admin") as admin, \
                patch.object(fixture, "login", return_value=state["target"][1]["online_session"]), \
                patch.object(fixture, "checkpoint", return_value=state["target"]), \
                patch.object(fixture, "wait_observation", side_effect=[state["base"], state["logout"]]):
            with self.assertRaisesRegex(RuntimeError, "login client changed during logout"):
                fixture.qualify()
        self.assertIn(LOGOUT, [call.args[1] for call in admin.call_args_list])
        self.assertNotIn(RESTRICT, [call.args[1] for call in admin.call_args_list])

    def test_interrupt_and_termination_cleanup_restore_signal_handlers(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(sig=sig):
                original = signal.getsignal(sig)
                fixture = Fixture(["docker"], {})
                with patch.object(fixture, "qualify", side_effect=lambda: signal.raise_signal(sig)), \
                        patch.object(fixture, "cleanup", side_effect=lambda: signal.raise_signal(sig)) as cleanup:
                    with self.assertRaisesRegex(FixtureInterrupted, "fixture interrupted"):
                        run_fixture(fixture)
                    cleanup.assert_called_once_with()
                self.assertEqual(signal.getsignal(sig), original)

    def test_signal_during_readiness_subprocess_cancels_without_retry(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(sig=sig):
                fixture = Fixture(["docker"], {})
                with patch.object(fixture, "qualify", side_effect=fixture.wait_admin), \
                        patch("verify_realm_physical_restore.subprocess.run", side_effect=lambda *_a, **_kw: signal.raise_signal(sig)) as run, \
                        patch("verify_realm_physical_restore.time.sleep") as sleep, \
                        patch.object(fixture, "cleanup") as cleanup:
                    with self.assertRaisesRegex(FixtureInterrupted, "fixture interrupted"):
                        run_fixture(fixture)
                    run.assert_called_once()
                    sleep.assert_not_called()
                    cleanup.assert_called_once_with()

    def test_checkpoint_rejects_changes_across_named_target(self):
        fixture = Fixture(["docker"], {})
        state = observations()
        with patch.object(fixture, "wait_observation", return_value=state["target"]), \
                patch.object(fixture, "physical") as physical, \
                patch.object(fixture, "observe", return_value=state["current"]):
            with self.assertRaisesRegex(RuntimeError, "changed across target"):
                fixture.checkpoint("target")
        physical.assert_called_once_with("target")

    def test_provider_failure_does_not_surface_raw_output(self):
        fixture = Fixture(["docker"], {})
        result = subprocess.CompletedProcess([], 1, "private output", "private error")
        with patch("verify_realm_physical_restore.subprocess.run", return_value=result):
            with self.assertRaisesRegex(FixtureFailure, r"^provider failed \(exit 1\)$"):
                fixture.run(["docker"], "provider")

    def test_cleanup_attempts_both_owned_containers_on_failure(self):
        fixture = Fixture(["docker"], {})
        with patch("verify_realm_physical_restore.cleanup_container", side_effect=[RuntimeError("cleanup"), None]) as cleanup:
            with self.assertRaises(RuntimeError):
                fixture.cleanup()
        self.assertEqual([call.args[-1] for call in cleanup.call_args_list], [fixture.keycloak, fixture.postgres])


if __name__ == "__main__":
    unittest.main()
