# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Exercise backup inventory through a synthetic AWS CLI on an isolated PATH."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import patch
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_inventory as inventory  # noqa: E402


ENVIRONMENT = "dev"
ACCOUNT = "123456789012"
REGION = "us-west-2"
BUCKET = "trove-dev-backups-fixture"
ARN = f"arn:aws:sts::{ACCOUNT}:assumed-role/trove-dev-deployer/trove-dev-operator"
PRIVATE_KEY = "file://fixture%/Ü + private-key"
PRIVATE_VERSION = "fixture-version+/opaque"
PRIVATE_UPLOAD = "fixture-upload+/opaque"


FAKE_AWS = textwrap.dedent("""\
    #!{python}
    import json
    import os
    from pathlib import Path
    import sys

    log = Path(os.environ["FIXTURE_LOG"])
    index = len(log.read_text().splitlines()) if log.exists() else 0
    args = sys.argv[1:]
    request = None
    if "--cli-input-json" in args:
        assert args[-2] == "--cli-input-json"
        location = args.pop()
        assert location.startswith("file://")
        path = Path(location.removeprefix("file://"))
        assert path.stat().st_mode & 0o777 == 0o600
        request = json.loads(path.read_text())
        assert all(marker not in args + [location] for key, marker in request.items()
                   if key in ("KeyMarker", "VersionIdMarker", "UploadIdMarker"))
    assert not sys.stdin.read()
    actual = {{"args": args, "request": request}}
    with log.open("a") as out:
        out.write(json.dumps(actual) + "\\n")
    scenario = json.loads(Path(os.environ["FIXTURE_SCENARIO"]).read_text())
    if index >= len(scenario) or scenario[index]["call"] != actual:
        sys.exit("Unexpected synthetic AWS request")
    step = scenario[index]
    if step.get("stderr"):
        print(step["stderr"], file=sys.stderr)
    if "raw" in step:
        print(step["raw"])
    else:
        print(json.dumps(step["response"]))
    sys.exit(step.get("returncode", 0))
    """)


def step(operation, response=None, *, parameters=None, **extra):
    service = "sts" if operation == "get-caller-identity" else "s3api"
    args = ["--region", REGION, "--output", "json", "--no-cli-pager",
            "--no-cli-auto-prompt", "--no-paginate", service, operation]
    if service == "sts":
        request = None
    else:
        args += ["--cli-input-json"]
        request = {"Bucket": BUCKET, "ExpectedBucketOwner": ACCOUNT, **(parameters or {})}
    return {"call": {"args": args, "request": request}, "response": response, **extra}


def preflight():
    return [
        step("get-caller-identity", {"Account": ACCOUNT, "Arn": ARN, "UserId": "fixture-user"}),
        step("get-bucket-location", {"LocationConstraint": REGION}),
        step("get-bucket-versioning", {"Status": "Enabled"}),
    ]


def timestamp(day):
    return f"2026-01-{day:02}T12:00:00.000Z"


def object_entry(key, version, modified=1, *, latest=True, size=10):
    return {"Key": quote(key, safe=""), "VersionId": version, "LastModified": timestamp(modified),
            "IsLatest": latest, "Size": size, "ETag": '"synthetic-etag-3"'}


def marker_entry(key, version, modified=1, *, latest=True):
    result = object_entry(key, version, modified, latest=latest)
    del result["Size"]
    del result["ETag"]
    return result


def upload_entry(key, identifier, initiated=1):
    return {"Key": quote(key, safe=""), "UploadId": identifier, "Initiated": timestamp(initiated)}


def version_page(versions=(), markers=(), *, request_marker=None, next_marker=None, **changes):
    result = {"Name": BUCKET, "EncodingType": "url", "MaxKeys": 1000,
              "IsTruncated": next_marker is not None,
              "KeyMarker": quote(request_marker[0], safe="") if request_marker else "",
              "VersionIdMarker": request_marker[1] if request_marker else "",
              "Versions": list(versions), "DeleteMarkers": list(markers)}
    if next_marker:
        result.update({"NextKeyMarker": quote(next_marker[0], safe=""), "NextVersionIdMarker": next_marker[1]})
    return {**result, **changes}


def upload_page(uploads=(), *, request_marker=None, next_marker=None, **changes):
    result = {"Bucket": BUCKET, "EncodingType": "url", "MaxUploads": 1000,
              "IsTruncated": next_marker is not None,
              "KeyMarker": quote(request_marker[0], safe="") if request_marker else "",
              "UploadIdMarker": request_marker[1] if request_marker else "",
              "Uploads": list(uploads)}
    if next_marker:
        result.update({"NextKeyMarker": quote(next_marker[0], safe=""), "NextUploadIdMarker": next_marker[1]})
    return {**result, **changes}


def versions(response, marker=None):
    parameters = {"EncodingType": "url", "MaxKeys": 1000}
    if marker:
        parameters.update({"KeyMarker": marker[0], "VersionIdMarker": marker[1]})
    return step("list-object-versions", response, parameters=parameters)


def uploads(response, marker=None):
    parameters = {"EncodingType": "url", "MaxUploads": 1000}
    if marker:
        parameters.update({"KeyMarker": marker[0], "UploadIdMarker": marker[1]})
    return step("list-multipart-uploads", response, parameters=parameters)


class BackupInventoryTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        path = Path(self.directory.name)
        aws = path / "aws"
        aws.write_text(FAKE_AWS.format(python=sys.executable))
        aws.chmod(0o700)
        self.scenario = path / "scenario.json"
        self.log = path / "requests.jsonl"
        self.env = {
            "PATH": str(path), "PYTHONDONTWRITEBYTECODE": "1",
            "FIXTURE_SCENARIO": str(self.scenario), "FIXTURE_LOG": str(self.log),
            "TROVE_ENVIRONMENT": ENVIRONMENT, "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION,
            "AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null", "AWS_PAGER": "",
            "AWS_ACCESS_KEY_ID": "synthetic-fixture", "AWS_SECRET_ACCESS_KEY": "synthetic-fixture",
            "AWS_SESSION_TOKEN": "synthetic-fixture",
        }

    def prepare(self, steps):
        self.scenario.write_text(json.dumps(steps))
        self.log.write_text("")

    def assert_calls(self, steps):
        actual = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertEqual(actual, [item["call"] for item in steps])

    def collect(self, steps, *, env=None, environment=ENVIRONMENT, bucket=BUCKET, account=ACCOUNT):
        self.prepare(steps)
        with patch.dict(os.environ, self.env if env is None else env, clear=True):
            result = inventory.collect(environment, bucket, account)
        self.assert_calls(steps)
        return result

    def refuse(self, steps, pattern, *, env=None, environment=ENVIRONMENT, bucket=BUCKET, account=ACCOUNT):
        self.prepare(steps)
        with patch.dict(os.environ, self.env if env is None else env, clear=True):
            with self.assertRaisesRegex(inventory.Refusal, pattern):
                inventory.collect(environment, bucket, account)
        self.assert_calls(steps)

    def cli(self, steps, *extra):
        self.prepare(steps)
        script = Path(inventory.__file__)
        result = subprocess.run([sys.executable, "-B", str(script), "--environment", ENVIRONMENT,
                                 "--bucket", BUCKET, "--expected-account", ACCOUNT, *extra],
                                env=self.env, capture_output=True, text=True, check=False)
        self.assert_calls(steps)
        return result

    def test_exact_pagination_and_aggregate_includes_versions_markers_and_uploads(self):
        first = object_entry("a/ordinary", "version-a", size=10)
        latest = marker_entry(PRIVATE_KEY, "marker-1", 3)
        previous = object_entry(PRIVATE_KEY, PRIVATE_VERSION, 2, latest=False, size=20)
        legacy = object_entry(PRIVATE_KEY, "null", 1, latest=False, size=30)
        last = object_entry("z", "version-z", size=40)
        continuation = (PRIVATE_KEY, PRIVATE_VERSION)
        first_upload = upload_entry(PRIVATE_KEY, PRIVATE_UPLOAD, 1)
        second_upload = upload_entry(PRIVATE_KEY, "upload-2", 2)
        upload_continuation = (PRIVATE_KEY, PRIVATE_UPLOAD)
        steps = preflight() + [
            versions(version_page((first, previous), (latest,), next_marker=continuation)),
            versions(version_page((legacy, last), request_marker=continuation), continuation),
            uploads(upload_page((first_upload,), next_marker=upload_continuation)),
            uploads(upload_page((second_upload,), request_marker=upload_continuation), upload_continuation),
        ]
        result = self.collect(steps)
        self.assertEqual(len(result.versions), 5)
        by_id = {item.ref.version_id: item for item in result.versions}
        self.assertEqual(by_id[PRIVATE_VERSION].ref.key, PRIVATE_KEY)
        self.assertEqual(by_id[PRIVATE_VERSION].last_modified, datetime(2026, 1, 2, 12, tzinfo=timezone.utc))
        self.assertIsNone(by_id["marker-1"].size)
        self.assertTrue(by_id["marker-1"].delete_marker)
        self.assertEqual(by_id["null"].size, 30)
        self.assertEqual(result.uploads[0].key, PRIVATE_KEY)
        self.assertEqual({item.upload_id for item in result.uploads}, {PRIVATE_UPLOAD, "upload-2"})

        expected = {"object_versions": 4, "current_object_versions": 2, "noncurrent_object_versions": 2,
                    "object_bytes": 100, "delete_markers": 1, "current_delete_markers": 1,
                    "null_version_ids": 1, "incomplete_multipart_uploads": 2}
        self.assertEqual({key: value for key, value in result.summary().items() if key != "inventory_digest"}, expected)
        self.assertRegex(result.summary()["inventory_digest"], r"^sha256:[0-9a-f]{64}$")

        # Page boundaries do not change aggregate identity.
        single = self.collect(preflight() + [versions(version_page((first, previous, legacy, last), (latest,))),
                                             uploads(upload_page((first_upload, second_upload)))])
        self.assertEqual(result.summary(), single.summary())

        cli = self.cli(steps)
        self.assertEqual(cli.returncode, 0)
        self.assertEqual(cli.stderr, "")
        self.assertEqual(json.loads(cli.stdout), result.summary())
        for private in (PRIVATE_KEY, PRIVATE_VERSION, PRIVATE_UPLOAD, BUCKET, ACCOUNT, "synthetic-etag"):
            self.assertNotIn(private, cli.stdout)

    def test_returned_and_first_unreturned_cursors_can_be_mixed(self):
        first = object_entry("a", "version-a")
        latest = marker_entry(PRIVATE_KEY, "z-latest-marker", 3)
        older = object_entry(PRIVATE_KEY, "a-older-version", 2, latest=False)
        last = object_entry("z", "version-z")
        returned = ("a", "version-a")
        unseen_same_key = (PRIVATE_KEY, "a-older-version")
        unseen_new_key = ("z", "version-z")
        first_upload = upload_entry(PRIVATE_KEY, "z-first-upload", 1)
        second_upload = upload_entry(PRIVATE_KEY, "a-second-upload", 2)
        last_upload = upload_entry("z", "last-upload", 1)
        next_upload = (PRIVATE_KEY, "a-second-upload")
        steps = preflight() + [
            versions(version_page((first,), next_marker=returned)),
            versions(version_page(markers=(latest,), request_marker=returned, next_marker=unseen_same_key), returned),
            versions(version_page((older,), request_marker=unseen_same_key, next_marker=unseen_new_key), unseen_same_key),
            versions(version_page((last,), request_marker=unseen_new_key), unseen_new_key),
            uploads(upload_page((first_upload,), next_marker=next_upload)),
            uploads(upload_page((second_upload,), request_marker=next_upload, next_marker=("z", "last-upload")), next_upload),
            uploads(upload_page((last_upload,), request_marker=("z", "last-upload")), ("z", "last-upload")),
        ]
        mixed = self.collect(steps)
        single = self.collect(preflight() + [
            versions(version_page((first, older, last), (latest,))),
            uploads(upload_page((first_upload, second_upload, last_upload))),
        ])
        self.assertEqual(mixed, single)
        self.assertEqual(mixed.summary(), single.summary())

    def test_first_unreturned_version_must_appear_at_next_page_boundary(self):
        first = object_entry("a", "v1", 3)
        unseen = ("a", "v2")
        start = preflight() + [versions(version_page((first,), next_marker=unseen))]
        # A disjoint page alone is insufficient: the exact advertised unseen ID
        # must occur on the next page, before any later same-key versions.
        self.refuse(start + [versions(version_page((object_entry("a", "v3", 1, latest=False),),
                    request_marker=unseen), unseen)], "First-unreturned object version marker is missing")
        self.refuse(start + [versions(version_page((object_entry("a", "v3", 2, latest=False),
                    object_entry("a", "v2", 1, latest=False)), request_marker=unseen), unseen)], "contradicts the next page")
        unseen_new_key = ("z", "v2")
        start = preflight() + [versions(version_page((first,), next_marker=unseen_new_key))]
        self.refuse(start + [versions(version_page((object_entry("zz", "v3"),),
                    request_marker=unseen_new_key), unseen_new_key)], "First-unreturned object version marker is missing")

    def test_first_unreturned_multipart_upload_must_appear_next(self):
        first = upload_entry("a", "upload-1", 1)
        unseen = ("a", "upload-2")
        start = preflight() + [versions(version_page()), uploads(upload_page((first,), next_marker=unseen))]
        self.refuse(start + [uploads(upload_page((upload_entry("a", "upload-3", 2),),
                    request_marker=unseen), unseen)], "First-unreturned multipart upload marker")
        self.refuse(start + [uploads(upload_page((upload_entry("a", "upload-3", 2),
                    upload_entry("a", "upload-2", 3)), request_marker=unseen), unseen)], "First-unreturned multipart upload marker")

    def test_wrong_listing_collection_is_refused_even_if_empty(self):
        self.refuse(preflight() + [versions(version_page(Uploads=[]))], "contradictory collections")
        self.refuse(preflight() + [versions(version_page(Contents=[]))], "contradictory collections")
        self.refuse(preflight() + [versions(version_page(Uploads=[upload_entry("a", "upload-1")]))],
                    "contradictory collections")
        start = preflight() + [versions(version_page())]
        self.refuse(start + [uploads(upload_page(Versions=[]))], "contradictory collections")
        self.refuse(start + [uploads(upload_page(Contents=[]))], "contradictory collections")
        self.refuse(start + [uploads(upload_page(DeleteMarkers=[marker_entry("a", "v1")]))],
                    "contradictory collections")

    def test_empty_complete_bucket(self):
        result = self.collect(preflight() + [versions(version_page()), uploads(upload_page())])
        self.assertEqual(result.versions, ())
        self.assertEqual(result.uploads, ())
        self.assertEqual(result.summary()["object_bytes"], 0)
        # S3 may omit empty arrays.
        self.assertEqual(result, self.collect(preflight() + [
            versions({"Name": BUCKET, "EncodingType": "url", "IsTruncated": False}),
            uploads({"Bucket": BUCKET, "EncodingType": "url", "IsTruncated": False}),
        ]))

    def test_refuses_target_and_wrapper_mismatch_before_calls(self):
        for environment, bucket, account, pattern in (
            ("DEV", BUCKET, ACCOUNT, "environment"),
            (ENVIRONMENT, "trove-prod-backups-fixture", ACCOUNT, "ordinary"),
            (ENVIRONMENT, "trove-dev-backups-s3alias", ACCOUNT, "ordinary"),
            (ENVIRONMENT, "arn:aws:s3:::fixture", ACCOUNT, "ordinary"),
            (ENVIRONMENT, "trove-dev-backups-fixture--zone--x-s3", ACCOUNT, "ordinary"),
            (ENVIRONMENT, BUCKET, "123", "account"),
        ):
            with self.subTest(pattern=pattern, bucket=bucket):
                self.refuse([], pattern, environment=environment, bucket=bucket, account=account)

        for variable, value, pattern in (
            ("TROVE_ENVIRONMENT", "prod", "environment"),
            ("AWS_REGION", "", "AWS_REGION"),
            ("AWS_DEFAULT_REGION", "us-east-1", "wrapper"),
            ("AWS_CONFIG_FILE", "/fixture/config", "wrapper"),
            ("AWS_SESSION_TOKEN", "", "wrapper"),
            ("AWS_PROFILE", "fixture-profile", "wrapper"),
            ("AWS_ENDPOINT_URL", "https://fixture.invalid", "wrapper"),
        ):
            with self.subTest(variable=variable):
                self.refuse([], pattern, env={**self.env, variable: value})

    def test_provisioning_identity_and_account_required_before_s3(self):
        for account, arn in (
            ("111122223333", ARN),
            (ACCOUNT, ARN.replace("dev-deployer", "prod-deployer")),
            (ACCOUNT, ARN.replace("dev-deployer", "dev-github-deploy")),
            (ACCOUNT, f"arn:aws:iam::{ACCOUNT}:user/fixture"),
            (ACCOUNT, ARN.replace(ACCOUNT, "111122223333")),
        ):
            with self.subTest(arn=arn):
                self.refuse([step("get-caller-identity", {"Account": account, "Arn": arn})], "provisioning role")

    def test_bucket_location_owner_and_enabled_versioning(self):
        prefix = preflight()
        self.refuse(prefix[:1] + [step("get-bucket-location", {"LocationConstraint": "us-east-1"})], "region mismatch")
        self.refuse(prefix[:2] + [step("get-bucket-versioning", {"Status": "Suspended"})], "versioning")
        self.refuse(prefix[:2] + [step("get-bucket-versioning", {})], "versioning")
        self.refuse(prefix[:1] + [step("get-bucket-location", {}, returncode=1, stderr=BUCKET)], "get-bucket-location failed")

    def test_missing_repeated_and_contradictory_version_markers(self):
        first = object_entry("a", "v1", 2)
        continuation = ("a", "v1")
        valid = versions(version_page((first,), next_marker=continuation))
        for changed, pattern in (
            ({"NextVersionIdMarker": ""}, "identifier"),
            ({"NextKeyMarker": ""}, "key"),
            ({"NextKeyMarker": "0"}, "contradicts"),
            ({"IsTruncated": False}, "Terminal"),
        ):
            with self.subTest(changed=changed):
                page = version_page((first,), next_marker=continuation, **changed)
                self.refuse(preflight() + [versions(page)], pattern)

        self.refuse(preflight() + [valid, versions(version_page((object_entry("a", "v0", latest=False),),
                    request_marker=continuation, next_marker=continuation), continuation)], "Repeated")
        self.refuse(preflight() + [valid, versions(version_page((object_entry("z", "v2"),),
                    request_marker=("a", "different")), continuation)], "echo")
        self.refuse(preflight() + [valid, versions(version_page(request_marker=continuation), continuation)], "Incomplete")
        self.refuse(preflight() + [valid, versions(version_page((object_entry("0", "v2"),),
                    request_marker=continuation), continuation)], "precedes")

    def test_partial_or_filtered_pages_and_invalid_response_shapes_refused(self):
        for changes, pattern in (
            ({"IsTruncated": 1}, "truncation"),
            ({"Name": "different"}, "bucket"),
            ({"EncodingType": ""}, "encoding"),
            ({"Prefix": "archives/"}, "filtered"),
            ({"CommonPrefixes": [{"Prefix": "archives/"}]}, "filtered"),
            ({"NextToken": "synthetic-token"}, "automatically"),
            ({"NextUploadIdMarker": "synthetic-upload"}, "contradictory marker"),
            ({"Versions": None}, "collection"),
            ({"MaxKeys": 3}, "limit"),
            ({"IsTruncated": True, "NextKeyMarker": "a", "NextVersionIdMarker": "v1"}, "Incomplete"),
        ):
            with self.subTest(changes=changes):
                self.refuse(preflight() + [versions(version_page(**changes))], pattern)
        page = version_page()
        del page["IsTruncated"]
        self.refuse(preflight() + [versions(page)], "truncation")

    def test_rejects_duplicate_versions_and_invalid_latest_order(self):
        latest = object_entry("a", "v1", 1)
        self.refuse(preflight() + [versions(version_page((latest, latest)))], "Duplicate object version reference")
        continuation = ("a", "v1")
        self.refuse(preflight() + [versions(version_page((latest,), next_marker=continuation)),
                    versions(version_page((latest,), request_marker=continuation), continuation)], "Duplicate object version reference")
        self.refuse(preflight() + [versions(version_page((latest, object_entry("b", "v1"))))], "Duplicate object version identifier")
        self.refuse(preflight() + [versions(version_page((latest,), (marker_entry("a", "v1"),)))], "Duplicate")
        self.refuse(preflight() + [versions(version_page((object_entry("a", "old", latest=False),)))], "Missing or conflicting latest")
        self.refuse(preflight() + [versions(version_page((latest,), (marker_entry("a", "marker"),)))], "Missing or conflicting latest")
        self.refuse(preflight() + [versions(version_page((object_entry("a", "newer", 2, latest=False), latest)))], "Latest object version")
        self.refuse(preflight() + [versions(version_page((latest,), (marker_entry("a", "newer-marker", 2, latest=False),)))], "timestamps")
        tied = self.collect(preflight() + [versions(version_page((latest,), (marker_entry("a", "tied", latest=False),))),
                                          uploads(upload_page())])
        self.assertEqual(len(tied.versions), 2)

    def test_equal_timestamps_cannot_hide_contradictory_pagination_order(self):
        latest = object_entry("a", "v1")
        earlier = object_entry("a", "v2", latest=False)
        older = object_entry("a", "v3", latest=False)
        self.refuse(preflight() + [versions(version_page((latest, earlier), next_marker=("a", "v1")))], "contradicts")
        self.refuse(preflight() + [versions(version_page((latest, earlier, older), next_marker=("a", "v2")))], "contradicts")
        marker = ("a", "v2")
        self.refuse(preflight() + [versions(version_page((earlier,), next_marker=marker)),
                    versions(version_page((latest,), request_marker=marker), marker)], "continuation boundary")

    def test_listing_digest_does_not_treat_etag_as_content_checksum(self):
        item = object_entry("a", "v1")
        first = self.collect(preflight() + [versions(version_page((item,))), uploads(upload_page())])
        different_etag = {**item, "ETag": '"different-etag-5"'}
        second = self.collect(preflight() + [versions(version_page((different_etag,))), uploads(upload_page())])
        self.assertEqual(first, second)
        self.assertEqual(first.summary()["inventory_digest"], second.summary()["inventory_digest"])

    def test_invalid_version_key_size_and_timestamp(self):
        for changes, pattern in (
            ({"Key": "%broken"}, "encoded object key"),
            ({"Key": "%FF"}, "UTF-8"),
            ({"VersionId": ""}, "identifier"),
            ({"VersionId": None}, "identifier"),
            ({"Size": True}, "size"),
            ({"Size": -1}, "size"),
            ({"LastModified": "2026-01-01"}, "timestamp"),
            ({"LastModified": "2026-02-30T12:00:00Z"}, "timestamp"),
            ({"IsLatest": "true"}, "latest"),
        ):
            with self.subTest(changes=changes):
                self.refuse(preflight() + [versions(version_page(({**object_entry("a", "v1"), **changes},)))], pattern)

    def test_multipart_pagination_and_fail_closed(self):
        start = preflight() + [versions(version_page())]
        item = upload_entry("key", "upload-1")
        continuation = ("key", "upload-1")
        first = uploads(upload_page((item,), next_marker=continuation))
        for changed, pattern in (
            ({"NextUploadIdMarker": ""}, "identifier"),
            ({"NextKeyMarker": "before-key"}, "contradicts"),
            ({"IsTruncated": False}, "Terminal"),
        ):
            with self.subTest(changed=changed):
                self.refuse(start + [uploads(upload_page((item,), next_marker=continuation, **changed))], pattern)
        self.refuse(start + [first, uploads(upload_page((item,), request_marker=continuation), continuation)], "Duplicate")
        self.refuse(start + [first, uploads(upload_page((upload_entry("key", "upload-2"),),
                    request_marker=continuation, next_marker=continuation), continuation)], "Repeated")
        self.refuse(start + [first, uploads(upload_page(request_marker=continuation), continuation)], "Incomplete")
        self.refuse(start + [uploads(upload_page((item, upload_entry("other", "upload-1"))))], "Duplicate")

    def test_cli_does_not_emit_raw_response_error_or_argument_identifiers(self):
        secret_text = f"synthetic raw output {PRIVATE_KEY} {PRIVATE_VERSION} {BUCKET} {ACCOUNT}"
        failed = preflight() + [step("list-object-versions", raw=secret_text, stderr=secret_text, returncode=1,
                                     parameters={"EncodingType": "url", "MaxKeys": 1000})]
        result = self.cli(failed)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("list-object-versions failed", result.stderr)
        for private in (PRIVATE_KEY, PRIVATE_VERSION, BUCKET, ACCOUNT, secret_text):
            self.assertNotIn(private, result.stderr)
        malformed = preflight() + [step("list-object-versions", raw='{"Name": "one", "Name": "two"}',
                                        parameters={"EncodingType": "url", "MaxKeys": 1000})]
        result = self.cli(malformed)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("invalid JSON", result.stderr)
        self.assertNotIn('"Name"', result.stderr)
        result = self.cli([], "--unexpected", PRIVATE_KEY)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(result.stdout, "")
        self.assertNotIn(PRIVATE_KEY, result.stderr)


if __name__ == "__main__":
    unittest.main()
