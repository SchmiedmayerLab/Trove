# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import hashlib
import json
import re
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock
from uuid import UUID

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from recovery_artifacts import Refusal, collect  # noqa: E402


PAYLOAD = b"synthetic retained bytes"
SHA = hashlib.sha256(PAYLOAD).hexdigest()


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
                lambda: (data['registry'][0].update(digest='0' * 64), data['references'][0].update(digest='0' * 64)),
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

    def test_refusal_names_the_failed_step_and_only_a_canonical_sqlstate(self):
        for code, named in (("42883", "42883"), (None, "unknown"), ("private diagnostic", "unknown"), (42883, "unknown")):
            failure = RuntimeError("private diagnostic")
            failure.sqlstate = code
            with self.subTest(code=code), self.assertRaises(Refusal) as error:
                collect(Mock(side_effect=failure))
            self.assertEqual(str(error.exception), f"recovery_artifacts.sql could not complete, SQLSTATE {named}")
        with self.assertRaises(Refusal) as error:
            collect(Mock(side_effect=ValueError("private diagnostic")))
        self.assertEqual(str(error.exception), "recovery_artifacts.sql could not complete, SQLSTATE unknown")
        with self.assertRaisesRegex(Refusal, "^recovery_artifacts.sql returned invalid JSON$"):
            collect(lambda _: "private malformed contents")
        data = snapshot()
        del data["registry"][0]["digest"]
        with self.assertRaisesRegex(Refusal, "^Unexpected recovered artifact snapshot shape, KeyError$"):
            collect(lambda _: json.dumps(data))


if __name__ == '__main__':
    unittest.main()
