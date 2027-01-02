# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Execution of the production evidence query on synthetic rows in PostgreSQL 18.7.

The server job of Build and Test runs it. Elsewhere set TROVE_RECOVERY_POSTGRES_BIN
or TROVE_RECOVERY_POSTGRES_DOCKER=1; without either, the PostgreSQL cases are skipped.
The test starts its own disposable Unix-socket-only cluster and never connects to an
existing database. Docker mode uses the existing cached pinned image without networking. The schema is the relevant column/type subset of the server
migrations; malformed ledger states deliberately bypass application constraints.
"""

import base64
from copy import deepcopy
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from types import SimpleNamespace
from uuid import UUID, uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from recovery_artifacts import Refusal, collect  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "validator"))
from verify_process_restart import POSTGRES_IMAGE  # noqa: E402


BIN = os.environ.get('TROVE_RECOVERY_POSTGRES_BIN')
DOCKER = os.environ.get('TROVE_RECOVERY_POSTGRES_DOCKER') == '1'
VERSION = '180007'
DOCKER_START = """
umask 077
mkdir /tmp/trove-pg /tmp/trove-socket
initdb -D /tmp/trove-pg -U fixture_owner --auth=trust --no-locale --encoding=UTF8 >/dev/null
exec postgres -D /tmp/trove-pg -h '' -k /tmp/trove-socket -p 5432 -c unix_socket_permissions=0700
"""

SCHEMA = '''
CREATE TABLE studies (id uuid PRIMARY KEY, group_id uuid NOT NULL);
CREATE TABLE enrollments (id uuid PRIMARY KEY, study_id uuid NOT NULL);
CREATE TABLE stored_artifacts (id uuid PRIMARY KEY, owner_id uuid, purpose text, digest text, byte_count bigint,
    study_id uuid, group_id uuid, participant_id uuid, source_binding_id uuid, state text,
    cleanup_after timestamptz, last_deleted_at timestamptz);
CREATE TABLE enrollment_consents (id uuid PRIMARY KEY, enrollment_id uuid, artifact_id uuid, evidence_digest text,
    evidence_key text, revision bigint, presentation_proof jsonb);
CREATE TABLE published_studies (id uuid PRIMARY KEY, study_id uuid, artifact_id uuid, bundle_digest text,
    bundle_key text, revision bigint, task_plan jsonb);
CREATE TABLE task_sessions (id uuid PRIMARY KEY, task_id text, evidence text);
CREATE TABLE task_occurrences (id text PRIMARY KEY, enrollment_id uuid, publication_id uuid, assigned_version bigint, projection text);
CREATE TABLE task_completions (id uuid PRIMARY KEY, task_id text, session_id uuid, response_artifact_id uuid, receipt text);
CREATE TABLE source_bindings (id uuid PRIMARY KEY, participant_id uuid);
CREATE TABLE recording_transfers (id uuid PRIMARY KEY, source_id uuid, declaration text, declaration_sha256 text);
CREATE TABLE recording_transfer_attempts (artifact_id uuid PRIMARY KEY, transfer_row_id uuid);
CREATE TABLE recording_transfer_receipts (artifact_id uuid PRIMARY KEY, stored_sha256 text, stored_byte_count bigint,
    verified_at timestamptz, expires_at timestamptz);
CREATE TABLE clinical_events (id uuid PRIMARY KEY, source_id uuid, raw_bytes bytea, raw_sha256 text, target_intent text);
CREATE TABLE clinical_event_nodes (id uuid PRIMARY KEY, event_id uuid, source_id uuid, full_url text, ordinal bigint, resource_type text);
CREATE TABLE clinical_recording_attachments (node_id uuid PRIMARY KEY, artifact_id uuid, attachment_path text, content_evidence text);
CREATE TABLE study_export_files (id uuid PRIMARY KEY);
'''


def uid(value):
    return str(UUID(int=value + 0xabcdef))


def canonical(value):
    return json.dumps(value, separators=(',', ':'), sort_keys=True, ensure_ascii=False)


def literal(value):
    if value is None:
        return 'NULL'
    if isinstance(value, int):
        return str(value)
    return "'" + value.replace("'", "''") + "'"


def insert(table, *values):
    return f"INSERT INTO {table} VALUES ({','.join(map(literal, values))});"


def digest(value):
    return hashlib.sha256(value).hexdigest()


def docker_start_arguments(name, volumes):
    # The image's declared volumes must also be ephemeral. Refuse unexpected paths.
    allowed = {'/var/lib/postgresql', '/var/lib/postgresql/data'}
    if not set(volumes) <= allowed:
        raise RuntimeError('Unexpected PostgreSQL image volume')
    arguments = ['run', '--detach', '--rm', '--pull=never', '--network=none', '--read-only',
                 '--memory', '512m', '--cpus', '1', '--pids-limit', '128', '--name', name, '--user', 'postgres',
                 '--tmpfs', '/tmp:rw,nosuid,nodev,size=256m,mode=1777']
    for path in sorted(volumes):
        arguments.extend(['--tmpfs', path + ':rw,nosuid,nodev,size=16m'])
    return arguments + ['--entrypoint', '/bin/sh', POSTGRES_IMAGE, '-ec',
                        'exec timeout -k 10 600 /bin/sh -ec "$1"', 'fixture', DOCKER_START]


class NativeFixtureIsolationTests(unittest.TestCase):
    def test_docker_mode_has_only_ephemeral_local_resources_and_pinned_image(self):
        arguments = docker_start_arguments('owned-fixture', {'/var/lib/postgresql': {}, '/var/lib/postgresql/data': {}})
        for option in ('--pull=never', '--network=none', '--rm', '--read-only'):
            self.assertIn(option, arguments)
        self.assertEqual(arguments[arguments.index('--name') + 1], 'owned-fixture')
        self.assertIn(POSTGRES_IMAGE, arguments)
        self.assertIn('@sha256:', POSTGRES_IMAGE)
        self.assertNotIn('--publish', arguments)
        self.assertNotIn('--volume', arguments)
        self.assertIn('exec timeout -k 10 600 /bin/sh -ec "$1"', arguments)
        self.assertIn("-h '' -k /tmp/trove-socket", DOCKER_START)
        self.assertEqual(VERSION, '180007')
        with self.assertRaises(RuntimeError):
            docker_start_arguments('owned-fixture', {'/unexpected-volume': {}})

    def test_docker_lifecycle_uses_local_socket_and_removes_exact_owned_id(self):
        container = 'a' * 64
        replies = [SimpleNamespace(stdout='unix:///tmp/fixture.sock', returncode=0, stderr=''),
                   SimpleNamespace(stdout='{"/var/lib/postgresql":{}}', returncode=0, stderr=''),
                   SimpleNamespace(stdout=container, returncode=0, stderr=''),
                   SimpleNamespace(stdout='', returncode=0, stderr=''),
                   SimpleNamespace(stdout='', returncode=0, stderr='')]
        with patch.object(NativeArtifactSQLTests, 'environment', {}, create=True), \
                patch.object(NativeArtifactSQLTests, 'process', side_effect=replies) as process, \
                patch.object(NativeArtifactSQLTests, 'addClassCleanup') as cleanup:
            NativeArtifactSQLTests.start_docker()
            NativeArtifactSQLTests.stop_docker()
            commands = [call.args[0] for call in process.call_args_list]
            self.assertEqual(commands[0][:3], ['docker', 'context', 'inspect'])
            self.assertTrue(all(command[:3] == ['docker', '--host', 'unix:///tmp/fixture.sock'] for command in commands[1:]))
            self.assertEqual(commands[-1][3:], ['rm', '--force', '--volumes', container])
            cleanup.assert_called_once_with(NativeArtifactSQLTests.stop_docker)
        with patch.object(NativeArtifactSQLTests, 'environment', {'DOCKER_HOST': 'tcp://fixture.invalid:2375'}, create=True), \
                patch.object(NativeArtifactSQLTests, 'process') as process:
            with self.assertRaisesRegex(RuntimeError, 'local Unix Docker endpoint'):
                NativeArtifactSQLTests.start_docker()
            process.assert_not_called()


@unittest.skipUnless(BIN or DOCKER, 'set TROVE_RECOVERY_POSTGRES_BIN or TROVE_RECOVERY_POSTGRES_DOCKER=1')
class NativeArtifactSQLTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if BIN and DOCKER:
            raise RuntimeError('Choose one native PostgreSQL fixture mode')
        cls.environment = {key: value for key, value in os.environ.items() if not key.startswith('PG')}
        cls.environment['LC_ALL'] = 'C'
        if DOCKER:
            cls.start_docker()
        else:
            cls.start_host()
        if cls.sql("SELECT current_setting('server_version_num');") != VERSION:
            raise RuntimeError('Native artifact test requires PostgreSQL 18.7')
        cls.sql(SCHEMA)

    @classmethod
    def start_host(cls):
        cls.directory = tempfile.TemporaryDirectory(prefix='trove-artifact-sql-')
        cls.addClassCleanup(cls.directory.cleanup)
        cls.root = Path(cls.directory.name)
        cls.data = cls.root / 'data'
        cls.socket = cls.root / 'socket'
        cls.socket.mkdir(mode=0o700)
        cls.bin = Path(BIN).resolve()
        cls.run_host('initdb', '-D', str(cls.data), '-U', 'fixture_owner', '--auth=trust', '--no-locale', '--encoding=UTF8')
        cls.run_host('pg_ctl', '-D', str(cls.data), '-l', str(cls.root / 'postgres.log'),
                     '-o', f"-h '' -k {cls.socket} -p 5432", '-w', 'start')
        cls.addClassCleanup(cls.run_host, 'pg_ctl', '-D', str(cls.data), '-m', 'fast', '-w', 'stop')

    @classmethod
    def process(cls, arguments, *, input_text=None, timeout=90, check=True):
        result = subprocess.run(arguments, input=input_text, env=cls.environment,
                                text=True, capture_output=True, timeout=timeout, check=False)
        if check and result.returncode:
            # Never emit query payloads or raw server diagnostics.
            error = RuntimeError('Native fixture command failed')
            state = re.search(r'^ERROR:  ([0-9A-Z]{5})$', result.stderr, re.MULTILINE)
            error.sqlstate = state[1] if state else None
            raise error
        return result

    @classmethod
    def run_host(cls, command, *arguments, input_text=None):
        return cls.process([str(cls.bin / command), *arguments], input_text=input_text).stdout.strip()

    @classmethod
    def docker(cls, *arguments, **options):
        return cls.process(['docker', '--host', cls.docker_host, *arguments], **options)

    @classmethod
    def start_docker(cls):
        # Resolve the selected context locally and use only an explicit Unix socket.
        context, host = cls.environment.get('DOCKER_CONTEXT'), cls.environment.get('DOCKER_HOST')
        if not host or context:
            command = ['docker', 'context', 'inspect', '--format', '{{.Endpoints.docker.Host}}']
            if context:
                command.append(context)
            host = cls.process(command, timeout=15).stdout.strip()
        if not host.startswith('unix:///'):
            raise RuntimeError('Native fixture requires a local Unix Docker endpoint')
        cls.docker_host = host
        cls.environment.pop('DOCKER_CONTEXT', None)
        cls.environment.pop('DOCKER_HOST', None)
        volumes = json.loads(cls.docker('image', 'inspect', '--format', '{{json .Config.Volumes}}',
                                        POSTGRES_IMAGE, timeout=15).stdout) or {}
        name = 'trove-artifact-sql-' + uuid4().hex
        container = cls.docker(*docker_start_arguments(name, volumes), timeout=30).stdout.strip()
        if not re.fullmatch(r'[0-9a-f]{64}', container):
            raise RuntimeError('Unexpected native fixture container identity')
        cls.container = container
        cls.addClassCleanup(cls.stop_docker)
        deadline = time.monotonic() + 45
        while time.monotonic() < deadline:
            result = cls.docker('exec', container, 'pg_isready', '-h', '/tmp/trove-socket', '-p', '5432',
                                '-U', 'fixture_owner', '-d', 'postgres', '-t', '2', timeout=5, check=False)
            if result.returncode == 0:
                return
            time.sleep(0.5)
        raise RuntimeError('Native fixture PostgreSQL did not become ready')

    @classmethod
    def stop_docker(cls):
        result = cls.docker('rm', '--force', '--volumes', cls.container, timeout=20, check=False)
        if result.returncode and 'No such container' not in result.stderr:
            raise RuntimeError('Could not remove owned native fixture container')

    @classmethod
    def sql(cls, statement):
        arguments = ['psql', '-XAtq', '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=sqlstate',
                     '-h', '/tmp/trove-socket' if DOCKER else str(cls.socket), '-p', '5432',
                     '-U', 'fixture_owner', '-d', 'postgres']
        if DOCKER:
            return cls.docker('exec', '-i', cls.container, *arguments, input_text=statement).stdout.strip()
        return cls.run_host(*arguments, input_text=statement)

    def setUp(self):
        self.sql('TRUNCATE ' + ', '.join(line.split()[2] for line in SCHEMA.splitlines() if line.startswith('CREATE TABLE')) + ';')
        self.study, self.group, self.enrollment, self.consent, self.publication = map(uid, range(1, 6))
        self.component, self.schedule, self.session, self.completion = map(uid, range(6, 10))
        consent_artifact, publication_artifact, response_artifact, self.recording = map(uid, range(10, 14))
        user, source, transfer, self.node, event = map(uid, range(14, 19))
        self.user, self.source, self.transfer, self.event = user, source, transfer, event
        self.payload = (b'timestamp,latitude,longitude,altitude,horizontalAccuracy,verticalAccuracy,speed,speedAccuracy,course,courseAccuracy\n'
                        b'1800000000,37.4,-122.2,30,5,3,2,0.5,90,10\n'
                        b'1800000060,37.5,-122.3,31,5,3,2,0.5,90,10\n')
        payload_size = len(self.payload)
        sha = digest(self.payload)
        questionnaire = digest(b'synthetic questionnaire')
        subject = {'system': f'urn:trove:study:{self.study}:participants', 'value': self.enrollment}
        window = {'start': 821692800, 'end': 821692860}
        task = 'synthetic-task'
        plan = {'schedules': [{'schedule': {'id': self.schedule, 'componentId': self.component},
                               'language': 'en', 'administrationLanguages': ['en'], 'questionnaireSHA256': questionnaire}]}
        projection = {'id': task, 'enrollmentId': self.enrollment, 'publicationId': self.publication, 'artifactId': publication_artifact,
                      'bundleSha256': sha, 'revision': 1, 'componentId': self.component, 'scheduleId': self.schedule,
                      'language': 'en', 'sha256': questionnaire, 'version': 1}
        self.session_data = {'instrument': {'studyID': self.study.upper(), 'publicationID': self.publication.upper(),
                            'artifactID': publication_artifact.upper(), 'componentID': self.component.upper(),
                            'revision': 1, 'baseLanguage': 'en', 'sha256': questionnaire}, 'consentID': self.consent.upper(),
                             'assignmentVersion': 1, 'language': 'en', 'subjectIdentifier': subject, 'window': window}
        self.receipt = {'id': self.completion, 'taskId': task, 'sessionId': self.session, 'consentId': self.consent,
                        'revision': 1, 'questionnaireSHA256': questionnaire, 'responseSHA256': sha, 'language': 'en',
                        'subjectIdentifier': subject, 'performanceWindow': window}
        key = lambda directory, owner, artifact: f'artifacts/{directory}/{owner.upper()}/{artifact.upper()}'
        statements = [insert('studies', self.study, self.group), insert('enrollments', self.enrollment, self.study)]
        for artifact, owner, purpose in ((consent_artifact, self.enrollment, 'consent'),
                                         (publication_artifact, self.study, 'publication'),
                                         (response_artifact, self.enrollment, 'taskResponse')):
            statements.append(insert('stored_artifacts', artifact, owner, purpose, sha, payload_size, self.study, self.group,
                                     None, None, 'retained', None, None))
        statements += [insert('enrollment_consents', self.consent, self.enrollment, consent_artifact, sha,
                              key('consents', self.enrollment, consent_artifact), 1, canonical({'presentationID': self.publication.upper()})),
                       insert('published_studies', self.publication, self.study, publication_artifact, sha,
                              key('publications', self.study, publication_artifact), 1, canonical(plan)),
                       insert('task_sessions', self.session, task, canonical(self.session_data)),
                       insert('task_occurrences', task, self.enrollment, self.publication, 1, canonical(projection)),
                       insert('task_completions', self.completion, task, self.session, response_artifact, canonical(self.receipt))]
        self.full_url = 'urn:uuid:' + self.node
        self.path = 'recordings/route.csv'
        profile = 'https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-recording-document'
        self.targets = [{'consentId': self.consent, 'outputFullUrls': [self.full_url]}]
        self.declaration = {'attachmentPath': self.path, 'content': {'encoding': 'identity', 'sourceByteCount': payload_size,
                            'sourceSHA256': sha, 'storedByteCount': payload_size, 'storedSHA256': sha}, 'effectiveAt': 821692800,
                            'effectiveEnd': 821692860, 'format': 'location-track-samples', 'outputFullURL': self.full_url,
                            'profile': profile, 'targetIntent': canonical(self.targets),
                            'version': 1}
        declaration = canonical(self.declaration)
        self.content = {'attachmentSHA1': base64.b64encode(hashlib.sha1(self.payload).digest()).decode(),
                        'first': 821692800, 'last': 821692860}
        self.document = {'resourceType': 'DocumentReference', 'meta': {'profile': [profile]},
                    'extension': [{'url': 'https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-source-type',
                                   'valueCode': 'HKWorkoutRouteTypeIdentifier'}], 'content': [{'format': {
            'system': 'https://grovealliance.org/fhir/mobile/CodeSystem/grove-payload-format', 'code': 'location-track-samples'},
            'attachment': {'url': self.path, 'size': payload_size, 'hash': self.content['attachmentSHA1'], 'contentType': 'text/csv'}}]}
        raw = canonical({'resourceType': 'Bundle', 'entry': [{'fullUrl': self.full_url, 'resource': self.document}]}).encode()
        statements += [insert('source_bindings', source, user),
                       insert('stored_artifacts', self.recording, user, 'recording', sha, payload_size, None, None, user, source, 'retained', None, None),
                       insert('recording_transfers', transfer, source, declaration, digest(declaration.encode())),
                       insert('recording_transfer_attempts', self.recording, transfer),
                       insert('recording_transfer_receipts', self.recording, sha, payload_size, '2026-01-01', '2026-01-02'),
                       insert('clinical_events', event, source, '\\x' + raw.hex(), digest(raw), canonical(self.targets)),
                       insert('clinical_event_nodes', self.node, event, source, self.full_url, 0, 'DocumentReference'),
                       insert('clinical_recording_attachments', self.node, self.recording, self.path, canonical(self.content))]
        self.sql('\n'.join(statements))

    def test_actual_query_accepts_all_four_and_recording_reuse(self):
        self.assertEqual(len(collect(self.sql)), 4)
        self.sql(f"INSERT INTO clinical_events SELECT '{uid(50)}', source_id, raw_bytes, raw_sha256, target_intent FROM clinical_events;"
                 f"INSERT INTO clinical_event_nodes SELECT '{uid(51)}', '{uid(50)}', source_id, full_url, ordinal, resource_type FROM clinical_event_nodes;"
                 f"INSERT INTO clinical_recording_attachments SELECT '{uid(51)}', artifact_id, attachment_path, content_evidence FROM clinical_recording_attachments;")
        self.assertEqual(len(collect(self.sql)), 4)

    def test_native_duplicate_nonrecording_references_refuse(self):
        duplicate = uid(100)
        for table, statement in (
                ('enrollment_consents', f"SELECT '{duplicate}', enrollment_id, artifact_id, evidence_digest, evidence_key, revision, presentation_proof FROM enrollment_consents"),
                ('published_studies', f"SELECT '{duplicate}', study_id, artifact_id, bundle_digest, bundle_key, revision, task_plan FROM published_studies"),
                ('task_completions', f"SELECT '{duplicate}', task_id, session_id, response_artifact_id, "
                 f"jsonb_set(receipt::jsonb, '{{id}}', to_jsonb('{duplicate}'::text))::text FROM task_completions")):
            with self.subTest(table=table):
                self.sql(f"INSERT INTO {table} {statement}")
                with self.assertRaisesRegex(Refusal, 'Duplicate accepted non-recording'):
                    collect(self.sql)
                self.sql(f"DELETE FROM {table} WHERE id='{duplicate}'")
        self.assertEqual(len(collect(self.sql)), 4)

    def test_task_receipt_and_authoritative_relationships_fail_closed(self):
        for key, value in (('consentId', uid(100)), ('revision', 2), ('questionnaireSHA256', '1' * 64), ('language', 'de')):
            with self.subTest(key=key):
                self.sql('UPDATE task_completions SET receipt=' + literal(canonical(dict(self.receipt, **{key: value}))))
                with self.assertRaises(Refusal):
                    collect(self.sql)
        self.sql('UPDATE task_completions SET receipt=' + literal(canonical(self.receipt)))
        self.sql('UPDATE enrollment_consents SET enrollment_id=' + literal(uid(100)))
        with self.assertRaises(Refusal):
            collect(self.sql)
        self.sql('UPDATE enrollment_consents SET enrollment_id=' + literal(self.enrollment))
        self.sql('UPDATE enrollment_consents SET presentation_proof=' + literal(canonical({'presentationID': uid(100)})))
        with self.assertRaises(Refusal):
            collect(self.sql)
        self.sql('UPDATE enrollment_consents SET presentation_proof=' + literal(canonical({'presentationID': self.publication})))
        self.sql("UPDATE published_studies SET task_plan='{" + '"schedules":[]' + "}'::jsonb")
        with self.assertRaises(Refusal):
            collect(self.sql)

    def test_matching_forged_task_subjects_refuse(self):
        for subject in ({'system': f'urn:trove:study:{uid(99)}:participants', 'value': self.enrollment},
                        {'system': f'urn:trove:study:{self.study}:participants', 'value': uid(99)}):
            with self.subTest():
                self.sql('UPDATE task_sessions SET evidence=' + literal(canonical(dict(self.session_data, subjectIdentifier=subject)))
                         + '; UPDATE task_completions SET receipt=' + literal(canonical(dict(self.receipt, subjectIdentifier=subject))))
                with self.assertRaises(Refusal):
                    collect(self.sql)
        self.sql('UPDATE task_sessions SET evidence=' + literal(canonical(self.session_data))
                 + '; UPDATE task_completions SET receipt=' + literal(canonical(self.receipt)))
        self.assertEqual(len(collect(self.sql)), 4)

    def test_recording_targets_are_exact_projection_of_accepted_event(self):
        other_output = 'urn:uuid:' + uid(90)
        other_consent = uid(91)
        valid = [{'consentId': self.consent, 'outputFullUrls': sorted([self.full_url, other_output])},
                 {'consentId': other_consent, 'outputFullUrls': [other_output]}]
        self.sql('UPDATE clinical_events SET target_intent=' + literal(canonical(valid)))
        self.assertEqual(len(collect(self.sql)), 4)
        for targets in ([{'consentId': self.consent, 'outputFullUrls': [other_output]}],
                        [{'consentId': other_consent, 'outputFullUrls': [self.full_url]}],
                        self.targets + [{'consentId': other_consent, 'outputFullUrls': [self.full_url]}],
                        self.targets + self.targets,
                        [{'consentId': self.consent, 'outputFullUrls': [self.full_url, self.full_url]}]):
            with self.subTest():
                self.sql('UPDATE clinical_events SET target_intent=' + literal(canonical(targets)))
                with self.assertRaises(Refusal):
                    collect(self.sql)
        self.sql('UPDATE clinical_events SET target_intent=' + literal(canonical(self.targets)))
        declaration = canonical(dict(self.declaration, targetIntent=canonical([
            {'consentId': other_consent, 'outputFullUrls': [self.full_url]}])))
        self.sql('UPDATE recording_transfers SET declaration=' + literal(declaration)
                 + ', declaration_sha256=' + literal(digest(declaration.encode())))
        with self.assertRaises(Refusal):
            collect(self.sql)

    def replace_document(self, document):
        self.replace_event_entries([{'fullUrl': self.full_url, 'resource': document}])

    def replace_event_entries(self, entries):
        raw = canonical({'resourceType': 'Bundle', 'entry': entries}).encode()
        self.sql('UPDATE clinical_events SET raw_bytes=' + literal('\\x' + raw.hex())
                 + ', raw_sha256=' + literal(digest(raw)))

    def test_recording_requires_unique_event_output_address(self):
        entry = {'fullUrl': self.full_url, 'resource': self.document}
        other = {'fullUrl': 'urn:uuid:' + uid(92), 'resource': {'resourceType': 'Device'}}
        self.replace_event_entries([entry, other])
        self.assertEqual(len(collect(self.sql)), 4)
        # Both byte sequences have valid recomputed event digests and the first
        # entry still matches the retained node's ordinal and media evidence.
        for duplicate in (entry, dict(other, fullUrl=self.full_url)):
            with self.subTest():
                self.replace_event_entries([entry, duplicate])
                with self.assertRaisesRegex(Refusal, 'Dangling or non-retained accepted artifact reference'):
                    collect(self.sql)
        self.replace_event_entries([entry])
        self.assertEqual(len(collect(self.sql)), 4)

    def test_recording_media_and_unambiguous_source_extension(self):
        for media in (None, 'application/octet-stream', 'text/csv; charset=utf-8'):
            document = deepcopy(self.document)
            attachment = document['content'][0]['attachment']
            if media is None:
                del attachment['contentType']
            else:
                attachment['contentType'] = media
            self.replace_document(document)
            with self.subTest(media=media), self.assertRaises(Refusal):
                collect(self.sql)
        source = self.document['extension'][0]
        for extensions in ([], [source, source], [source, dict(source, valueCode='wrong')],
                           [dict(source, valueCode='HKDataTypeIdentifierHeartbeatSeries')],
                           [dict(source, valueString='unexpected')], [dict(source, extension=[{'url': 'nested', 'valueCode': 'x'}])],
                           [source, {'url': 'https://grovealliance.org/fhir/sensorkit/StructureDefinition/sensorkit-source-type', 'valueCode': 'sensor'}],
                           [source, {'url': 'https://grovealliance.org/fhir/providers/StructureDefinition/provider', 'valueCode': 'provider'}],
                           [source, {'url': 'https://grovealliance.org/fhir/providers/StructureDefinition/provider-source-type', 'valueCode': 'provider/type'}]):
            with self.subTest():
                self.replace_document(dict(self.document, extension=extensions))
                with self.assertRaises(Refusal):
                    collect(self.sql)
        self.replace_document(dict(self.document, extension=[source, {'url': 'urn:fixture:unrelated', 'valueCode': 'other'}]))
        self.assertEqual(len(collect(self.sql)), 4)

    def test_recording_evidence_and_canonical_declaration_fail_closed(self):
        for value in ('malformed', canonical(dict(self.content, attachmentSHA1='A' * 27 + '=')),
                      canonical(dict(self.content, first=821692799)), canonical(dict(self.content, first=821692801)),
                      canonical(dict(self.content, rows={})),
                      canonical(dict(self.content, last='bad'))):
            with self.subTest():
                self.sql('UPDATE clinical_recording_attachments SET content_evidence=' + literal(value))
                with self.assertRaises(Refusal):
                    collect(self.sql)
        self.sql('UPDATE clinical_recording_attachments SET content_evidence=' + literal(canonical(self.content)))
        for value in (' ' + canonical(self.declaration), canonical(dict(self.declaration, version=2)),
                      canonical(dict(self.declaration, content=dict(self.declaration['content'], encoding='gzip'))),
                      canonical(dict(self.declaration, content=dict(self.declaration['content'], sourceByteCount=len(self.payload) + 1))),
                      canonical(dict(self.declaration, targetIntent='[]'))):
            with self.subTest():
                self.sql('UPDATE recording_transfers SET declaration=' + literal(value)
                         + ', declaration_sha256=' + literal(digest(value.encode())))
                with self.assertRaises(Refusal):
                    collect(self.sql)

    def test_native_filtered_completed_export_is_refused_even_for_privileged_reader(self):
        self.sql('INSERT INTO public.study_export_files VALUES (' + literal(uid(100)) + ')')
        self.sql("""
            CREATE ROLE fixture_artifact_reader NOLOGIN;
            GRANT USAGE ON SCHEMA public TO fixture_artifact_reader;
            GRANT SELECT ON ALL TABLES IN SCHEMA public TO fixture_artifact_reader;
            ALTER TABLE public.study_export_files ENABLE ROW LEVEL SECURITY;
            CREATE POLICY fixture_hide_exports ON public.study_export_files FOR SELECT USING (false);
        """)
        try:
            self.assertEqual(self.sql('SET ROLE fixture_artifact_reader; SELECT count(*) FROM public.study_export_files;'), '0')
            for adapter in (self.sql, lambda statement: self.sql('SET ROLE fixture_artifact_reader;\n' + statement)):
                with self.assertRaisesRegex(Refusal, 'SQLSTATE P0001$'):
                    collect(adapter)
        finally:
            self.sql("""
                DROP POLICY fixture_hide_exports ON public.study_export_files;
                ALTER TABLE public.study_export_files DISABLE ROW LEVEL SECURITY;
                DROP OWNED BY fixture_artifact_reader;
                DROP ROLE fixture_artifact_reader;
            """)
        with self.assertRaisesRegex(Refusal, 'Completed study export'):
            collect(self.sql)

    def test_native_refuses_dubious_catalog_relations_before_reading(self):
        cases = (
            ('ALTER TABLE public.stored_artifacts ENABLE ROW LEVEL SECURITY',
             'ALTER TABLE public.stored_artifacts DISABLE ROW LEVEL SECURITY'),
            ('ALTER TABLE public.study_export_files FORCE ROW LEVEL SECURITY',
             'ALTER TABLE public.study_export_files NO FORCE ROW LEVEL SECURITY'),
            ('ALTER TABLE public.study_export_files SET UNLOGGED', 'ALTER TABLE public.study_export_files SET LOGGED'),
            ('CREATE TABLE public.fixture_export_child () INHERITS (public.study_export_files)', 'DROP TABLE public.fixture_export_child'),
            ('CREATE TABLE public.fixture_export_parent (id uuid); ALTER TABLE public.study_export_files INHERIT public.fixture_export_parent',
             'ALTER TABLE public.study_export_files NO INHERIT public.fixture_export_parent; DROP TABLE public.fixture_export_parent'),
            ('ALTER TABLE public.study_export_files RENAME TO fixture_original_exports; '
             'CREATE VIEW public.study_export_files AS SELECT id FROM public.fixture_original_exports WHERE false',
             'DROP VIEW public.study_export_files; ALTER TABLE public.fixture_original_exports RENAME TO study_export_files'),
        )
        for index, (setup, cleanup) in enumerate(cases):
            with self.subTest(case=index):
                self.sql(setup)
                try:
                    with self.assertRaisesRegex(Refusal, 'SQLSTATE P0001$'):
                        collect(self.sql)
                finally:
                    self.sql(cleanup)
        self.assertEqual(len(collect(self.sql)), 4)

    def test_native_catalog_only_path_excludes_more_specific_public_operator(self):
        # A public exact name[] overload wins over the catalog polymorphic
        # operator even if pg_catalog comes first in a multi-schema path.
        self.sql("""
            CREATE FUNCTION public.fixture_shadowed_name_array_ne(pg_catalog.name[], pg_catalog.name[])
            RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT true $$;
            CREATE OPERATOR public.<> (FUNCTION = public.fixture_shadowed_name_array_ne,
                LEFTARG = pg_catalog.name[], RIGHTARG = pg_catalog.name[]);
        """)
        try:
            probe = self.sql("""
                SET search_path = pg_catalog, public;
                SELECT ARRAY['pg_catalog', 'public']::pg_catalog.name[] <> ARRAY['pg_catalog', 'public']::pg_catalog.name[];
            """)
            self.assertEqual(probe, 't')  # The synthetic overload is actually reachable.

            def shadowed(statement):
                return self.sql('SET search_path = pg_catalog, public;\n' + statement)

            self.assertEqual(len(collect(shadowed)), 4)
            self.sql('INSERT INTO public.study_export_files VALUES (' + literal(uid(100)) + ')')
            with self.assertRaisesRegex(Refusal, 'Completed study export'):
                collect(shadowed)
        finally:
            self.sql("""
                DROP OPERATOR public.<> (pg_catalog.name[], pg_catalog.name[]);
                DROP FUNCTION public.fixture_shadowed_name_array_ne(pg_catalog.name[], pg_catalog.name[]);
            """)

    def test_native_refuses_temporary_shadow_even_with_catalog_first_path(self):
        def shadowed(statement):
            return self.sql('CREATE TEMP TABLE study_export_files (id uuid);\n' + statement)
        with self.assertRaisesRegex(Refusal, 'SQLSTATE P0001$'):
            collect(shadowed)
        self.assertEqual(len(collect(self.sql)), 4)

    def test_native_row_limit_and_completed_export_refusal(self):
        self.sql('INSERT INTO study_export_files VALUES (' + literal(uid(100)) + ')')
        with self.assertRaisesRegex(Refusal, 'Completed study export'):
            collect(self.sql)
        self.sql('DELETE FROM study_export_files; INSERT INTO stored_artifacts (id) SELECT gen_random_uuid() FROM generate_series(1, 10001);')
        with self.assertRaisesRegex(Refusal, 'SQL limits'):
            collect(self.sql)


if __name__ == '__main__':
    unittest.main()
