# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

from dataclasses import replace
from datetime import datetime, timezone
import hashlib
from io import BytesIO
import json
import re
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock
from uuid import UUID

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from recovery_artifacts import BackupTarget, VersionBinding, collect, verify_backup_versions  # noqa: E402
from recovery_checkpoint import ObjectRef, Refusal, Scope  # noqa: E402
from recovery_inventory import BackupInventory, VersionObservation  # noqa: E402


PAYLOAD = b"synthetic retained bytes"
SHA = hashlib.sha256(PAYLOAD).hexdigest()
NOW = datetime(2026, 1, 1, tzinfo=timezone.utc)
BUCKET = "trove-dev-backups-fixture"


def identifier(number):
    return str(UUID(int=number + 0xabcdef))


def snapshot():
    rows, refs = [], []
    for index, (purpose, directory) in enumerate((('consent', 'consents'), ('publication', 'publications'),
            ('taskResponse', 'task-responses'), ('recording', 'recordings'))):
        owner = identifier(10 + index)
        study = identifier(20) if purpose != 'recording' else None
        if purpose == 'publication':
            owner = study
        row = dict(id=identifier(index), owner_id=owner, purpose=purpose, digest=SHA, byte_count=len(PAYLOAD),
                   study_id=study, group_id=identifier(21) if study else None,
                   participant_id=owner if not study else None, source_binding_id=identifier(22) if not study else None,
                   state='retained', cleanup_after=None, last_deleted_at=None)
        rows.append(row)
        binding = {name: row[name] for name in ('owner_id', 'purpose', 'digest', 'study_id', 'group_id',
                                               'participant_id', 'source_binding_id')}
        refs.append(dict(binding, artifact_id=row['id'], valid=True,
                         key=f"artifacts/{directory}/{owner.upper()}/{row['id'].upper()}"
                         if purpose in ('consent', 'publication') else None,
                         byte_count=len(PAYLOAD) if purpose == 'recording' else None))
    for index, state in enumerate(('staging', 'ready', 'discarding'), 50):
        rows.append(dict(rows[0], id=identifier(index), state=state, cleanup_after='synthetic',
                         last_deleted_at='synthetic' if state == 'discarding' else None))
    return dict(registry=rows, references=refs, completed_exports=0)


class ArtifactEvidenceTests(unittest.TestCase):
    def test_database_closure_includes_four_purposes_and_excludes_unaccepted_rows(self):
        data = snapshot()
        query = Mock(return_value=json.dumps(data))
        closure = collect(query)
        self.assertEqual(len(closure), 4)
        self.assertEqual({item.content.content_type for item in closure},
                         {'application/pdf', 'application/zip', 'application/fhir+json', 'application/octet-stream'})
        self.assertEqual({item.logical_key for item in closure if item.content.content_type == 'application/pdf'},
                         {data['references'][0]['key']})
        self.assertIn('BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY', query.call_args.args[0])
        self.assertIn('FROM public.stored_artifacts', query.call_args.args[0])
        self.assertIn('FROM public.study_export_files', query.call_args.args[0])

    def test_snapshot_guards_every_public_source_before_any_data_read(self):
        query = Path(__file__).resolve().parents[1] / 'recovery_artifacts.sql'
        sql = query.read_text()
        guard_start = sql.index('DO $artifact_snapshot_guard$')
        guard_end = sql.index('$artifact_snapshot_guard$;', guard_start)
        guard = sql[guard_start:guard_end]
        sources = set(re.findall(r'\bpublic\.([a-z_][a-z_0-9]*)', sql))
        inspected = set(re.findall(r"\('([a-z_][a-z_0-9]*)'\)", guard.split("FROM (VALUES", 1)[1].split(") AS required", 1)[0]))
        self.assertEqual(sources, inspected)
        self.assertIn('study_export_files', inspected)
        self.assertLess(sql.index('SET LOCAL search_path = pg_catalog;'), guard_start)
        self.assertLess(sql.index('SET LOCAL row_security = off'), guard_start)
        self.assertLess(guard_end, sql.index('WITH registry AS MATERIALIZED'))
        for predicate in ("c.relkind <> 'r'", "c.relpersistence <> 'p'", 'c.relrowsecurity', 'c.relforcerowsecurity',
                          'i.inhrelid = c.oid OR i.inhparent = c.oid', 'pg_my_temp_schema() <> 0',
                          "ARRAY['pg_catalog']::pg_catalog.name[]"):
            self.assertIn(predicate, guard)

    def test_corrupt_registry_and_reference_refuse(self):
        def mutations(data):
            return (
                lambda: data['registry'][0].update(state='unknown'),
                lambda: data['registry'][0].update(state='ready'),
                lambda: data['registry'][0].update(last_deleted_at='synthetic'),
                lambda: data['registry'][0].update(byte_count=0),
                lambda: data['registry'][3].update(owner_id=identifier(99)),
                lambda: data['registry'].append(data['registry'][0]),
                lambda: data['references'].pop(),
                lambda: data['references'][0].update(artifact_id=identifier(99)),
                lambda: data['references'][0].update(owner_id=identifier(99)),
                lambda: data['references'][0].update(group_id=identifier(99)),
                lambda: data['references'][0].update(key=None),
                lambda: data['references'][0].update(digest='0' * 64),
                lambda: data['references'][2].update(valid=False),
                lambda: data['references'][3].update(source_binding_id=identifier(99)),
                lambda: data['references'][3].update(byte_count=None),
                lambda: data.update(completed_exports=1),
                lambda: data.pop('references'),
            )
        for index in range(len(mutations(snapshot()))):
            data = snapshot()
            mutations(data)[index]()
            with self.subTest(index=index), self.assertRaises(Refusal):
                collect(lambda _: json.dumps(data))

    def test_nonrecording_artifacts_are_single_use_but_recordings_can_be_reused(self):
        for index in range(3):
            data = snapshot()
            data['references'].append(dict(data['references'][index]))
            with self.subTest(index=index), self.assertRaisesRegex(Refusal, 'Duplicate accepted non-recording'):
                collect(lambda _: json.dumps(data))
        data = snapshot()
        before = collect(lambda _: json.dumps(data))
        data['references'].append(dict(data['references'][3]))
        self.assertEqual(before, collect(lambda _: json.dumps(data)))
        data['references'][-1]['source_binding_id'] = identifier(99)
        with self.assertRaises(Refusal):
            collect(lambda _: json.dumps(data))

    def test_bounded_snapshot_refuses_truncated_or_oversized_results(self):
        from unittest.mock import patch
        with self.assertRaisesRegex(Refusal, 'exceeds SQL limits'):
            collect(lambda _: '{"limit_exceeded": true}')
        with patch('recovery_artifacts.MAX_SNAPSHOT_ROWS', 2), self.assertRaisesRegex(Refusal, 'row limit'):
            collect(lambda _: json.dumps(snapshot()))
        with patch('recovery_artifacts.MAX_SNAPSHOT_BYTES', 10), self.assertRaisesRegex(Refusal, 'byte limit'):
            collect(lambda _: json.dumps(snapshot()))

    def test_malformed_snapshot_and_query_errors_do_not_expose_payload(self):
        for response in ('{"registry": [], "registry": [], "references": [], "completed_exports": 0}',
                         "private malformed contents"):
            with self.assertRaises(Refusal) as error:
                collect(lambda _: response)
            self.assertNotIn("private", str(error.exception))
        with self.assertRaises(Refusal) as error:
            collect(Mock(side_effect=ValueError("private diagnostic")))
        self.assertNotIn("private", str(error.exception))

    def setUp(self):
        self.required = collect(lambda _: json.dumps(snapshot()))
        self.target = BackupTarget(Scope(identifier(70), identifier(71)), 'dev', '111122223333', 'us-west-2', BUCKET)
        self.rows, self.bindings = [], []
        self.contents = {}
        for index, item in enumerate(self.required):
            ref = ObjectRef(BUCKET, 'artifacts/' + item.logical_key, f'v{index}')
            self.rows.append(VersionObservation(ref, NOW, False, False, len(PAYLOAD)))
            self.bindings.append(VersionBinding(self.target.scope, item.logical_key, item.owner, ref))
            self.contents[ref] = item.content
            # Newer unrelated/tampered copies must never be selected by key alone.
            self.rows.append(VersionObservation(replace(ref, version_id=f'new{index}'), NOW, True, False, len(PAYLOAD)))
        self.inventory = BackupInventory('dev', self.target.account, self.target.region, BUCKET, tuple(self.rows), ())
        self.streams = []
        self.client = Mock()
        self.override = {}
        self.payload = PAYLOAD
        self.client.get_object.side_effect = self.read

    def read(self, Bucket, Key, VersionId, ExpectedBucketOwner):
        self.assertEqual(ExpectedBucketOwner, self.target.account)
        content = self.contents[ObjectRef(Bucket, Key, VersionId)]
        body = BytesIO(self.payload)
        self.streams.append(body)
        return dict(Body=body, VersionId=VersionId, ContentLength=content.size, LastModified=NOW,
                    ContentType=content.content_type, Metadata={}) | self.override

    def verify(self, bindings=None, inventory=None):
        return verify_backup_versions(self.required, self.target.scope, self.target,
                                      tuple(self.bindings) if bindings is None else bindings,
                                      self.inventory if inventory is None else inventory, self.client)

    def test_reads_exact_noncurrent_versions_only(self):
        evidence = self.verify()
        self.assertEqual({item.ref for item in evidence}, {item.ref for item in self.bindings})
        self.assertEqual(self.client.get_object.call_count, 4)
        self.assertTrue(all(stream.closed for stream in self.streams))
        self.assertEqual(set(self.client.method_calls[i][0] for i in range(4)), {'get_object'})

    def test_binding_mismatch_does_not_read_unowned_or_wrong_generation(self):
        original = tuple(self.bindings)
        first = original[0]
        for bindings in (original[1:], original + (first,),
                         (replace(first, logical_key='unowned'),) + original[1:],
                         (replace(first, owner='wrong'),) + original[1:],
                         (replace(first, scope=replace(first.scope, generation=identifier(72))),) + original[1:],
                         (replace(first, ref=replace(first.ref, key='other')),) + original[1:],
                         (replace(first, ref=replace(first.ref, version_id='null')),) + original[1:]):
            with self.subTest(), self.assertRaises(Refusal):
                self.verify(bindings=bindings)
            self.client.get_object.assert_not_called()
        with self.assertRaises(Refusal):
            self.verify(inventory=replace(self.inventory, account='222233334444'))
        with self.assertRaises(Refusal):
            verify_backup_versions(self.required, replace(self.target.scope, generation=identifier(73)),
                                   self.target, original, self.inventory, self.client)
        self.client.get_object.assert_not_called()

    def test_required_version_missing_or_deleted_refuses(self):
        for rows in (self.rows[1:], [replace(self.rows[0], delete_marker=True, size=None), *self.rows[1:]]):
            with self.subTest(), self.assertRaises(Refusal):
                self.verify(inventory=replace(self.inventory, versions=tuple(rows)))
            self.client.get_object.assert_not_called()

    def test_readback_tamper_and_metadata_refuse_and_close_stream(self):
        for change in ({'VersionId': 'wrong'}, {'LastModified': None}, {'ContentLength': 1},
                       {'ContentType': 'text/plain'}, {'Metadata': {'private': 'redacted'}}, {'MissingMeta': 1}):
            self.override = change
            with self.subTest(change=change), self.assertRaises(Refusal) as error:
                self.verify()
            self.assertNotIn('redacted', str(error.exception))
            self.assertTrue(self.streams[-1].closed)
        self.override = {}
        for self.payload in (b'x' * len(PAYLOAD), PAYLOAD[:-1], PAYLOAD + b'x'):
            with self.assertRaises(Refusal):
                self.verify()
            self.assertTrue(self.streams[-1].closed)


if __name__ == '__main__':
    unittest.main()
