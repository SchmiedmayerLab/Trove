# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Read the versioned backup bucket and incomplete multipart uploads.

Run through aws/account/aws-operator.sh with the explicit environment, backup
bucket from terraform/aws, and expected account. The CLI emits aggregates only.

Listing is not a transactional snapshot. A caller that relies on the listing must
hold the appropriate exclusion, independently verify content checksums, metadata
and ownership, and reconcile other recovery roots. The digest here identifies
the listing, not the bytes of the objects. Multipart part sizes are not listed.
"""

import argparse
from contextlib import ExitStack
import fcntl
from dataclasses import dataclass, fields, is_dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import unquote_to_bytes

import archive_generation
import repeated_reads


PAGE_SIZE = 1000
WRAPPER_VARIABLES = {
    "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN",
    "AWS_REGION", "AWS_DEFAULT_REGION", "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE", "AWS_PAGER", "AWS_CA_BUNDLE",
}


class Refusal(ValueError):
    """The target or inventory could not be established safely."""


class Unanswered(Refusal):
    """AWS did not answer a read. The message names only the operation."""


@dataclass(frozen=True, order=True)
class ObjectRef:
    bucket: str
    key: str
    version_id: str


@dataclass(frozen=True)
class VersionObservation:
    ref: ObjectRef
    last_modified: datetime
    latest: bool
    delete_marker: bool
    size: int | None


@dataclass(frozen=True)
class MultipartUpload:
    key: str
    upload_id: str
    initiated: datetime


@dataclass(frozen=True)
class BackupInventory:
    environment: str
    account: str
    region: str
    bucket: str
    versions: tuple[VersionObservation, ...]
    uploads: tuple[MultipartUpload, ...]

    def summary(self) -> dict:
        """Return aggregate evidence without keys, version IDs or account identifiers."""
        data = tuple(version for version in self.versions if not version.delete_marker)
        markers = tuple(version for version in self.versions if version.delete_marker)
        return {
            "object_versions": len(data),
            "current_object_versions": sum(version.latest for version in data),
            "noncurrent_object_versions": sum(not version.latest for version in data),
            "object_bytes": sum(version.size for version in data),
            "delete_markers": len(markers),
            "current_delete_markers": sum(version.latest for version in markers),
            "null_version_ids": sum(version.ref.version_id == "null" for version in self.versions),
            "incomplete_multipart_uploads": len(self.uploads),
            "inventory_digest": _digest(self),
        }


@dataclass(frozen=True)
class _Target:
    environment: str
    account: str
    region: str
    bucket: str

    def s3(self, operation: str, **parameters) -> dict:
        # Every request carries the exact expected owner, including the
        # validation calls. Opaque continuation markers are passed through a
        # private temporary JSON request, outside process arguments and logs.
        return _aws(self.region, "s3api", operation,
                    {"Bucket": self.bucket, "ExpectedBucketOwner": self.account, **parameters})


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise Refusal(message)


def _canonical(value):
    if is_dataclass(value):
        return {field.name: _canonical(getattr(value, field.name)) for field in fields(value)}
    if type(value) is tuple:
        # Listing order has no meaning.
        return sorted((_canonical(item) for item in value), key=_json)
    return value.isoformat() if type(value) is datetime else value


def _json(value) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def _digest(value) -> str:
    return "sha256:" + hashlib.sha256(_json(_canonical(value)).encode("ascii")).hexdigest()


def _target(environment: str, bucket: str, account: str) -> _Target:
    _require(type(environment) is str and re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment) is not None,
             "Invalid expected environment")
    _require(type(account) is str and re.fullmatch(r"[0-9]{12}", account) is not None,
             "Invalid expected account")
    _require(type(bucket) is str and len(bucket) <= 63
             and re.fullmatch(rf"trove-{environment}-backups-[a-z0-9]+", bucket) is not None
             and not bucket.endswith(("-s3alias", "-an")), "Expected an ordinary environment backup bucket")

    region = os.environ.get("AWS_REGION", "")
    _require(re.fullmatch(r"[a-z]{2}(?:-[a-z]+)+-[0-9]+", region) is not None, "AWS_REGION is required")
    _require(os.environ.get("TROVE_ENVIRONMENT") == environment, "Operator environment mismatch")
    _require(os.environ.get("AWS_DEFAULT_REGION") == region
             and os.environ.get("AWS_CONFIG_FILE") == "/dev/null"
             and os.environ.get("AWS_SHARED_CREDENTIALS_FILE") == "/dev/null"
             and all(os.environ.get(name) for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"))
             and all(name in WRAPPER_VARIABLES for name in os.environ if name.startswith("AWS_")),
             "Run through the isolated provisioning operator wrapper")
    return _Target(environment, account, region, bucket)


def _json_members(pairs: list[tuple[str, object]]) -> dict:
    result = {}
    for name, value in pairs:
        _require(name not in result, "Duplicate JSON response member")
        result[name] = value
    return result


def _invalid_constant(_value: str) -> None:
    raise Refusal("Invalid JSON response constant")


def _aws(region: str, service: str, operation: str, request: dict | None = None) -> dict:
    command = ["aws", "--region", region, "--output", "json", "--no-cli-pager",
               "--no-cli-auto-prompt", "--no-paginate", service, operation]
    try:
        if request is None:
            result = repeated_reads.run(command, stdin=subprocess.DEVNULL,
                                        capture_output=True, encoding="utf-8", timeout=120, check=False)
        else:
            # The AWS CLI parses this parameter more than once. Nonseekable
            # stdin and inherited descriptor paths do not work on macOS.
            with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", prefix="trove-inventory-") as payload:
                json.dump(request, payload)
                payload.flush()
                result = repeated_reads.run(command + ["--cli-input-json", "file://" + payload.name],
                                            stdin=subprocess.DEVNULL, capture_output=True,
                                            encoding="utf-8", timeout=120, check=False)
    except repeated_reads.Unanswered as error:
        raise Unanswered(str(error)) from None
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        raise Refusal(f"AWS {operation} could not complete") from None
    _require(result.returncode == 0, f"AWS {operation} failed")
    try:
        response = json.loads(result.stdout, object_pairs_hook=_json_members, parse_constant=_invalid_constant)
    except (ValueError, RecursionError):
        raise Refusal(f"AWS {operation} returned invalid JSON") from None
    _require(type(response) is dict, f"AWS {operation} returned an invalid response")
    return response


def _key(value: object) -> str:
    # EncodingType=url is requested explicitly. The AWS CLI leaves these
    # fields encoded; decode exactly once, including continuation key markers.
    _require(type(value) is str and bool(value) and re.search(r"%(?![0-9a-fA-F]{2})", value) is None,
             "Invalid encoded object key")
    try:
        raw = unquote_to_bytes(value)
        _require(1 <= len(raw) <= 1024, "Invalid object key length")
        return raw.decode("utf-8")
    except UnicodeError:
        raise Refusal("Invalid UTF-8 object key") from None


def _identifier(value: object) -> str:
    _require(type(value) is str and bool(value) and value == value.strip()
             and all(ord(character) >= 32 and ord(character) != 127 for character in value),
             "Missing or invalid version/upload identifier")
    try:
        value.encode("utf-8")
    except UnicodeError:
        raise Refusal("Invalid UTF-8 version/upload identifier") from None
    return value


def _timestamp(value: object) -> datetime:
    _require(type(value) is str
             and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|\+00:00)", value) is not None,
             "Invalid UTC listing timestamp")
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)
    except ValueError:
        raise Refusal("Invalid UTC listing timestamp") from None


def _entries(page: dict, name: str) -> list[dict]:
    values = page.get(name, [])
    _require(type(values) is list and all(type(value) is dict for value in values),
             "Invalid listing collection")
    return values


def _pages(target: _Target, *, multipart: bool, prefix="", max_pages=None):
    """Yield service pages and exact decoded request/continuation marker pairs."""
    operation = "list-multipart-uploads" if multipart else "list-object-versions"
    bucket_field = "Bucket" if multipart else "Name"
    id_field = "UploadIdMarker" if multipart else "VersionIdMarker"
    limit_field = "MaxUploads" if multipart else "MaxKeys"
    marker = None
    seen_markers = set()
    pages = 0
    while True:
        _require(max_pages is None or pages < max_pages, "Recovery listing page limit exceeded")
        pages += 1
        parameters = {limit_field: PAGE_SIZE, "EncodingType": "url"}
        if prefix:
            parameters["Prefix"] = prefix
        if marker is not None:
            parameters.update({"KeyMarker": marker[0], id_field: marker[1]})
        page = target.s3(operation, **parameters)
        _require(page.get(bucket_field) == target.bucket and page.get("EncodingType") == "url",
                 "Listing bucket or encoding mismatch")
        _require(type(page.get("IsTruncated")) is bool, "Missing or invalid truncation flag")
        observed_prefix = _key(page.get("Prefix")) if prefix else page.get("Prefix", "")
        _require(observed_prefix == prefix and page.get("Delimiter", "") == ""
                 and page.get("CommonPrefixes", []) == [] and
                 not any(field in page for field in ("NextToken", "ContinuationToken", "NextContinuationToken")),
                 "Listing unexpectedly filtered or automatically paginated")
        other_id_field = "VersionIdMarker" if multipart else "UploadIdMarker"
        _require(other_id_field not in page and "Next" + other_id_field not in page,
                 "Listing contains contradictory marker fields")
        other_collections = ("Contents", "Versions", "DeleteMarkers") if multipart else ("Contents", "Uploads")
        _require(not any(field in page for field in other_collections), "Listing contains contradictory collections")
        if limit_field in page:
            _require(type(page[limit_field]) is int and page[limit_field] == PAGE_SIZE, "Listing page limit mismatch")

        if marker is None:
            _require(page.get("KeyMarker", "") == "" and page.get(id_field, "") == "", "Unexpected initial marker")
        else:
            _require((_key(page.get("KeyMarker")), _identifier(page.get(id_field))) == marker,
                     "Listing did not echo the requested marker pair")

        next_key = page.get("NextKeyMarker", "")
        next_id = page.get("Next" + id_field, "")
        if page["IsTruncated"]:
            following = (_key(next_key), _identifier(next_id))
            _require(following[0].startswith(prefix) and following not in seen_markers
                     and (marker is None or following[0] >= marker[0]),
                     "Repeated or backward continuation marker")
            seen_markers.add(following)
        else:
            _require(next_key == "" and next_id == "", "Terminal page carries continuation markers")
            following = None
        yield page, marker, following
        if following is None:
            return
        marker = following


def _version(entry: dict, bucket: str, delete_marker: bool) -> VersionObservation:
    ref = ObjectRef(bucket, _key(entry.get("Key")), _identifier(entry.get("VersionId")))
    latest = entry.get("IsLatest")
    _require(type(latest) is bool, "Invalid latest-version flag")
    if delete_marker:
        _require("Size" not in entry, "Delete marker has object size")
        size = None
    else:
        size = entry.get("Size")
        _require(type(size) is int and size >= 0, "Missing or invalid object size")
    return VersionObservation(ref, _timestamp(entry.get("LastModified")), latest, delete_marker, size)


def _versions(target: _Target, *, prefix="", max_pages=None, max_entries=None) -> tuple[VersionObservation, ...]:
    observed = {}
    version_ids = set()
    groups = {}
    previous_key = None
    boundary_time = None
    pending_marker = False
    for page, marker, following in _pages(target, multipart=False, prefix=prefix, max_pages=max_pages):
        rows = []
        # The AWS CLI groups object versions and delete markers into separate
        # arrays, so their relative order at equal timestamps is not available.
        for name, is_marker in (("Versions", False), ("DeleteMarkers", True)):
            previous = None
            for entry in _entries(page, name):
                version = _version(entry, target.bucket, is_marker)
                ref = version.ref
                _require(ref.key.startswith(prefix), "Object version outside requested prefix")
                _require(max_entries is None or len(observed) < max_entries, "Recovery listing entry limit exceeded")
                _require(ref not in observed, "Duplicate object version reference")
                # A literal null is a legacy unversioned entry. Preserve it for
                # leftover accounting, but it cannot be an immutable reference.
                if ref.version_id != "null":
                    _require(ref.version_id not in version_ids, "Duplicate object version identifier")
                    version_ids.add(ref.version_id)
                if previous is not None:
                    _require(ref.key > previous.ref.key or
                             (ref.key == previous.ref.key and version.last_modified <= previous.last_modified),
                             "Object versions are out of listing order")
                    _require(ref.key != previous.ref.key or not version.latest,
                             "Latest object version follows another version")
                previous = version
                if marker is not None:
                    _require(ref.key >= marker[0] and
                             (ref.key != previous_key or (version.last_modified <= boundary_time and not version.latest)),
                             "Object version precedes the continuation boundary")
                observed[ref] = version
                groups.setdefault(ref.key, []).append(version)
                rows.append(version)

        _require(len(rows) <= PAGE_SIZE and (bool(rows) or (marker is None and following is None)),
                 "Incomplete or oversized object version page")
        if pending_marker:
            first = next((version for version in rows if (version.ref.key, version.ref.version_id) == marker), None)
            _require(first is not None, "First-unreturned object version marker is missing from the next page")
            same_key = [version for version in rows if version.ref.key == first.ref.key]
            same_kind = [version for version in same_key if version.delete_marker == first.delete_marker]
            _require(same_kind[0] == first and (first.latest or not any(version.latest for version in same_key))
                     and all(version.last_modified <= first.last_modified for version in same_key),
                     "First-unreturned object version marker contradicts the next page")

        pending_marker = False
        if rows:
            previous_key = max(version.ref.key for version in rows)
            boundary_time = min(version.last_modified for version in rows if version.ref.key == previous_key)
        if following is not None:
            # A returned cursor must be the last entry, as observed on S3.
            # The documented first-unreturned cursor instead must appear at
            # the start of the following page. Never sort opaque version IDs.
            _require(following[0] >= previous_key, "Continuation marker contradicts the object version page")
            last = next((version for version in rows if (version.ref.key, version.ref.version_id) == following), None)
            if last is None:
                _require(ObjectRef(target.bucket, *following) not in observed,
                         "Continuation marker refers to an earlier object version")
                pending_marker = True
            else:
                same_key = [version for version in rows if version.ref.key == last.ref.key]
                same_kind = [version for version in same_key if version.delete_marker == last.delete_marker]
                _require(same_kind[-1] == last and (not last.latest or len(same_key) == 1)
                         and all(version.last_modified >= last.last_modified for version in same_key),
                         "Continuation marker contradicts the object version page")

    for group in groups.values():
        latest = [version for version in group if version.latest]
        _require(len(latest) == 1, "Missing or conflicting latest object version")
        _require(all(version.last_modified <= latest[0].last_modified for version in group),
                 "Object version timestamps contradict the latest flag")
    return tuple(observed[ref] for ref in sorted(observed))


def _uploads(target: _Target, *, prefix="", max_pages=None, max_entries=None) -> tuple[MultipartUpload, ...]:
    observed = {}
    upload_ids = set()
    previous = None
    pending_marker = False
    for page, marker, following in _pages(target, multipart=True, prefix=prefix, max_pages=max_pages):
        rows = []
        for entry in _entries(page, "Uploads"):
            upload = MultipartUpload(_key(entry.get("Key")), _identifier(entry.get("UploadId")),
                                     _timestamp(entry.get("Initiated")))
            _require(upload.key.startswith(prefix), "Multipart upload outside requested prefix")
            _require(max_entries is None or len(observed) < max_entries, "Recovery listing entry limit exceeded")
            if previous is not None:
                _require((upload.key, upload.initiated) >= (previous.key, previous.initiated),
                         "Multipart uploads are out of listing order")
            previous = upload
            _require(marker is None or upload.key >= marker[0], "Multipart upload precedes the continuation boundary")
            identity = (upload.key, upload.upload_id)
            _require(upload.upload_id not in upload_ids, "Duplicate multipart upload identifier")
            observed[identity] = upload
            upload_ids.add(upload.upload_id)
            rows.append(upload)
        _require(len(rows) <= PAGE_SIZE and (bool(rows) or (marker is None and following is None)),
                 "Incomplete or oversized multipart upload page")
        if pending_marker:
            _require((rows[0].key, rows[0].upload_id) == marker,
                     "First-unreturned multipart upload marker is missing or out of order on the next page")
        pending_marker = False
        if following is not None:
            _require(following[0] >= rows[-1].key, "Continuation marker contradicts the multipart upload page")
            identities = {(upload.key, upload.upload_id) for upload in rows}
            if following in identities:
                _require((rows[-1].key, rows[-1].upload_id) == following,
                         "Continuation marker contradicts the multipart upload page")
            else:
                _require(following not in observed, "Continuation marker refers to an earlier multipart upload")
                pending_marker = True
    return tuple(observed[identity] for identity in sorted(observed))


def _validate_target(target: _Target) -> None:
    identity = _aws(target.region, "sts", "get-caller-identity")
    arn = identity.get("Arn")
    _require(identity.get("Account") == target.account and type(arn) is str
             and re.fullmatch(rf"arn:aws:sts::{target.account}:assumed-role/trove-{target.environment}-deployer/[a-zA-Z0-9_+=,.@-]+",
                              arn) is not None, "Expected provisioning role and account")

    location = target.s3("get-bucket-location")
    _require("LocationConstraint" in location, "Missing backup bucket region")
    region = location["LocationConstraint"]
    if region is None:
        region = "us-east-1"
    elif region == "EU":
        region = "eu-west-1"
    _require(region == target.region, "Backup bucket region mismatch")
    _require(target.s3("get-bucket-versioning").get("Status") == "Enabled", "Backup bucket versioning is not enabled")


def collect(environment: str, bucket: str, expected_account: str) -> BackupInventory:
    """Validate the operator and bucket, then return only complete traversals."""
    target = _target(environment, bucket, expected_account)
    _validate_target(target)
    return BackupInventory(target.environment, target.account, target.region, target.bucket,
                           _versions(target), _uploads(target))


def _require_empty(target, names):
    for name in names.values():
        # Include the bare key and any suffix collision, not only descendants.
        prefix = f"databases/{name}"
        _require(not _versions(target, prefix=prefix, max_pages=1, max_entries=1)
                 and not _uploads(target, prefix=prefix, max_pages=1, max_entries=1),
                 "Archive target contains a version, marker or multipart upload")


def require_empty_archives(environment, bucket, account, generation):
    """No database has ever written an archive of this generation."""
    target = _target(environment, bucket, account)
    _validate_target(target)
    _require_empty(target, archive_generation.names(generation))


def fresh_archive_generation(environment, bucket, expected_account, generation, *, cluster_data_dir=None):
    """Read prerequisite evidence while the canonical runtime and cluster are stopped and fenced.

    This check issues no generation binding and authorizes no reset or setup.
    The operator holds environment-wide exclusion for the entire read.
    """
    import verify_aws_runtime_plan as runtime

    try:
        _require(generation is not None, "An explicit new archive generation is required")
        names = archive_generation.names(generation)
        target = _target(environment, bucket, expected_account)
        _require(environment == "dev", "A new archive generation is limited to bounded dev recovery")
        _require(not any(name.startswith(("TF_CLI_ARGS", "TOFU_CLI_ARGS", "TF_LOG", "TOFU_LOG"))
                         for name in os.environ), "Unexpected OpenTofu argument or logging override")
        directory = Path(__file__).resolve().parents[1] / "terraform/aws"
        cluster = directory.parent / "aws-cluster"
        cluster_env = runtime.peer_environment(cluster_data_dir)

        def stopped():
            binding = runtime.operator_binding(directory, environment)
            identity, backend = binding["identity"], binding["backend"]
            _require(identity["account"] == target.account and identity["region"] == target.region
                     and backend["workspace"] == "default" and backend["key"] == "aws/terraform.tfstate",
                     "Unexpected provisioning backend")
            current = runtime.command_json(["tofu", f"-chdir={directory}", "state", "pull"])
            _require(type(current.get("version")) is int and current["version"] == 4
                     and type(current.get("lineage")) is str and bool(current["lineage"])
                     and type(current.get("serial")) is int and current["serial"] >= 0,
                     "Unknown infrastructure state identity")
            outputs = {name: item["value"] for name, item in current["outputs"].items()}
            archive_generation.validate(generation, outputs["recovery_policy"])
            archive_generation.names(outputs.get("archive_generation"))
            _require(outputs.get("archive_generation") != generation and outputs.get("runtime_enabled") is False
                     and outputs.get("runtime_access_fenced") is True and not outputs.get("cluster_name")
                     and type(outputs.get("certificate_secret_arn")) is str and bool(outputs["certificate_secret_arn"]),
                     "Fresh archive targets require a different generation and a stopped, fenced runtime")
            managed = set()
            for resource in runtime.raw_state_resources(current["resources"]):
                if resource["mode"] != "managed" or not resource["instances"]:
                    continue
                address = f'{resource["type"]}.{resource["name"]}'
                _require("module" not in resource, "Unknown stopped resource inventory")
                for instance in resource["instances"]:
                    key = instance.get("index_key")
                    _require(type(instance.get("attributes")) is dict, "Unknown stopped resource instance")
                    entry = address if "index_key" not in instance else f"{address}[{json.dumps(key)}]"
                    _require(entry not in managed and "deposed" not in instance and "status" not in instance,
                             "Ambiguous stopped resource inventory")
                    managed.add(entry)
            _require(managed == runtime.PERSISTENT_INSTANCES, "Stopped runtime retains unexpected managed resources")
            _require(runtime.applied_backup_bucket(current, outputs, environment) == target.bucket,
                     "Unexpected applied backup bucket")
            peer = runtime.backend_binding(cluster, identity, environment, env=cluster_env)
            cluster_state = runtime.cluster_state_evidence(cluster, backend, peer, env=cluster_env)
            # A missing output alone does not establish that the EKS cluster is gone.
            clusters = _aws(target.region, "eks", "list-clusters")
            _require(type(clusters.get("clusters")) is list and all(type(name) is str for name in clusters["clusters"])
                     and not clusters.get("nextToken") and not clusters.get("NextToken")
                     and f"trove-{environment}" not in clusters["clusters"], "Runtime cluster absence is unknown")
            fence = runtime.live_fence_evidence(outputs, identity, environment)
            lifecycle = target.s3("get-bucket-lifecycle-configuration")
            runtime.verify_s3_backup_rules(lifecycle)
            runtime.absent_bucket_configuration(["aws", "--region", target.region, "--output", "json"], target.bucket,
                                                target.account, "get-bucket-replication", "GetBucketReplication",
                                                "ReplicationConfigurationNotFoundError")
            return {"backend": binding, "lineage": current["lineage"], "serial": current["serial"],
                    "cluster_state": cluster_state, "fence": fence, "policy": outputs["recovery_policy"],
                    "backup_lifecycle": lifecycle}

        def empty_targets():
            _validate_target(target)
            _require_empty(target, names)

        # Match the local saved-plan lock. The environment-wide exclusion still
        # belongs to the operator, since other checkouts can use the same backend.
        with ExitStack() as locks:
            for path in sorted((directory, cluster)):
                descriptor = os.open(path, os.O_RDONLY)
                locks.callback(os.close, descriptor)
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            before = stopped()
            empty_targets()
            empty_targets()
            _require(stopped() == before, "Stopped runtime or provisioning fence changed")
        return {"empty_archive_prefixes": len(names),
                "observation_digest": "sha256:" + runtime.digest_json({"generation": generation, "archive_names": names, "evidence": before})}
    except Unanswered:
        raise
    except Exception:
        raise Refusal("Could not verify fresh archive targets under the stopped provisioning fence") from None


class _ArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse normally repeats invalid input, which may contain a bucket
        # or other private identifier.
        self.exit(2, "Invalid inventory arguments. Use --help for usage.\n")


def main(arguments=None) -> int:
    parser = _ArgumentParser(description=__doc__.splitlines()[0], allow_abbrev=False)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--bucket", required=True)
    parser.add_argument("--expected-account", required=True)
    parser.add_argument("--fresh-archive-generation", help="Read-only check of both candidate archive prefixes while stopped and fenced")
    parser.add_argument("--cluster-data-dir", help="Peer cluster backend directory for the fresh archive check")
    options = parser.parse_args(arguments)
    try:
        if options.fresh_archive_generation is not None:
            summary = fresh_archive_generation(options.environment, options.bucket, options.expected_account,
                                               options.fresh_archive_generation, cluster_data_dir=options.cluster_data_dir)
        else:
            _require(options.cluster_data_dir is None, "Cluster backend is used only for a fresh archive observation")
            summary = collect(options.environment, options.bucket, options.expected_account).summary()
        print(json.dumps(summary, sort_keys=True))
    except Refusal as error:
        print(f"Inventory refused: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
