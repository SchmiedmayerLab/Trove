"""Qualify a real synthetic Keycloak realm at a closed physical recovery target."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import base64
import binascii
import hashlib
import json
from pathlib import Path
import re
import secrets
import signal
import subprocess
import tempfile
import time
import uuid

from verify_backup_restore import RecoveryStateMismatch, require_current_state
from verify_paired_physical_restore import cleanup_container, local_docker
from verify_process_restart import POSTGRES_IMAGE, require

KEYCLOAK_IMAGE = "quay.io/keycloak/keycloak:26.8.3-0@sha256:d4b6ba7b426d96b94d4b47d631d6eaa435c86a4857785491522aec92c51bc222"
SCRIPT = Path(__file__).with_name("realm_physical_restore.sh")
OBSERVATION = Path(__file__).with_name("realm_authority.sql")
SESSION_CATEGORIES = ("client_record", "client_session", "client_session_id", "login_client_record", "online_session", "session")
CATEGORIES = ("authorization", "enabled", "identity", "subject_id", "role", "login_client", *SESSION_CATEGORIES)
COUNTS = {
    "base": (0, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0),
    "target": (1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1),
    "logout": (1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0),
    "current": (0, 0, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0),
}


class FixtureFailure(RuntimeError):
    pass


class FixtureInterrupted(KeyboardInterrupt):
    """Cancellation must bypass subprocess failure conversion and readiness retries."""


def read_observation(output):
    counts, fingerprints = {}, {}
    for line in output.splitlines():
        match = re.fullmatch(r"([a-z_]+)\|([0-9]+)\|([0-9a-f]{64})", line)
        require(match is not None, "Malformed realm observation")
        category, count, digest = match.groups()
        require(category in CATEGORIES and category not in counts, "Unexpected or duplicate realm category")
        counts[category] = int(count)
        fingerprints[category] = digest
    require(set(counts) == set(CATEGORIES), "Incomplete realm observation")
    return counts, fingerprints


class DuplicateLoginMember(ValueError):
    """An ambiguous JSON object; member names and values remain private."""


def unique_login_members(pairs):
    members = dict(pairs)
    if len(members) != len(pairs):
        raise DuplicateLoginMember
    return members


def login_object(data, stage):
    try:
        # object_pairs_hook also runs on nested objects, including objects in arrays.
        value = json.loads(data, object_pairs_hook=unique_login_members)
    except DuplicateLoginMember:
        raise RuntimeError(f"Duplicate fixture login {stage} JSON member") from None
    except (TypeError, ValueError, RecursionError):
        raise RuntimeError(f"Invalid fixture login {stage} JSON") from None
    require(isinstance(value, dict), f"Invalid fixture login {stage} object")
    return value


def login_string(value, field, stage):
    require(field in value, f"Missing fixture login {stage} field {field}")
    field_value = value[field]
    require(isinstance(field_value, str) and bool(field_value), f"Invalid fixture login {stage} field {field}")
    return field_value


def token_bytes(part, stage):
    diagnostic = f"Invalid fixture login token {stage} encoding"
    require(re.fullmatch(r"[A-Za-z0-9_-]+", part) is not None, diagnostic)
    try:
        data = base64.b64decode(part + "=" * (-len(part) % 4), altchars=b"-_", validate=True)
    except (ValueError, binascii.Error):
        raise RuntimeError(diagnostic) from None
    # Reject empty data and noncanonical encodings, including nonzero pad bits.
    require(bool(data) and base64.urlsafe_b64encode(data).decode().rstrip("=") == part, diagnostic)
    return data


def token_object(part, stage):
    return login_object(token_bytes(part, stage), f"token {stage}")


SESSION_ID_LIMIT_SQL = """
SELECT table_name, character_maximum_length
FROM information_schema.columns
WHERE table_schema = 'public' AND column_name = 'user_session_id'
  AND table_name IN ('offline_user_session', 'offline_client_session')
  AND data_type = 'character varying'
ORDER BY table_name;
"""


def read_session_id_limit(output):
    # Both native columns must have a finite character limit. Read the tighter
    # bound so the same exact session identifier can be persisted in both stores.
    require(isinstance(output, str), "Invalid fixture session identifier column limits")
    match = re.fullmatch(r"offline_client_session\|([1-9][0-9]{0,8})\noffline_user_session\|([1-9][0-9]{0,8})", output)
    require(match is not None, "Invalid fixture session identifier column limits")
    return min(int(match[1]), int(match[2]))


def session_identifier(value, field, stage, maximum_characters):
    session = login_string(value, field, stage)
    diagnostic = f"Invalid fixture login {stage} field {field}"
    require(len(session) <= maximum_characters and "\x00" not in session, diagnostic)
    try:
        encoded = session.encode("utf-8", errors="strict")
    except UnicodeError:
        raise RuntimeError(diagnostic) from None
    # PostgreSQL varchar(n) bounds characters. UTF-8 requires at most four
    # bytes per character; retain the original bytes with no normalization.
    require(0 < len(encoded) <= 4 * maximum_characters, diagnostic)
    return encoded


def granted_session_digest(response, expected_subject_digest, maximum_session_characters):
    require(type(maximum_session_characters) is int and maximum_session_characters > 0,
            "Invalid fixture session identifier column limits")
    # This access token comes directly from the isolated provider. Compare the
    # opaque subject to the independently observed database identity, rather
    # than requiring an optional profile claim as the authority for the user.
    require(isinstance(response, str), "Invalid fixture login response")
    require(len(response) <= 65536, "Oversized fixture login response")
    result = login_object(response, "response")
    bearer = login_string(result, "access_token", "response")
    require(len(bearer) <= 16384, "Invalid fixture login response field access_token")
    parts = bearer.split(".")
    require(len(parts) == 3, "Invalid fixture login response field access_token framing")
    header = token_object(parts[0], "header")
    claims = token_object(parts[1], "claims")
    # Check JWT framing only; the direct isolated endpoint supplies authenticity.
    token_bytes(parts[2], "signature")
    require(login_string(header, "alg", "header") == "RS256", "Unexpected fixture login header field alg")
    require(login_string(claims, "iss", "claims") == "http://127.0.0.1:8080/realms/fixture-realm",
            "Unexpected fixture login claims field iss")
    require(login_string(claims, "azp", "claims") == "fixture-login", "Unexpected fixture login claims field azp")
    subject = login_string(claims, "sub", "claims")
    try:
        subject_bytes = subject.encode("utf-8")
    except UnicodeError:
        raise RuntimeError("Invalid fixture login claims field sub") from None
    require(len(subject_bytes) <= 512, "Invalid fixture login claims field sub")
    require(hashlib.sha256(subject_bytes).hexdigest() == expected_subject_digest, "Unexpected fixture login claims field sub")
    if "preferred_username" in claims:
        require(login_string(claims, "preferred_username", "claims") == "fixture-subject",
                "Unexpected fixture login claims field preferred_username")
    require("realm_access" in claims, "Missing fixture login claims field realm_access")
    access = claims["realm_access"]
    require(isinstance(access, dict), "Invalid fixture login claims field realm_access")
    require("roles" in access, "Missing fixture login claims field realm_access.roles")
    roles = access["roles"]
    require(isinstance(roles, list) and all(isinstance(role, str) for role in roles),
            "Invalid fixture login claims field realm_access.roles")
    require("fixture-access" in roles, "Missing fixture role in login claims field realm_access.roles")

    # Keycloak may deliver the session ID in the access-token sid or the token
    # endpoint's session_state. If both (or legacy JWT session_state) are present,
    # every value must agree, and the caller still compares it to the exact DB session.
    sessions = [session_identifier(value, field, stage, maximum_session_characters) for value, field, stage in (
        (claims, "sid", "claims"), (claims, "session_state", "claims"), (result, "session_state", "response")
    ) if field in value]
    require(bool(sessions), "Missing fixture login session fields sid/session_state")
    require(len(set(sessions)) == 1, "Conflicting fixture login session fields sid/session_state")
    return hashlib.sha256(sessions[0]).hexdigest()


def verify_authority(observations):
    for phase, expected in COUNTS.items():
        counts, _ = observations[phase]
        require(tuple(counts[category] for category in CATEGORIES) == expected, f"Unexpected {phase} realm counts")
    base, target, logout, current, restored = (observations[phase][1] for phase in ("base", "target", "logout", "current", "restored"))
    for category in ("identity", "subject_id", "role", "login_client"):
        require(base[category] == target[category] == logout[category] == current[category], f"Unstable realm {category}")
    require(target["online_session"] == target["client_session_id"], "Target user and client session identifiers disagree")
    require(target["client_record"] == target["login_client_record"], "Independent client record does not match target session")
    for category in SESSION_CATEGORIES:
        require(base[category] == logout[category] == current[category] != target[category], f"Missing {category} logout transition")
    require(base["authorization"] == current["authorization"] != target["authorization"] == logout["authorization"],
            "Missing role restriction after logout")
    require(base["enabled"] == target["enabled"] == logout["enabled"] != current["enabled"], "Missing account restriction after logout")
    require(observations["restored"][0] == observations["target"][0], "Restored realm counts differ")
    require_current_state(restored, target)
    try:
        require_current_state(restored, current)
    except RecoveryStateMismatch:
        pass
    else:
        raise RuntimeError("Stale realm authority was accepted")
    try:
        require_current_state(restored, None)
    except RecoveryStateMismatch:
        raise RuntimeError("Unknown authority was classified as stale") from None
    except RuntimeError as error:
        require("unknown" in str(error), "Unexpected unknown-authority failure")
    else:
        raise RuntimeError("Unknown realm authority was accepted")


def postgres_command(docker, name):
    return [*docker, "run", "--rm", "-d", "--name", name, "--label", f"org.trove.fixture={name}",
            "--network", "none", "--pull", "never", "--log-driver", "none", "--read-only", "--tmpfs",
            "/tmp:rw,nosuid,nodev,size=1024m,mode=1777", "--user", "postgres", "--entrypoint", "/bin/sh",
            POSTGRES_IMAGE, "-c", "sleep 1800"]


# Docker's PID 1 owns the watchdog, so a dead launcher cannot leave Keycloak
# running indefinitely. Exiting PID 1 terminates the container and its children.
KEYCLOAK_LIFETIME = 1800
KEYCLOAK_ENTRYPOINT = f"""
/opt/keycloak/bin/kc.sh "$@" &
provider=$!
(sleep {KEYCLOAK_LIFETIME}; kill -KILL "$provider" 2>/dev/null) &
watchdog=$!
trap 'kill -TERM "$provider" 2>/dev/null; exit 143' TERM INT
wait "$provider"
status=$?
kill "$watchdog" 2>/dev/null
exit "$status"
"""


def keycloak_command(docker, name, postgres):
    return [*docker, "run", "--rm", "-d", "--name", name, "--label", f"org.trove.fixture={name}",
            "--network", f"container:{postgres}", "--pull", "never", "--log-driver", "none",
            "--env", "KC_DB_PASSWORD", "--env", "KC_BOOTSTRAP_ADMIN_PASSWORD", "--env", "KC_BOOTSTRAP_ADMIN_USERNAME=fixture-admin",
            "--env", "KC_DB=postgres", "--env", "KC_DB_URL=jdbc:postgresql://127.0.0.1:5432/keycloak",
            "--env", "KC_DB_USERNAME=fixture_keycloak", "--entrypoint", "/bin/sh", KEYCLOAK_IMAGE,
            "-c", KEYCLOAK_ENTRYPOINT, "fixture", "start-dev", "--http-host=127.0.0.1", "--hostname=http://127.0.0.1:8080", "--cache=local"]


ADMIN = '''
set -eu
umask 077
admin() { /opt/keycloak/bin/kcadm.sh "$@" --config /tmp/fixture-admin.config; }
'''
LOGIN = '''
admin config credentials --server http://127.0.0.1:8080 --realm master --user fixture-admin --password "$KC_BOOTSTRAP_ADMIN_PASSWORD"
'''
SEED = '''
admin create realms -s realm=fixture-realm -s enabled=true
admin create roles -r fixture-realm -s name=fixture-access
admin create clients -r fixture-realm -s clientId=fixture-login -s enabled=true -s publicClient=true -s fullScopeAllowed=true -s directAccessGrantsEnabled=true -s standardFlowEnabled=false
admin create users -r fixture-realm -s username=fixture-subject -s enabled=true -s firstName=Fixture -s lastName=Subject -s email=fixture-subject@example.invalid -i > /tmp/fixture-user-id
admin set-password -r fixture-realm --username fixture-subject --new-password "$FIXTURE_USER_PASSWORD"
'''
GRANT = '''
admin add-roles -r fixture-realm --uusername fixture-subject --rolename fixture-access
'''
TOKEN_LOGIN = '''
set -eu
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy
wget -q -O - --post-data="grant_type=password&client_id=fixture-login&scope=openid%20profile&username=fixture-subject&password=$FIXTURE_USER_PASSWORD" \
    http://127.0.0.1:8080/realms/fixture-realm/protocol/openid-connect/token
'''
LOGOUT = '''
user_id=$(cat /tmp/fixture-user-id)
admin create "users/$user_id/logout" -r fixture-realm
'''
RESTRICT = '''
admin remove-roles -r fixture-realm --uusername fixture-subject --rolename fixture-access
user_id=$(cat /tmp/fixture-user-id)
admin update "users/$user_id" -r fixture-realm -s enabled=false
'''


class Fixture:
    def __init__(self, docker, env):
        self.docker = docker
        self.env = dict(env)
        self.env.update(FIXTURE_DB_PASSWORD=secrets.token_hex(32), KC_BOOTSTRAP_ADMIN_PASSWORD=secrets.token_hex(32),
                        FIXTURE_USER_PASSWORD=secrets.token_hex(32))
        self.env["KC_DB_PASSWORD"] = self.env["FIXTURE_DB_PASSWORD"]
        name = f"trove-realm-restore-{uuid.uuid4().hex}"
        self.postgres, self.keycloak = name + "-pg", name + "-kc"

    def run(self, command, operation, *, data=None, timeout=120):
        # Never forward provider diagnostics, arguments, raw rows or credentials.
        try:
            result = subprocess.run(command, input=data, text=True, capture_output=True, env=self.env, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired):
            raise FixtureFailure(f"{operation} could not complete") from None
        if result.returncode:
            raise FixtureFailure(f"{operation} failed (exit {result.returncode})")
        return result.stdout.strip()

    def physical(self, phase):
        return self.run([*self.docker, "exec", "-i", "--env", "FIXTURE_DB_PASSWORD", self.postgres,
                         "/bin/sh", "-s", phase], f"PostgreSQL {phase}", data=SCRIPT.read_text(), timeout=180)

    def admin(self, operation, script):
        self.run([*self.docker, "exec", "-i", "--env", "FIXTURE_USER_PASSWORD", self.keycloak, "/bin/sh", "-s"],
                 operation, data=ADMIN + script)

    def login(self, expected_subject_digest):
        maximum_session_characters = read_session_id_limit(self.query(SESSION_ID_LIMIT_SQL, "Keycloak session column limits"))
        # The PostgreSQL container already occupies the isolated loopback namespace.
        response = self.run([*self.docker, "exec", "-i", "--env", "FIXTURE_USER_PASSWORD", self.postgres,
                             "/bin/sh", "-s"], "Authenticate fixture subject", data=TOKEN_LOGIN)
        return granted_session_digest(response, expected_subject_digest, maximum_session_characters)

    def query(self, statement, operation, *, restored=False):
        socket = "/tmp/trove-realm/clone-sock" if restored else "/tmp/trove-realm/source-sock"
        return self.run([*self.docker, "exec", "-i", self.postgres, "psql", "-X", "-w", "-qAt", "-v",
                         "ON_ERROR_STOP=1", "-h", socket, "-U", "postgres", "-d", "keycloak"], operation, data=statement)

    def observe(self, *, restored=False):
        return read_observation(self.query(OBSERVATION.read_text(), "Keycloak schema observation", restored=restored))

    def wait_observation(self, phase):
        deadline = time.monotonic() + 30
        while True:
            observation = self.observe()
            if tuple(observation[0][category] for category in CATEGORIES) == COUNTS[phase]:
                return observation
            require(time.monotonic() < deadline, f"Keycloak {phase} state did not converge")
            time.sleep(1)

    def wait_admin(self):
        deadline = time.monotonic() + 180
        while True:
            try:
                self.admin("Keycloak administration readiness", LOGIN)
                return
            except FixtureFailure:
                require(time.monotonic() < deadline, "Keycloak administration did not become ready")
                time.sleep(2)

    def checkpoint(self, phase):
        before = self.wait_observation(phase)
        self.physical(phase)
        require(self.observe() == before, f"Realm state changed across {phase} restore point")
        return before

    def qualify(self):
        self.run(postgres_command(self.docker, self.postgres), "Start isolated PostgreSQL")
        self.physical("init")
        self.run(keycloak_command(self.docker, self.keycloak, self.postgres), "Start isolated Keycloak")
        self.wait_admin()
        self.admin("Seed synthetic realm", SEED)
        base = self.wait_observation("base")
        self.physical("base")
        self.admin("Add fixture role", GRANT)
        session_digest = self.login(base[1]["subject_id"])
        target = self.checkpoint("target")
        require(target[1]["subject_id"] == base[1]["subject_id"], "Target subject identity changed during login")
        require(target[1]["online_session"] == session_digest, "Target user session does not match issued access token")
        require(target[1]["client_session_id"] == session_digest, "Target client session does not match issued access token")
        require(target[1]["client_record"] == target[1]["login_client_record"], "Independent client record does not match target session")
        self.admin("Log out fixture subject", LOGOUT)
        logout = self.wait_observation("logout")
        require(target[1]["login_client"] == logout[1]["login_client"], "Fixture login client changed during logout")
        self.admin("Remove role and disable fixture subject", RESTRICT)
        current = self.checkpoint("current")
        # Remove the only source Keycloak before recovery. The recovered server
        # listens on a private Unix socket and is never promoted or served.
        cleanup_container(self.docker, self.env, self.keycloak)
        require(self.observe() == current, "Realm changed after Keycloak stopped")
        native = self.physical("restore")
        require(re.fullmatch(r"target=[0-9A-F]+/[0-9A-F]+ later=[0-9A-F]+/[0-9A-F]+ "
                             r"targetWAL=[0-9A-F]{24} laterWAL=[0-9A-F]{24} timeline=1 replay=paused native-system-identity=matched", native),
                "Malformed native recovery evidence")
        restored = self.observe(restored=True)
        observations = {"base": base, "target": target, "logout": logout, "current": current, "restored": restored}
        verify_authority(observations)
        return native, observations

    def cleanup(self):
        try:
            cleanup_container(self.docker, self.env, self.keycloak)
        finally:
            cleanup_container(self.docker, self.env, self.postgres)


def run_fixture(fixture):
    def interrupted(*_):
        raise FixtureInterrupted("Realm fixture interrupted")

    handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        for sig in handlers:
            signal.signal(sig, interrupted)
        try:
            return fixture.qualify()
        finally:
            # A second termination signal must not interrupt bounded cleanup.
            for sig in handlers:
                signal.signal(sig, signal.SIG_IGN)
            fixture.cleanup()
    finally:
        for sig, handler in handlers.items():
            signal.signal(sig, handler)


def main():
    docker, env = local_docker()
    with tempfile.TemporaryDirectory(prefix="trove-realm-docker-") as config:
        env["DOCKER_CONFIG"] = config
        fixture = Fixture(docker, env)
        native, observations = run_fixture(fixture)
    print(f"Keycloak image: {KEYCLOAK_IMAGE}\nPostgreSQL image: {POSTGRES_IMAGE}\n{native}")
    for phase, (counts, fingerprints) in observations.items():
        for category in CATEGORIES:
            print(f"{phase} {category} count={counts[category]} digest={fingerprints[category]}")
    print("PASS: historical realm recovery verified; stale and unknown authority refused; no restored service.")


if __name__ == "__main__":
    main()
