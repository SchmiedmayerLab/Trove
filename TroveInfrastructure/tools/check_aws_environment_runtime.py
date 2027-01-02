#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Observe a setup stage inside the existing provisioning session. Never apply or repair."""

import argparse
import datetime
import itertools
import json
from pathlib import Path
import re
import sys
import urllib.error
import urllib.parse

sys.dont_write_bytecode = True

import deploy_function
import runtime_images
import setup_aws_environment as setup
import verify_aws_runtime_plan
from setup_aws_environment import Publishing, Settling, Stop, matches, read_object, require, set_aws_revision, write_aws_secrets

UID = setup.UID
VERSION = setup.CERTIFICATE_VERSION
SITE = ("account", "environment", "region", "hostname")
PUBLISHER = "trove-certificate-publisher"
INACTIVE_IMAGE = set_aws_revision.CANDIDATE["server"][1] + "@sha256:" + "0" * 64
ACTIVATION = ("cluster", "deployment")
SERVING = "trove-main-tls-secret"
ISSUED = "trove-main-tls-issued"
# The Jobs that the infrastructure and apps Applications run as Argo CD hooks.
HOOKS = ("keycloak-config-cli", "trove-database-operator")
# The containers of these Jobs whose log a refusal may repeat, with the lines that it repeats. Their commands print no
# credential. After an error in the realm file, which contains a client secret, keycloak-config-cli can also print a part of
# the file, but not in the line that carries the level.
LOGGED = {**dict.fromkeys(("initialize-schema", "provision-inference", "grant-runtime", "grant-cleanup"), ""),
          "keycloak-config-cli": r"\bERROR\b"}
LOG_TAIL = 300
LOG_LINES = 15
# The Jobs that recover_aws_environment.py creates. The API server ends their names with five characters.
RESTORE_JOB = r"(trove-restore-reconcile-|trove-database-operator-restore-)[bcdfghjklmnpqrstvwxz2456789]{5}"


class Observations(setup.Commands):
    """Check raw inventories before the setup readers normalize absent or empty fields."""

    def aws(self, *args):
        result = super().aws(*args)
        if args[:2] == ("secretsmanager", "describe-secret"):
            mapping = result.get("VersionIdsToStages", {})
            require(isinstance(mapping, dict) and all(matches(version, VERSION) and stages and setup.text_list(stages)
                    for version, stages in mapping.items()), "Unexpected secret stage mapping.")
        if args[:2] == ("s3api", "list-object-versions"):
            # The CLI's paginator can omit all empty result lists. Confirm
            # absence with an explicit, untruncated service response.
            if not result:
                result = super().aws(*args, "--no-paginate")
            require(isinstance(result, dict) and ("Versions" in result or result.get("IsTruncated") is False)
                    and not result.get("NextVersionIdMarker") and not result.get("NextKeyMarker"),
                    "Incomplete state history.")
            for key in ("Versions", "DeleteMarkers"):
                items = result.get(key, [])
                require(isinstance(items, list) and all(type(item["IsLatest"]) is bool
                        and setup.text_value(item["Key"]) and setup.text_value(item["VersionId"]) for item in items),
                        "Invalid state history.")
        if args[:2] == ("secretsmanager", "list-secret-version-ids"):
            require(isinstance(result.get("Versions"), list) and
                    result.get("ARN", args[3]) == args[3], "Missing or unrelated secret history.")
            for item in result["Versions"]:
                require(matches(item["VersionId"], VERSION) and setup.text_list(item.get("VersionStages", [])),
                        "Invalid secret version or stage labels.")
        return result

    def state(self, root, identity):
        # Stream the exact version into the captured pipe. The CLI appends the
        # GetObject response metadata after the body. Neither goes to a file.
        e = self.environment
        raw = self.run("aws", "--region", e.region, "--output", "json", "s3api", "get-object",
                       "--bucket", e.bucket, "--expected-bucket-owner", e.account, "--key", setup.STATE_KEYS[root],
                       "--version-id", identity["version"], "--if-match", identity["etag"], "/dev/stdout")
        text = raw.decode().lstrip()
        _, end = json.JSONDecoder().raw_decode(text)
        metadata = read_object(text[end:])
        require(metadata["VersionId"] == identity["version"] and metadata["ETag"] == identity["etag"],
                "The downloaded state differs from its latest immutable identity.")
        return read_object(text[:end])


def settled(condition, message):
    """Require a state that Argo CD, a controller or AWS still reaches by itself after an apply.

    Everything else uses require and ends the wait at once. When a state could be either, it belongs here: the wait
    repeats the whole observation and has a limit, so it can delay a refusal but never turn it into a success.
    """
    if not condition:
        raise Settling(message)


def resource(state, kind, name, index=None):
    resources = [item for item in state["resources"] if item["mode"] == "managed" and not item.get("module")
                 and item["type"] == kind and item["name"] == name]
    if not resources:
        return None
    require(len(resources) == 1 and len(resources[0]["instances"]) == 1, "Ambiguous applied resource.")
    item = resources[0]["instances"][0]
    require(not item.get("deposed") and not item.get("status") and
            type(item.get("index_key")) is type(index) and item.get("index_key") == index,
            "Unexpected applied resource instance.")
    # The raw state encodes dynamically typed attributes with their cty type.
    attrs = item["attributes"].copy()
    for key in ("input", "output", "object"):
        value = attrs.get(key)
        if isinstance(value, dict) and set(value) == {"type", "value"}:
            attrs[key] = value["value"]
    return attrs


def certificate_store(operator, stage, phase):
    state = operator.certificate_state()
    cert = operator.e.certificate
    tags = state["tags"]
    setup.settled_history(state["versions"])
    resume = operator.resume_intent
    if resume is not None:
        setup.validate_resume_intent(stage, resume)
        require(phase == "prepare" and tags.get("BootstrapIntent") == resume,
                "Pending bootstrap intent differs from the independently reconciled intent.")
    if "ActiveGeneration" in tags:
        generation, cluster, serving, bootstrap = (tags[key] for key in
            ("ActiveGeneration", "ClusterUID", "ServingSecretUID", "ServingBootstrap"))
        require(generation == cert["generation"]
                and matches(cluster, UID) and matches(serving, UID) and bootstrap in ("empty", "ready")
                and (resume or tags.get("BootstrapIntent") == f"registered:{generation}:{cluster}:{serving}:{bootstrap}")
                and (bootstrap != "ready" or state["current"] is not None),
                "Unconfirmed or invalid certificate registration.")
    else:
        require(resume or "BootstrapIntent" not in tags, "Unfinished certificate bootstrap intent.")
    published = stage == "certificate-first-use" and phase == "verify"
    if cert.get("current_version"):
        require(state["current"] == cert["current_version"], "Certificate version changed.")
        require(tags.get("ServingBootstrap") != "empty" or
                stage == "certificate-ready" and phase == "prepare" and cert["source"] == "first-use",
                "An empty registration with published material requires first-use readiness verification.")
        # The bootstrap plan verifies the pinned pair itself, including a
        # pending intent that the ordinary verifier must refuse.
        if stage not in setup.CERTIFICATE_BOOTSTRAP_STAGES and stage != "certificate-issuance":
            operator.verify_certificate()
    else:
        require(cert["source"] == "first-use" and (not state["versions"] or
                published and state["versions"] == {state["current"]: ["AWSCURRENT"]}),
                "First use requires empty history until the authorized publication.")
    return state


def fresh_keyring(e, name, snapshot, preparing):
    # Setup.observe_keyrings can create ledger entries. Here even an interrupted
    # write must be evaluated without confirming, reserving or generating anything.
    ledger = setup.GLOBAL_ROOT / f"{e.account}-{e.name}"

    def marker(suffix):
        path = ledger / f"custody-{name}{suffix}"
        require(not path.is_symlink(), "Unexpected custody marker link.")
        try:
            return read_object(path.read_bytes())
        except FileNotFoundError:
            return None

    reserved, started, confirmed = (marker(s) for s in ("", "-write-started", "-confirmed"))
    arn = snapshot["arn"]
    token = write_aws_secrets.initialization_token(arn)
    if reserved is not None:
        require(reserved.get("phase") == "reserved" and reserved["arn"] == arn and reserved["token"] == token,
                "Fresh custody reservation differs from this container.")
    if snapshot["current"] is None:
        require(preparing and not snapshot["versions"] and started is None and confirmed is None,
                "Missing or previously written keyring requires recovery.")
        return
    require(snapshot["current"] == token and snapshot["versions"] == {token: ["AWSCURRENT"]}
            and reserved is not None and started is not None and started.get("phase") == "write-started"
            and started["arn"] == arn and started["token"] == token
            and matches(started["record_id"], r"[0-9a-f]{32}") and matches(started["approval"], r"[0-9a-f]{64}"),
            "Fresh identity has no matching first write.")
    attempt = ledger / f"attempt-{started['record_id']}-{name}"
    used = ledger / f"used-{started['record_id']}"
    require(not attempt.is_symlink() and not used.is_symlink() and
            read_object(attempt.read_bytes()) == dict(started, phase="reserved") and
            read_object(used.read_bytes()) == {"approval": started["approval"]} and
            (confirmed == dict(started, phase="confirmed", current=token) or preparing and confirmed is None),
            "Fresh keyring approval or confirmation differs.")


def custody(operator, stage, phase):
    e = operator.e
    path, digest = e.evidence("custody_proof")
    raw = path.read_bytes()
    require(setup.sha(raw) == digest, "Custody proof changed.")
    proof = read_object(raw)
    mode = e.data["credential_mode"]
    # The independent snapshot uses the inspect_container shape, including
    # deprecated versions. For initialization it describes the pre-write state.
    observed = operator.credential_versions(write_aws_secrets.KEYRINGS)
    expected = {}
    for name, snapshot in observed.items():
        if mode == "initialize":
            fresh_keyring(e, name, snapshot, stage == "credentials" and phase == "prepare")
            expected[name] = {"arn": snapshot["arn"], "current": None, "versions": {}}
        else:
            current = snapshot["current"]
            require(current and e.custody_record["keyrings"][name] == {"arn": snapshot["arn"], "version": current}
                    and snapshot["versions"][current] == ["AWSCURRENT"], "Retained keyring pin differs.")
            expected[name] = snapshot
    require(type(proof.get("schema_version")) is int and proof == {
        "schema_version": 1, **{key: e.data[key] for key in SITE}, "credential_mode": mode, "keyrings": expected},
        "Expected the independent site and complete pre-write keyring history.")
    require(operator.credential_versions(write_aws_secrets.KEYRINGS) == observed, "Keyring custody changed.")
    return e.evidence("custody")[1]


def activation(operator, path, ready):
    """The live databases are the ones that the reviewed data authority record describes."""
    e = operator.e
    require(e.activation_record is not None, "Reviewed activation is missing.")
    # recover_aws_environment.py verify writes the record after it checked the databases. A lost and recreated
    # database has another UID and system identifier, so an earlier record does not activate it.
    proof, _ = e.evidence("data_authority_proof")
    # Disposable databases are proven empty before the first activation. A later reset replaces them without a restore.
    if ready and e.data["recovery_policy"]["mode"] == "disposable":
        return
    clusters = inventory(operator, path, "postgresql.cnpg.io/v1", "Cluster", "clusters", explicit_types=True)
    try:
        setup.archive_generation.require_data_authority(
            read_object(proof.read_bytes()), {key: e.data[key] for key in SITE}, e.data["site"].get("archive_generation"),
            e.activation_record["data_authority"]["mode"], clusters)
    except ValueError as error:
        raise setup.Stop(str(error)) from None


def check_config(e, path, cluster):
    # Match exactly what Setup.kubeconfig writes, including the sole allowed exec plugin.
    endpoint = cluster["endpoint"]
    address = {"server": endpoint, "certificate-authority-data": cluster["certificateAuthority"]["data"]}
    if e.private_api:
        address.update(server="https://127.0.0.1:8443", **{"tls-server-name": endpoint.removeprefix("https://")})
    auth = {"apiVersion": "client.authentication.k8s.io/v1beta1", "command": "aws",
            "args": ["eks", "get-token", "--region", e.region, "--cluster-name", e.cluster, "--output", "json"]}
    require(path == e.work / "kubeconfig.json" and not path.is_symlink() and address["certificate-authority-data"]
            and read_object(path.read_bytes()) == {
                "apiVersion": "v1", "kind": "Config", "current-context": e.cluster,
                "clusters": [{"name": e.cluster, "cluster": address}],
                "contexts": [{"name": e.cluster, "context": {"cluster": e.cluster, "user": e.role}}],
                "users": [{"name": e.role, "user": {"exec": auth}}]},
            "Kubeconfig differs from the operator session or live EKS endpoint.")


def inventory(operator, path, api, kind, plural, namespace="trove", *, explicit_types=False):
    base = "/api/v1" if api == "v1" else "/apis/" + api
    if namespace:
        base += "/namespaces/" + namespace
    doc = read_object(operator.c.run("kubectl", "--kubeconfig", str(path), "get", "--raw", base + "/" + plural))
    meta = doc.get("metadata")
    require(doc.get("apiVersion") == api and doc.get("kind") == kind + "List" and isinstance(meta, dict)
            and meta.get("continue", "") == "" and type(meta.get("remainingItemCount", 0)) is int
            and meta.get("remainingItemCount", 0) == 0 and isinstance(doc.get("items"), list),
            f"Expected a complete typed {kind}List.")
    result = {}
    for item in doc["items"]:
        metadata = item["metadata"]
        name = metadata["name"]
        require(item.get("kind", None if explicit_types else kind) == kind and
                item.get("apiVersion", None if explicit_types else api) == api and setup.text_value(name)
                and metadata.get("namespace") == namespace and name not in result and matches(metadata["uid"], UID),
                f"Invalid or duplicate {kind}.")
        settled(not metadata.get("deletionTimestamp"), f"The {kind} {name} is terminating.")
        result[name] = item
    return result


def archive_generation_binding(e, outputs):
    generation = e.data["site"].get("archive_generation")
    try:
        setup.archive_generation.require_applied(generation, outputs)
    except ValueError as error:
        raise setup.Stop(str(error)) from None
    return generation


def barman_evidence(operator, path, infrastructure):
    """Observe the protected archive through the scoped, typed Kubernetes reader."""
    e = operator.e
    outputs = {name: value["value"] for name, value in infrastructure["outputs"].items()}
    require(outputs["account_id"] == e.account and outputs["region"] == e.region and
            outputs["cluster_name"] == e.cluster and outputs["recovery_policy"]["mode"] == "bounded",
            "Expected the applied protected recovery environment.")
    generation = archive_generation_binding(e, outputs)
    bucket = verify_aws_runtime_plan.applied_backup_bucket(infrastructure, outputs, e.name)
    # As the API server returns it, with the defaults of the plugin's CRD.
    expected = {
        "configuration": {"destinationPath": f"s3://{bucket}/databases", "s3Credentials": {"inheritFromIAMRole": True},
                          "wal": {"compression": "gzip"}, "data": {"compression": "gzip"}},
        "instanceSidecarConfiguration": {"logLevel": "info", "retentionPolicyIntervalSeconds": 1800,
                                         "resources": {"requests": {"cpu": "10m", "memory": "64Mi"},
                                                       "limits": {"cpu": "500m", "memory": "512Mi"}}},
    }

    def snapshot():
        stores = inventory(operator, path, "barmancloud.cnpg.io/v1", "ObjectStore", "objectstores", explicit_types=True)
        clusters = inventory(operator, path, "postgresql.cnpg.io/v1", "Cluster", "clusters", explicit_types=True)
        require(set(stores) == {"trove-backup"} and set(clusters) == {"trove-db", "keycloak-db"},
                "Expected one protected ObjectStore and both database clusters.")
        store = stores["trove-backup"]
        require(setup.encode(store["spec"]) == setup.encode(expected), "Unexpected Barman configuration or retention.")
        backups = inventory(operator, path, "postgresql.cnpg.io/v1", "Backup", "backups", explicit_types=True)
        now = datetime.datetime.now(datetime.timezone.utc)
        observed = {"store": [store["metadata"]["uid"], store["spec"]]}
        for name, cluster in clusters.items():
            spec = cluster["spec"]
            plugins = setup.archive_generation.plugins(generation, name)
            require(setup.encode(spec.get("plugins")) == setup.encode(plugins) and "backup" not in spec,
                    "Unexpected database archive target or autonomous backup settings.")
            role = outputs.get(name.replace("-", "_") + "_backup_role_arn")
            annotation = "eks.amazonaws.com/role-arn"
            template = spec.get("serviceAccountTemplate", {}).get("metadata", {}).get("annotations", {})
            require(role == f"arn:aws:iam::{e.account}:role/trove-{e.name}-{name}-backup" and
                    template.get(annotation) == role, "Database service account template differs from the applied role.")
            account = read_object(operator.c.run("kubectl", "--kubeconfig", str(path), "get", "--raw",
                                                 f"/api/v1/namespaces/trove/serviceaccounts/{name}"))
            meta = account.get("metadata", {})
            require(account.get("apiVersion") == "v1" and account.get("kind") == "ServiceAccount" and
                    meta.get("namespace") == "trove" and meta.get("name") == name and matches(meta.get("uid"), UID) and
                    setup.text_value(meta.get("resourceVersion")) and not meta.get("deletionTimestamp") and
                    meta.get("annotations", {}).get(annotation) == role, "Unexpected database backup service account.")
            try:
                setup.archive_generation.require_archiving(cluster, operator.c.run(
                    "kubectl", "--kubeconfig", str(path), *setup.archive_generation.query_arguments(
                        cluster, setup.archive_generation.DATABASES[name], setup.archive_generation.ARCHIVING_QUERY)).decode())
                setup.archive_generation.require_volume_space(cluster, operator.c.run(
                    "kubectl", "--kubeconfig", str(path), *setup.archive_generation.exec_arguments(
                        cluster, *setup.archive_generation.VOLUME_COMMAND)).decode())
                backup = setup.archive_generation.required_backup_state(e.activation_record, cluster, backups.values(), generation, now)
            except ValueError as error:
                raise setup.Stop(str(error)) from None
            if backup == "running":
                raise setup.Running(f"Waiting for the running base backup of the database {name}.")
            observed[name] = [cluster["metadata"]["uid"], spec["plugins"], template[annotation]]
            observed[name + "-account"] = [meta["uid"], meta["annotations"][annotation]]
        require(len({entry[0] for entry in observed.values()}) == 5 and all(
            setup.text_value(obj["metadata"].get("resourceVersion")) for obj in [store, *clusters.values()]),
            "Missing or ambiguous archive object identity.")
        return setup.sha(setup.encode([e.account, e.region, e.cluster, observed]))

    digest = snapshot()
    require(snapshot() == digest, "Archive identity or configuration changed during inspection.")
    return digest


def image(e, name="server"):
    return f"{set_aws_revision.CANDIDATE[name][1]}@{e.digests[name]}"


def require_applied_root(operator, root, saved):
    """The live root is the one that OpenTofu applied, with the reviewed candidate if it selects one. Returns whether it does."""
    source, e = root["spec"]["source"], operator.e
    # The provider removes the UID and every other server-side field from the object it stores, so the state can only
    # name the root. The evidence carries the live UID, which setup compares between the plan and the start of the apply.
    require(all(saved["object"]["metadata"][key] == root["metadata"][key] for key in ("name", "namespace"))
            and isinstance(source["kustomize"]["patches"], list) and source["kustomize"]["patches"]
            and applied_root_spec(root, root) == applied_root_spec(saved["object"], root),
            "Live root identity or applied specification differs.")
    staged = bool(source["kustomize"].get("commonAnnotations"))
    expected = setup.configured_root_source(e.revision)
    if staged:
        operator.candidate_matches(root)
        expected["kustomize"].update(set_aws_revision.patch(e.revision, e.digests, e.validator)["spec"]["source"]["kustomize"])
    require(setup.root_source(root) == expected, "Unexpected root source or revision.")
    return staged


def applied_root_spec(root, live):
    """The spec that OpenTofu applied. A deployment sets the revision and the candidate, and a pause turns automated sync off."""
    source = {key: value for key, value in root["spec"]["source"].items() if key != "targetRevision"}
    source["kustomize"] = {key: value for key, value in source["kustomize"].items() if key != "commonAnnotations"}
    return setup.unpaused_spec({**root["spec"], "source": source}, live["spec"])


# A quoted value with its escaped quotes, also inside a string that is itself escaped. The closing quote can be cut off.
QUOTED = r"""(?:\\"(?:\\\\(?:\\.)?|\\[^"\\]|[^\\])*(?:\\")?|"(?:\\.|[^"\\])*"?|'(?:\\.|[^'\\])*'?)"""
# Only these endings belong to the name of a credential. Others make another word, such as keycloak or secretsmanager.
CREDENTIAL_NAME = (r"(?:password|passwd|pwd|passphrase|secret|token|key|credential)"
                   r"(?:s|\d|v(?=\d)|id|ring|base|string|value|data|hash|json|file)*(?:[_.-][\w.-]*)?")
QUOTE = r"""(?:\\*["'])?"""
VALUE = rf"""(?:{QUOTED}|\\\\+"[^"]*"?|[^\s}}]+)"""
# How YAML or JSON names a credential: as a key, in the name of an entry whose value is another field, or as an option.
NAMED = rf"""(?i){CREDENTIAL_NAME}{QUOTE}\s*[:=]|\bname{QUOTE}\s*[:=]\s*{QUOTE}[\w.-]*{CREDENTIAL_NAME}(?![\w.-])|(?<![\w-])--?[\w.-]*{CREDENTIAL_NAME}(?![\w.-])"""
# A line of YAML or JSON is indented or begins with a key, a list item, a quote or a bracket that holds no log level.
STRUCTURED = r"""\s*$|\s+\S|-\s|[\w.-]+:(?:\s|$)|(?!\[\s*[A-Z]+\s*\])[][{}"'\\]"""
# What a log puts before a message: the time, and then the level, the process and the logger.
LOG_PREFIX = (r"\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:[.,]\d+)?(?:Z|[+-]\d\d:?\d\d)?\s"
              r"(?:\s*\[?[A-Z]+\]?\s(?:\s*\d+ --- (?:\[[^]]*\]\s*)+(?:[\w.$]+\s*: )?)?)?")
# Where YAML or JSON begins within a line.
INLINE = rf"""(?i)\{{|\[(?=\s*[][{{"'\\])|\b(?:name|value){QUOTE}\s*[:=]"""
LEFT_OUT = "structured output that names a credential left out]"


def redacted(text):
    """A message of the cluster in one line. See redacted_lines."""
    return " ".join(filter(None, redacted_lines(text)))[:300]


def redacted_lines(text):
    """Cluster output for the operator, without what looks like a credential or an email address.

    YAML and JSON that name a credential are left out completely, because the value can stand in another field or line. Of
    the other text this covers values after a name such as password or token, also in quotes and over several lines, with a
    list or object up to the end of the line and after an option such as --password, Bearer and Basic credentials, and
    words of credential characters that are long: at least 40 characters, as the generated passwords and keys have, or 20
    with a digit. The text therefore also loses identifiers and digests. Names of Java classes remain.
    """
    lines = []
    for structured, block in itertools.groupby(text.splitlines(), is_structured):
        block = list(block)
        # What follows an entry of the line before can be its value.
        if structured and (lines and lines[-1].endswith(LEFT_OUT) or len(block) > 1 and re.search(NAMED, "\n".join(block))):
            lines.append(f"[{len(block)} lines of {LEFT_OUT}")
        else:
            lines.extend(map(shortened, block))
    text = "\n".join(lines)
    text = re.sub(rf"""(?i)\b(bearer|basic)\s+(?:{QUOTED}|[^\s"',;\\]+)""", r"\1 [redacted]", text)
    text = re.sub(rf"""(?i)((?<![\w-])--?[\w.-]*{CREDENTIAL_NAME}(?![\w.-])(?:\s+|{QUOTE}\s*,\s*))(?!--)(?:{VALUE}|\S+)""", r"\1[redacted]", text)
    text = re.sub(rf"""(?i)({CREDENTIAL_NAME}{QUOTE}\s*[:=]\s*)(?:[\[{{].*|{VALUE}|\S+)""", r"\1[redacted]", text)
    text = re.sub(r"://[^/\s@]+@", "://[redacted]@", text)
    text = re.sub(r"[^\s@\"'<>()=,;]+@[^\s@\"'<>()=,;]+", "[redacted]", text)
    text = re.sub(r"[A-Za-z0-9+/=_~.-]{20,}", lambda word: "[redacted]" if re.search(r"\d", word[0]) or len(word[0]) >= 40 and
                  not re.fullmatch(r"([a-z]+\.){2,}[A-Za-z]+\.?", word[0]) else word[0], text)
    return [line[:300] for line in text.split("\n")]


def is_structured(line):
    """Whether the message of a line is part of YAML or JSON."""
    return re.match(STRUCTURED, re.sub(f"^{LOG_PREFIX}", "", line)) is not None


def shortened(line):
    """One printable line up to the YAML or JSON in it that names a credential."""
    line = " ".join("".join(c if c.isprintable() else " " for c in line).split())
    # The patterns take quadratic time on a long word. A word that the cut divides could be too short to be recognized.
    if len(line) > 1000:
        line = line[:1000].rpartition(" ")[0] or "[redacted]"
    inline = re.search(INLINE, line)
    return line[:inline.start()] + f"[{LEFT_OUT}" if inline and re.search(NAMED, line[inline.start():]) else line


def failed_containers(operator, path, job):
    """The failed containers of the Job's latest failed Pod with the end of their logs."""
    kubectl = ("kubectl", "--kubeconfig", str(path))
    pods = [pod for pod in read_object(operator.c.run(*kubectl, "get", "--raw", "/api/v1/namespaces/trove/pods"))["items"]
            if any((ref["kind"], ref["name"]) == ("Job", job) for ref in pod["metadata"].get("ownerReferences", []))]
    for pod in sorted(pods, key=lambda pod: pod["metadata"].get("creationTimestamp", ""), reverse=True):
        lines, name = [], pod["metadata"]["name"]
        for container in [status for key in ("initContainerStatuses", "containerStatuses") for status in pod["status"].get(key) or []]:
            ended, waiting = (container.get("state", {}).get(key) or {} for key in ("terminated", "waiting"))
            if waiting.get("reason") not in (None, "PodInitializing", "ContainerCreating"):
                lines.append(f"Container {container['name']} of Pod {name}: {waiting['reason']}.")
            if not ended.get("exitCode"):
                continue
            lines.append(f"Container {container['name']} of Pod {name}: {ended.get('reason')}, exit code {ended['exitCode']}.")
            shown = LOGGED.get(container["name"])
            if shown is None:
                lines.append("  Its log is not shown.")
                continue
            try:
                log = operator.c.run(*kubectl, "logs", name, "--namespace", "trove", "--container", container["name"], f"--tail={LOG_TAIL}")
            except Stop:
                lines.append("  Its log could not be read.")
                continue
            log = log.decode(errors="replace").splitlines()
            if len(log) >= LOG_TAIL:
                # The limit can cut YAML or JSON after the name of a credential.
                log = list(itertools.dropwhile(is_structured, log))
            log = [line for line in redacted_lines("\n".join(log)) if line and (re.search(shown, line) or line.endswith(LEFT_OUT))]
            lines.extend("  " + line for line in log[-LOG_LINES:])
        if lines:
            return lines
    return []


def failed_sync(operator, path, app):
    """What failed in the last sync of an Application: its resources, and for a hook Job of Trove the container and its log."""
    status = app.get("status", {})
    state = status.get("operationState") or {}
    failed = [item for item in (state.get("syncResult") or {}).get("resources") or []
              if item.get("status") == "SyncFailed" or item.get("hookPhase") in ("Failed", "Error")][:5]
    if not failed:
        messages = [state.get("message")] + [c.get("message") for c in status.get("conditions") or [] if c["type"] == "SyncError"]
        return [redacted(message) for message in messages if message]
    lines = []
    for item in failed:
        lines.append(f"{item['kind']} {item['name']}: {redacted(item.get('message') or 'failed')}")
        if item["kind"] == "Job" and item["name"] in HOOKS:
            try:
                lines.extend(failed_containers(operator, path, item["name"]))
            except (Stop, LookupError, TypeError, ValueError, AttributeError):
                lines.append("Its Pods could not be read.")
    return lines


def require_no_failed_sync(operator, path, apps):
    """Look at every Application before the wait stops at the first one that is not settled, usually the root.

    A failed sync that Argo CD does not retry is final. While it retries, the failure is only reported.
    """
    failed = setup.given_up_syncs(apps)
    if failed:
        raise Stop("\n".join(line for name, app in failed.items() for line in (
            f"Argo CD gave up the sync of the Application {name}: {setup.given_up_sync(app)}. Correct the cause and sync it again.",
            *failed_sync(operator, path, app))))
    for name, app in apps.items():
        state = app.get("status", {}).get("operationState") or {}
        if app.get("operation") and state.get("phase") == "Running" and state.get("retryCount"):
            raise Settling("\n".join((f"Argo CD retries the failed sync of the Application {name}, retry {state['retryCount']}.",
                                      *failed_sync(operator, path, app))))


def degraded_resources(status):
    """The first Degraded resources of an Application with the message of their health rule, such as failed archiving of a
    database."""
    entries = [item for item in status.get("resources") or [] if isinstance(item, dict) and
               isinstance(item.get("health"), dict) and item["health"].get("status") == "Degraded"]
    return "".join(f" Degraded {item.get('kind')} {item.get('name')}: {redacted(str(item['health'].get('message') or ''))}"
                   for item in entries[:3])


def observed_application(app):
    """What this check reads of an Application. Argo CD raises the resource version every few minutes without a change."""
    metadata, status = app["metadata"], app.get("status", {})
    return ([metadata.get(key) for key in ("uid", "name", "namespace", "deletionTimestamp")], app["spec"], app.get("operation"),
            status.get("sync"), status.get("health", {}).get("status"), setup.given_up_sync(app))


def activated_candidate(value):
    """Whether the activation marker names a candidate that the validation of certificate_candidate in aws-cluster accepts."""
    checks = {"revision": set_aws_revision.commit, "fhir_validator_identity": set_aws_revision.identity} | {
        name: set_aws_revision.digest for name in ("server_digest", "web_digest", "fhir_validator_digest", "document_extractor_digest")}
    if not isinstance(value, dict) or value.keys() != checks.keys() or value["revision"] == "0" * 40:
        return False
    try:
        for name, check in checks.items():
            check(value[name])
    except (TypeError, argparse.ArgumentTypeError):
        return False
    return True


def applications(operator, path, state, apps, stage, phase):
    """Compare the applied root with live Applications, including deployment-owned inputs."""
    e = operator.e
    root = apps.get("root-aws")
    initial = resource(state, "terraform_data", "initial_revision")
    if stage != "argocd" or phase == "verify" or initial:
        require(initial and initial["input"] == initial["output"] and matches(initial["input"], r"[a-f0-9]{40}"),
                "Missing persisted bootstrap revision.")
    saved = resource(state, "kubernetes_manifest", "root")
    marker = resource(state, "terraform_data", "certificate_activation", 0)
    try:
        setup.archive_generation.require_existing_root(resource(state, "terraform_data", "site_values"))
    except ValueError as error:
        raise setup.Stop(str(error)) from None
    if root is None:
        require((stage == "argocd" or stage == "cluster-closed" and phase == "prepare")
                and not apps and saved is None and marker is None and (not initial or initial["input"] == e.revision),
                "Root absence is valid only before the first closed root.")
        return False, False, "closed"

    require(saved and marker and setup.encode(marker["input"]) == setup.encode(marker["output"]),
            "Missing or inconsistent applied root or activation marker.")
    applied = marker["input"]
    ready = applied["ready"]
    issuing = applied["generation"] is not None
    candidate = e.certificate_candidate() if issuing else None
    # An automatic deployment changes only the live root, which require_applied_root compares with the descriptor's candidate.
    # The marker names the candidate of the last cluster stage until this stage applies the present one.
    if (stage, phase) == ("cluster", "prepare") and ready and e.activation_record is not None and activated_candidate(applied["candidate"]):
        candidate = applied["candidate"]
    require(type(ready) is bool and (not ready or issuing) and applied == {
        "generation": e.certificate["generation"] if issuing else None, "candidate": candidate, "ready": ready},
        "Applied certificate activation differs from this candidate.")
    require((not ready or stage in ACTIVATION) and (ready or stage != "deployment"
            and (stage != "cluster" or phase == "prepare")), "Unexpected applied consumer gate.")
    public = ready and resource(state, "terraform_data", "site_values")["input"]["public_access"] == "true"
    expected = stage in ("certificate-first-use", "certificate-ready", *ACTIVATION)
    if stage == "certificate-issuance":
        expected = phase == "verify" or issuing
    require(issuing == expected,
            "Unexpected applied issuance stage.")

    staged = require_applied_root(operator, root, saved)
    require(staged or stage in ("argocd", "cluster-closed") or stage == "candidate-staging" and phase == "prepare",
            "Closed root has no immutable candidate.")
    if staged or phase == "verify":
        require_no_failed_sync(operator, path, apps)
    settled(not root.get("operation"), "The Application root-aws has not reconciled: operation running.")
    overlay = e.data["site"]["overlay"]
    # As in terraform/aws-cluster/site.tf. The apps have no disposable overlay.
    infrastructure = overlay + ("-disposable" if e.data["recovery_policy"]["mode"] == "disposable" else "")
    if staged:
        settled({"infrastructure", "apps", "traefik"} <= apps.keys(), "Missing candidate Applications.")
    for name, suffix in (("root-aws", "argocd-apps/aws"), ("infrastructure", "infrastructure/" + infrastructure),
                         ("apps", "apps/" + (overlay if ready else "closed"))):
        if name not in apps:
            continue
        app = apps[name]
        child = app["spec"]
        src = child["source"]
        require(not child.get("sources") and child["project"] == "trove" and
                child["destination"] == {"server": "https://kubernetes.default.svc",
                                         "namespace": "argocd" if name == "root-aws" else "trove"}
                and src["path"] == "TroveInfrastructure/" + suffix and src["repoURL"] == set_aws_revision.REPOSITORY,
                "Unexpected Application source, project or destination.")
        if staged:
            # The status describes the source in comparedTo until Argo CD compares the new one. The root comes first:
            # the specs of its children are current only after it has synchronized.
            status = app.get("status", {})
            sync, health = status.get("sync", {}), status.get("health", {}).get("status")
            compared = sync.get("comparedTo", {}).get("source")
            settled(compared is None or setup.normalize_source(compared) == setup.normalize_source(src),
                    f"Argo CD has not compared the current source of the Application {name}.")
            settled(not app.get("operation") and sync.get("status") == "Synced" and (not ready or health == "Healthy"),
                    f"The Application {name} has not reconciled: {sync.get('status')}, {health}, "
                    f"{'operation running' if app.get('operation') else 'no operation'}."
                    + degraded_resources(status))
            require(src["targetRevision"] == sync["revision"] == e.revision,
                    f"The Application {name} synchronized another revision.")
        if name == "infrastructure":
            components = src["kustomize"]["components"]
            require(setup.text_list(components) and "../components/certificate-publication" in components and
                    ("../components/consumers-closed" in components) is not ready and
                    ("../components/consumers-internal" in components) is (ready and not public) and
                    ("../components/certificate-issuance" in components) is issuing and
                    "../components/staging-certificate" not in components and
                    src["kustomize"]["images"] == [image(e) if staged else INACTIVE_IMAGE],
                    "Infrastructure gate or publisher image differs.")
        if name == "apps" and staged:
            require(src["kustomize"]["images"] == [image(e, name) for name in set_aws_revision.DIGESTS] and
                    src["kustomize"]["commonAnnotations"]["troveplatform.org/fhir-validator-identity"] == e.validator,
                    "Application images differ from the immutable candidate.")
    if "traefik" in apps:
        gateway = apps["traefik"]["spec"]
        chart, values = gateway["sources"]
        settings = chart["helm"]["valuesObject"]
        require(not gateway.get("source") and chart["chart"] == "traefik" and
                chart["repoURL"] == "https://traefik.github.io/charts" and gateway["project"] == "trove" and
                gateway["destination"] == {"server": "https://kubernetes.default.svc", "namespace": "trove"} and
                values["repoURL"] == set_aws_revision.REPOSITORY and (not staged or values["targetRevision"] == e.revision)
                and settings["deployment"]["enabled"] is public and settings["service"]["enabled"] is public,
                "Gateway settings disagree with the consumer gate.")
    return staged, issuing, "ready" if public else "internal" if ready else "closed"


def owner(item, kind, name, uid):
    refs = item["metadata"].get("ownerReferences", [])
    return len(refs) == 1 and refs[0].get("controller") is True and refs[0]["kind"] == kind and (
        refs[0]["name"], refs[0]["uid"]) == (name, uid)


def collect_images(e, *, server_only):
    """Read three indexes and two manifest/config pairs per authorized repository."""
    candidate = runtime_images.document(e.candidate_bytes, e.data["candidate_sha256"])
    require(set_aws_revision.candidate_values(candidate) == (e.revision, e.digests, e.validator),
            "Candidate identity changed.")
    registry = deploy_function.Registry()
    host = deploy_function.REGISTRY
    blobs = {}
    for component in (("server",) if server_only else set_aws_revision.CANDIDATE):
        key, repository = set_aws_revision.CANDIDATE[component]
        entry = candidate["images"][key]
        path = repository.removeprefix(host + "/")
        query = urllib.parse.urlencode({"scope": f"repository:{path}:pull", "service": host})
        token = read_object(registry.read(f"https://{host}/token?{query}"))["token"]
        require(setup.text_value(token), "Missing anonymous registry authorization.")

        def fetch(digest, *, config=False):
            set_aws_revision.digest(digest)
            kind = "blobs" if config else "manifests"
            raw = registry.read(f"https://{host}/v2/{path}/{kind}/{digest}", token,
                                None if config else deploy_function.MANIFEST_TYPES)
            value = runtime_images.document(raw, digest.removeprefix("sha256:"), schema=not config)
            blobs[digest] = raw
            return value

        fetch(entry["digest"])
        for arch in runtime_images.ARCHES:
            fetch(entry["platforms"][arch])
        for runtime in runtime_images.runtime_descriptors(entry, blobs).values():
            manifest = fetch(runtime["digest"])
            config = fetch(runtime_images.descriptor(manifest["config"], runtime_images.CONFIG), config=True)
            require(config["config"]["Labels"][deploy_function.REVISION_LABEL] == e.revision,
                    "Runtime revision label differs from the reviewed source.")
    return blobs


def node_platforms(get, selected):
    nodes = get("v1", "Node", "nodes", None)
    result = {}
    pod_uids = set()
    for group in selected.values():
        for pod in group:
            meta = pod["metadata"]
            require(meta["uid"] not in pod_uids and setup.text_value(meta.get("resourceVersion")),
                    "Ambiguous or unversioned runtime Pod.")
            pod_uids.add(meta["uid"])
            name = pod["spec"].get("nodeName")
            require(setup.text_value(name) and name in nodes, "Missing assigned Node.")
            node = nodes[name]
            meta, status = node["metadata"], node["status"]
            labels, info = meta["labels"], status["nodeInfo"]
            arch = info["architecture"]
            settled([c["status"] for c in status["conditions"] if c["type"] == "Ready"] == ["True"],
                    f"The assigned Node {name} is not ready.")
            require(meta["name"] == name and matches(meta["uid"], UID)
                    and info["operatingSystem"] == labels["kubernetes.io/os"] == "linux"
                    and arch == labels["kubernetes.io/arch"] and arch in runtime_images.ARCHES,
                    "Assigned Node has inconsistent platform evidence.")
            result[name] = (meta["uid"], arch)
    require(len({uid for uid, _ in result.values()}) == len(result), "Ambiguous Node identity.")
    return result


def verify_images(e, selected, nodes):
    first = selected.get("first-use")
    live = {name: pods for name, pods in selected.items() if name != "first-use"}
    require((live or first) and (not live or live.keys() == runtime_images.TARGETS.keys())
            and ("first-use" not in selected or first and e.certificate["source"] == "first-use"),
            "Incomplete or unauthorized runtime image selection.")
    architectures = {name: arch for name, (_, arch) in nodes.items()}
    try:
        blobs = collect_images(e, server_only=not live)
        for group, first_use in ((live, False), ({"first-use": first} if first else {}, True)):
            if group:
                source = runtime_images.verify_runtime_images(e.candidate_bytes, e.data["candidate_sha256"],
                    blobs, group, architectures, first_use=first_use)
                require(source == e.revision, "Runtime source differs from the reviewed candidate.")
        if first:
            publication_record(e, first[0], architectures, blobs)
    except urllib.error.HTTPError as error:
        error.close()
        settled(error.code < 500 and error.code != 429, f"The image registry answered with HTTP {error.code}.")
        raise Stop(f"The image registry refused a pinned image (HTTP {error.code}).") from None
    except (urllib.error.URLError, ConnectionError, TimeoutError) as error:
        raise Settling("The image registry did not answer.") from error
    except (deploy_function.Refused, OSError, LookupError, TypeError, ValueError, AttributeError,
            argparse.ArgumentTypeError, RecursionError) as error:
        raise Stop("Missing or invalid runtime image evidence.") from error


def current_replicaset(deployment, replicasets, pods, selected):
    meta = deployment["metadata"]
    revision = "deployment.kubernetes.io/revision"
    owned = [rs for rs in replicasets.values() if owner(rs, "Deployment", meta["name"], meta["uid"])]
    active = [rs for rs in owned if rs["spec"]["replicas"] or rs.get("status", {}).get("replicas")]
    uids = {rs["metadata"]["uid"] for rs in owned}
    children = {name for name, pod in pods.items() if any(
        ref["uid"] in uids for ref in pod["metadata"].get("ownerReferences", []))}
    settled(len(active) == 1, f"Expected one active ReplicaSet of {meta['name']}.")
    rs = active[0]
    identity, spec, status = rs["metadata"], rs["spec"], rs.get("status", {})
    labels = spec["selector"]["matchLabels"]
    # The lists are read one after another, so a Pod or ReplicaSet of the previous rollout can still appear here.
    settled(not deployment["spec"].get("paused") and not deployment["status"].get("unavailableReplicas")
            and matches(meta["annotations"][revision], r"[1-9][0-9]*")
            and identity["annotations"][revision] == meta["annotations"][revision]
            and setup.encode(spec["template"]["spec"]) == setup.encode(deployment["spec"]["template"]["spec"])
            and status.get("observedGeneration") == identity["generation"]
            and spec["replicas"] == status.get("replicas") == status.get("readyReplicas") == len(selected)
            and children == {pod["metadata"]["name"] for pod in selected}
            and not spec["selector"].get("matchExpressions") and labels
            and all(owner(pod, "ReplicaSet", identity["name"], identity["uid"])
                    and labels.items() <= pod["metadata"]["labels"].items() for pod in selected),
            f"ReplicaSet or Pod ownership of {meta['name']} differs from the rollout.")
    return rs


def database_service(name, service):
    """A Service of the two databases, which the closed site keeps."""
    return matches(name, r"(trove|keycloak)-db-(r|ro|rw)") and service["spec"]["type"] == "ClusterIP" and not service["spec"].get("externalIPs")


def retained_job(name, job, crons):
    """Argo CD never prunes a hook, the Jobs of a restore stay for a day, and the suspended publisher keeps its last
    successful and failed Jobs. Such a Job belongs to no controller, or to exactly the publisher's schedule."""
    meta = job["metadata"]
    if name in HOOKS and "argocd.argoproj.io/hook" in meta.get("annotations", {}) or (
            match := re.fullmatch(RESTORE_JOB, name)) and meta.get("generateName") == match[1]:
        return not meta.get("ownerReferences")
    return PUBLISHER in crons and owner(job, "CronJob", PUBLISHER, crons[PUBLISHER]["metadata"]["uid"]) and (
        job["spec"]["template"]["spec"].get("serviceAccountName") == PUBLISHER)


def unexpected_database(name):
    return f"Unexpected database cluster {name}. Inspect and remove it first." if name not in setup.archive_generation.DATABASES else None


# What `require_closable` examines, by its kubectl name.
CLOSABLE = {"clusters.postgresql.cnpg.io": "Cluster", "services": "Service", "deployments": "Deployment", "statefulsets": "StatefulSet",
            "daemonsets": "DaemonSet", "replicasets": "ReplicaSet", "ingressroutes.traefik.io": "IngressRoute",
            "ingresses.networking.k8s.io": "Ingress", "cronjobs": "CronJob", "jobs": "Job", "pods": "Pod"}


def require_closable(apps, objects):
    """Refuse what would neither end when the site closes nor be accepted in the closed site by `consumers`.

    `objects` holds the objects of the namespace trove by kind and name. Argo CD prunes what an Application of the site lists
    as its resource. An object with a controller ends with that controller, whose kind is examined itself. The controller
    need not be found, because a schedule can start a Job while the objects are read.
    """
    managed = {(item["kind"], item["name"]) for app in apps if app["metadata"]["name"] in ("root-aws", "infrastructure", "apps", "traefik")
               for item in app.get("status", {}).get("resources") or [] if item.get("namespace") == "trove"}

    def controlled(item):
        return any(ref.get("controller") is True and ref["kind"] in objects and
                   (ref["kind"] != "Cluster" or ref["name"] in setup.archive_generation.DATABASES)
                   for ref in item["metadata"].get("ownerReferences", []))

    for name in objects["Cluster"]:
        require(not unexpected_database(name), unexpected_database(name))
    found = [f"{kind} {name}" for kind, items in objects.items() if kind != "Cluster" for name, item in items.items() if not (
        (kind, name) in managed or (database_service(name, item) if kind == "Service" else controlled(item)) or kind == "Job" and retained_job(name, item, objects["CronJob"]))]
    first = [name for name, job in objects["Job"].items() if f"Job {name}" in found and job.get("status", {}).get("succeeded") and
             job["spec"]["template"]["spec"].get("serviceAccountName") == PUBLISHER]
    require(not found, "The closed site would refuse what no Application manages: " + ", ".join(sorted(found)) + ". Inspect and remove it first." +
            "".join(f" The Job {name} is the finished first publication of the certificate. The certificate is stored, so this Job may be removed."
                    for name in first))


def consumers(e, get, routes, jobs, pods, crons, gate):
    deployments = get("apps/v1", "Deployment", "deployments")
    services = get("v1", "Service", "services")
    ingress = get("networking.k8s.io/v1", "Ingress", "ingresses")
    require(not ingress, "Unexpected Kubernetes ingress: " + ", ".join(sorted(ingress)) + ".")
    if gate == "internal":
        require(not routes and "traefik" not in deployments and
                all(service["spec"]["type"] == "ClusterIP" and not service["spec"].get("externalIPs") for service in services.values()),
                "A public route remains.")
        settled({"keycloak", "trove-server"} <= deployments.keys(), "Keycloak or the server is missing.")
        require(deployments["trove-server"]["spec"]["replicas"] == 0 and crons["trove-artifact-cleanup"]["spec"]["suspend"] is True,
                "The server or the artifact cleanup runs before the databases are verified.")
        return {}, {}
    if gate == "ready":
        host = f"Host(`{e.data['hostname']}`)"
        expected_routes = {"auth-ingress", "trove-ingress", "http-redirect"}
        require(routes.keys() <= expected_routes, "Unexpected gateway route.")
        settled(routes.keys() == expected_routes and "traefik" in services and
                {*runtime_images.TARGETS, "traefik", "keycloak"} <= deployments.keys(), "Gateway or consumers are missing.")
        require(all(routes[name]["spec"]["tls"]["secretName"] == SERVING and
                    [rule["match"] for rule in routes[name]["spec"]["routes"]] == expected
                    for name, expected in (("auth-ingress", [host + " && PathPrefix(`/auth`)"]),
                                           ("trove-ingress", [host, host + " && PathPrefix(`/api`) && !PathPrefix(`/api/v0/health/ready`)"]))) and
                services["traefik"]["spec"]["type"] == "LoadBalancer", "Gateway differs from the authorized routes.")
        settled(services["traefik"].get("status", {}).get("loadBalancer", {}).get("ingress"),
                "The load balancer of the gateway has no address.")
        replicasets = get("apps/v1", "ReplicaSet", "replicasets")
        workloads, controllers = {}, {}
        for name, targets in {**runtime_images.TARGETS, "traefik": {}, "keycloak": {}}.items():
            deployment = deployments[name]
            status, spec = deployment.get("status", {}), deployment["spec"]
            require(type(spec["replicas"]) is int and spec["replicas"] > 0 and
                    all([c["image"] for c in spec["template"]["spec"]["containers"] if c["name"] == container]
                        == [image(e, component)] for container, component in targets.items()), f"The Deployment {name} differs.")
            settled(status.get("observedGeneration") == deployment["metadata"]["generation"] and
                    all(status.get(key) == spec["replicas"] for key in
                        ("updatedReplicas", "availableReplicas", "readyReplicas", "replicas")),
                    f"The rollout of {name} is not complete.")
            require(not spec["selector"].get("matchExpressions"), "Unsupported consumer selector.")
            labels = spec["selector"]["matchLabels"]
            selected = [pod for pod in pods.values() if labels and all(
                pod["metadata"].get("labels", {}).get(key) == val for key, val in labels.items())]
            settled(len(selected) == spec["replicas"], f"Missing or lingering Pods of {name}.")
            if targets:
                rs = current_replicaset(deployment, replicasets, pods, selected)
                controllers[name] = (deployment, rs)
                if name == "trove-server":
                    annotation = "troveplatform.org/fhir-validator-identity"
                    metadata = [controller["spec"]["template"].get("metadata", {}) for controller in (deployment, rs)]
                    metadata.extend(pod["metadata"] for pod in selected)
                    require(all(meta.get("annotations", {}).get(annotation) == e.validator for meta in metadata),
                            "Live validator identity differs from the reviewed candidate.")
                workloads[name] = sorted(selected, key=lambda pod: pod["metadata"]["name"])
                for container, component in runtime_images.INIT_TARGETS.get(name, {}).items():
                    require([c["image"] for c in spec["template"]["spec"]["initContainers"] if c["name"] == container]
                            == [image(e, component)], "Consumer trust image differs.")
            for pod in selected:
                settled(pod["status"]["phase"] == "Running" and
                        [c["status"] for c in pod["status"].get("conditions", []) if c["type"] == "Ready"] == ["True"],
                        f"A Pod of {name} is not ready.")
                require(all([c["image"] for c in pod["spec"]["containers"] if c["name"] == container]
                        == [image(e, component)] for container, component in targets.items()),
                    "Consumer Pods are not running the staged images.")
        return workloads, controllers

    # The gateway is an Application of its own, whose resources can remain for a while after the others have synchronized.
    remaining = {"IngressRoute": routes, "Deployment": deployments} | {
        kind: get("apps/v1", kind, kind.lower() + "s") for kind in ("StatefulSet", "DaemonSet", "ReplicaSet")}
    names = ", ".join(f"{kind} {name}" for kind, items in remaining.items() for name in sorted(items))
    settled(not names, f"Consumer controller or route remains: {names}.")
    for name, service in services.items():
        settled(database_service(name, service), f"Consumer Service remains: {name}.")
    # The artifact copy and the backup alert, each with the service account of its name.
    backups = ("trove-artifact-backup", "trove-backup-alert")
    settled(crons.keys() <= {*backups, PUBLISHER}, "Unexpected scheduled consumer.")

    def check_infrastructure(spec):
        require(not any(volume.get("secret", {}).get("secretName") in (SERVING, ISSUED)
                        for volume in spec.get("volumes", [])) and
                not any(c["image"].startswith("ghcr.io/schmiedmayerlab/trove-") or c["name"] == "publish-certificate"
                        or "publish-certificate" in c.get("command", []) + c.get("args", [])
                        for field in ("containers", "initContainers", "ephemeralContainers") for c in spec.get(field, [])),
                "Consumer or publisher remains in an infrastructure workload.")

    for backup in backups:
        if backup in crons:
            backup_pod = crons[backup]["spec"]["jobTemplate"]["spec"]["template"]["spec"]
            require(backup_pod["serviceAccountName"] == backup, "Unexpected backup identity.")
            check_infrastructure(backup_pod)
    # A retained Job has a final condition without an active or terminating Pod, and each of its Pods has finished.
    for name, job in list(jobs.items()):
        meta, status = job["metadata"], job.get("status", {})
        if retained_job(name, job, crons) and not status.get("active") and not status.get("terminating") and any(
                c["type"] in ("Complete", "Failed") and c["status"] == "True" for c in status.get("conditions", [])):
            jobs = {key: other for key, other in jobs.items() if key != name}
            pods = {key: pod for key, pod in pods.items() if not (
                owner(pod, "Job", name, meta["uid"]) and pod["status"]["phase"] in ("Succeeded", "Failed"))}
    # Closed infrastructure retains the two CloudNativePG clusters, the artifact backup and the backup alert. Everything else
    # can still finish or disappear after an apply, such as the last run of the publisher or the Job that initializes a new
    # database.
    for name, job in jobs.items():
        settled(any(backup in crons and owner(job, "CronJob", backup, crons[backup]["metadata"]["uid"]) and
                    job["spec"]["template"]["spec"]["serviceAccountName"] == backup for backup in backups),
                f"Unexpected Job remains: {name}.")
        check_infrastructure(job["spec"]["template"]["spec"])
    for name, pod in pods.items():
        account = pod["spec"].get("serviceAccountName")
        settled((account in backups and any(owner(pod, "Job", key, job["metadata"]["uid"]) and
                                            job["spec"]["template"]["spec"]["serviceAccountName"] == account
                                            for key, job in jobs.items()))
                or (account in ("trove-db", "keycloak-db") and pod["metadata"]["labels"]["cnpg.io/cluster"] == account
                    and any(ref["kind"] == "Cluster" and ref["name"] == account and ref.get("controller") is True
                            for ref in pod["metadata"].get("ownerReferences", []))), f"Unexpected consumer Pod remains: {name}.")
        check_infrastructure(pod["spec"])
    return {}, {}


def publisher(e, spec, generation, first_use=False, live=False, *, staged=True, role_arn=None):
    containers = spec["containers"]
    require(spec["serviceAccountName"] == PUBLISHER and spec["restartPolicy"] == "Never" and
            not spec.get("initContainers") and not spec.get("ephemeralContainers") and len(containers) == 1,
            "Unexpected publisher Pod.")
    # The Job's deadline, setup.publisher.JOB_DEADLINE, covers the longest wait of the publisher. A Pod deadline could end it earlier.
    require("activeDeadlineSeconds" not in spec, "The publisher Pod has a deadline of its own. Only the deadline of its Job may end it.")
    container = containers[0]
    if not staged:
        require(generation == "disabled" and not first_use and not live
                and len(spec["volumes"]) == len(container["volumeMounts"]) == 1
                and not container.get("lifecycle") and not container.get("volumeDevices"),
                "Unexpected inactive publisher template.")
    require([v["secret"]["secretName"] for v in spec["volumes"] if v["name"] == "issued-tls"] == [ISSUED]
            and [m["name"] for m in container["volumeMounts"] if
                 m["mountPath"].rstrip("/") == "/var/run/trove/tls-issued" and m.get("readOnly") is True] == ["issued-tls"],
            "Publisher must read the private issuance target.")
    expected = {"TROVE_ENVIRONMENT": e.name, "TROVE_TLS_HOSTNAME": e.data["hostname"],
                "TROVE_TLS_SECRET_ARN": e.certificate["store_arn"], "TROVE_TLS_ACTIVE_GENERATION": generation,
                "AWS_REGION": e.region}
    env = container["env"]
    if live:
        require(setup.text_value(role_arn), "Missing verified publisher role ARN.")
        expected.update(AWS_ROLE_ARN=role_arn,
                        AWS_WEB_IDENTITY_TOKEN_FILE="/var/run/secrets/eks.amazonaws.com/serviceaccount/token")
        for key, value in (("AWS_STS_REGIONAL_ENDPOINTS", "regional"), ("AWS_DEFAULT_REGION", e.region)):
            if any(entry["name"] == key for entry in env):
                expected[key] = value
    require(container["name"] == "publish-certificate" and container["image"] == (image(e) if staged else INACTIVE_IMAGE) and
            container["imagePullPolicy"] == "Always" and not container.get("envFrom") and
            container["command"] == ["./TroveServer", "publish-certificate"] and
            container.get("args", []) == (["--first-use"] if first_use else []) and
            not container.get("restartPolicy") and not container.get("restartPolicyRules") and
            len(env) == len(expected) and all(set(entry) == {"name", "value"} for entry in env) and
            {entry["name"]: entry["value"] for entry in env} == expected, "Publisher differs from the authorized template.")


def finished_publications(jobs, pods):
    """A failed publisher Job stays a refusal until an operator has inspected and removed it. A running one ends by itself."""
    running = False
    for name, job in jobs.items():
        if job["spec"]["template"]["spec"].get("serviceAccountName") == PUBLISHER:
            status = job.get("status", {})
            require(not status.get("failed") and not any(c["type"] in ("Failed", "FailureTarget") and c["status"] == "True"
                    for c in status.get("conditions", [])),
                    f"The certificate publisher Job {name} failed. Inspect and remove it first.")
            running |= not status.get("succeeded")
    for name, pod in pods.items():
        if pod["spec"].get("serviceAccountName") == PUBLISHER:
            # The Pod fails shortly before its Job does.
            job = next((ref["name"] for ref in pod["metadata"].get("ownerReferences", [])), "without a name")
            require(pod["status"].get("phase") != "Failed",
                    f"The certificate publisher Job {job} failed in Pod {name}. Inspect and remove it first.")
            running |= pod["status"].get("phase") != "Succeeded"
    if running:
        raise Publishing("A certificate publication is running.")


def completed_publication(e, job, pod):
    status = job["status"]
    require(job["metadata"]["uid"] == e.certificate.get("first_use_job_uid")
            and type(status.get("succeeded")) is int and status["succeeded"] == 1
            and not status.get("failed") and not status.get("active") and not status.get("terminating")
            and not any(status.get("uncountedTerminatedPods", {}).values())
            and not any(c["type"] in ("Failed", "FailureTarget") and c["status"] == "True" for c in status["conditions"])
            and any(c["type"] == "Complete" and c["status"] == "True" for c in status["conditions"])
            and pod["status"]["phase"] == "Succeeded", "First-use completion or Job UID differs.")


def publication_record(e, pod, architectures, blobs):
    require(architectures[pod["spec"]["nodeName"]] == "amd64", "First use requires Linux/amd64.")
    path, digest = e.evidence("server_platform_record")
    raw = path.read_bytes()
    record = read_object(raw)
    platform = read_object(e.candidate_bytes)["images"]["server"]["platforms"]["amd64"]
    require(setup.sha(raw) == digest and record["digest"] == platform and
            setup.encode(record["manifests"]) == setup.encode(read_object(blobs[platform])["manifests"]),
            "First-use runtime differs from the independent publication record.")
    runtime, = [m for m in record["manifests"] if m["platform"]["os"] == "linux"]
    manifest = runtime["digest"]
    if "server_runtime_manifest" in e.evidence_files:
        path, digest = e.evidence("server_runtime_manifest")
        raw = path.read_bytes()
        require(setup.sha(raw) == digest and raw == blobs[manifest], "Independent runtime manifest differs.")
    else:
        # The common verifier already checked the complete imageID and repository, and that the index leads to this manifest.
        # A config ID also needs the independently reviewed runtime manifest.
        image_id = pod["status"]["containerStatuses"][0]["imageID"]
        index = read_object(e.candidate_bytes)["images"]["server"]["digest"]
        require(image_id.endswith((manifest, "@" + index)), "First-use config identity requires independent manifest evidence.")


def publication(e, stage, phase, staged, issuing, ready, crons, jobs, pods, *, role_arn, closed_root=False, first_use_job_uid=None):
    cron = crons.get(PUBLISHER)
    if cron:
        require(cron["spec"]["suspend"] is not ready, "Publisher schedule differs.")
        if ready:
            finished_publications(jobs, pods)
        if cron.get("status", {}).get("active"):
            raise Publishing("A certificate publication is running.")
    if not staged and not cron:
        return
    require(cron, "Missing candidate publisher.")
    generation = e.certificate["generation"] if issuing else "disabled"
    template = cron["spec"]["jobTemplate"]["spec"]
    require(template.get("activeDeadlineSeconds") == setup.publisher.JOB_DEADLINE, "The deadline of the publisher differs.")
    if not staged:
        require(closed_root and not issuing and not ready and not cron.get("status", {}).get("lastScheduleTime")
                and not cron.get("status", {}).get("lastSuccessfulTime") and cron["spec"].get("concurrencyPolicy") == "Forbid"
                and cron["spec"].get("schedule") == "*/2 * * * *" and cron["spec"].get("timeZone") == "Etc/UTC"
                and cron["spec"].get("startingDeadlineSeconds") == 60
                and type(template.get("backoffLimit")) is int and template["backoffLimit"] == 0
                and not template.get("suspend")
                and all(type(template.get(key, 1)) is int and template.get(key, 1) == 1 for key in ("parallelism", "completions")),
                "Unexpected inactive publisher or prior publication.")
    publisher(e, template["template"]["spec"], generation, staged=staged)
    submitted = stage == "certificate-first-use" and phase == "verify"
    if not submitted and stage != "certificate-ready" and stage not in ACTIVATION:
        return
    if ready:
        for pod in pods.values():
            if pod["spec"].get("serviceAccountName") == PUBLISHER:
                # The last run before the site was closed stays until the first one of the new candidate has succeeded.
                settled(pod["spec"]["containers"][0]["image"] == image(e), "The certificate publisher has not run with the candidate.")
                first = e.certificate["source"] == "first-use" and owner(
                    pod, "Job", e.certificate["first_use_job"], e.certificate.get("first_use_job_uid"))
                publisher(e, pod["spec"], generation, first_use=first, live=True, role_arn=role_arn)
    if e.certificate["source"] != "first-use":
        require(stage in ACTIVATION, "Retained certificates do not use first-use Jobs.")
        return
    name = e.certificate["first_use_job"]
    job = jobs.pop(name, None)
    pinned_uid = first_use_job_uid if submitted else e.certificate.get("first_use_job_uid")
    require(job and matches(pinned_uid, UID) and job["metadata"]["uid"] == pinned_uid
            and not job["metadata"].get("ownerReferences") and not job.get("status", {}).get("failed")
            and not job["spec"].get("suspend"), "Missing or failed authorized first-use Job.")
    require(job["spec"].get("activeDeadlineSeconds") == setup.publisher.JOB_DEADLINE, "The deadline of the first-use Job differs.")
    for spec in (template, job["spec"]):
        require(all(type(spec.get(key, default)) is int and spec.get(key, default) == default
                    for key, default in (("parallelism", 1), ("completions", 1))) and
                type(spec["backoffLimit"]) is int and spec["backoffLimit"] == 0 and
                spec.get("completionMode", "NonIndexed") == "NonIndexed" and
                not any(key in spec for key in ("podFailurePolicy", "successPolicy", "backoffLimitPerIndex", "maxFailedIndexes")),
                "First-use Job permits retries or multiple completions.")
    publisher(e, job["spec"]["template"]["spec"], generation, first_use=True)
    children = [key for key, pod in pods.items() if owner(pod, "Job", name, job["metadata"]["uid"])]
    require(len(children) == 1 or submitted and not children, "Ambiguous first-use Pod inventory.")
    if children:
        pod = pods.pop(children[0])
        publisher(e, pod["spec"], generation, first_use=True, live=True, role_arn=role_arn)
        if not submitted:
            completed_publication(e, job, pod)
            return pod, job


def bootstrap_proof(operator, path, store, stage, publication_identity=None):
    # The reviewed plan compares both private targets to the exact seed or
    # first publication. Only identities and public evidence cross this boundary.
    plan = operator.certificate_bootstrap(stage, path)
    cert = operator.e.certificate
    tags = store["tags"]
    registration = {key: tags[key] for key in ("ActiveGeneration", "ClusterUID", "ServingSecretUID", "ServingBootstrap")
                    if key in tags}
    require(plan["version"] == store["current"] == cert.get("current_version")
            and plan["fingerprint"] == cert.get("leaf_sha256") and plan["registration"] == registration
            and plan["intent"] == tags.get("BootstrapIntent"), "Certificate bootstrap proof differs from the store.")
    if registration:
        require(plan["cluster_uid"] == tags["ClusterUID"] and plan[SERVING]["uid"] == tags["ServingSecretUID"]
                and matches(plan[ISSUED]["uid"], UID) and plan[ISSUED]["uid"] != plan[SERVING]["uid"]
                and all(matches(plan[name]["resource_version"], r"[0-9]+") for name in (ISSUED, SERVING)),
                "Bootstrap did not verify the registered TLS targets.")
    if stage == "certificate-ready":
        require(registration and publication_identity and publication_identity["job_uid"] == cert["first_use_job_uid"]
                and all(plan["publication"].get(key) == value for key, value in publication_identity.items()),
                "Bootstrap publication proof differs.")


def issuance_metadata(operator, path, store):
    # Select only the identity and the two registration annotations. In
    # particular, annotations as a whole can contain a last-applied Secret.
    projection = ('go-template={{.apiVersion}}|{{.kind}}|{{.type}}|{{.metadata.namespace}}|{{.metadata.name}}|'
                  '{{.metadata.uid}}|{{if .metadata.deletionTimestamp}}deleting{{end}}|'
                  '{{with .metadata.annotations}}{{with index . "trove.schmiedmayerlab.org/tls-generation"}}{{.}}{{end}}{{end}}|'
                  '{{with .metadata.annotations}}{{with index . "trove.schmiedmayerlab.org/tls-version"}}{{.}}{{end}}{{end}}')
    for name in (ISSUED, SERVING):
        raw = operator.c.run("kubectl", "--kubeconfig", str(path), "get", "secret", name, "-n", "trove", "-o", projection)
        api, kind, target_type, namespace, target, uid, deleting, generation, version = raw.decode().split("|")
        require((api, kind, target_type, namespace, target) == ("v1", "Secret", "kubernetes.io/tls", "trove", name)
                and matches(uid, UID) and not deleting, "Unexpected TLS target.")
        if name == SERVING:
            require(uid == store["tags"]["ServingSecretUID"] and generation == operator.e.certificate["generation"]
                    and version == (store["current"] or ""), "Serving target differs from registration.")
        else:
            require(uid != store["tags"]["ServingSecretUID"] and not generation and not version,
                    "Issuance target conflicts with serving registration.")


def targets(operator, path, store, stage, phase, certificates, issuing, publication_identity=None, *, legacy=None):
    e = operator.e
    cert = e.certificate
    first = cert["source"] == "first-use"
    tags = store["tags"]
    platform = certificates.get("trove-main-tls-cert")
    legacy_certificate = legacy.get("certificate") if legacy else None
    if legacy_certificate is not None:
        require(stage == "cluster-closed" and phase == "prepare" and not issuing and platform and
                operator.certificate_identity({"apiVersion": "cert-manager.io/v1", "kind": "Certificate", **platform}) == legacy_certificate,
                "Legacy Certificate inventory differs from the exact verified pre-disarm identity.")
    require(bool(platform) == (issuing or legacy_certificate is not None) and all(item is platform or item["spec"]["secretName"] not in (ISSUED, SERVING)
            for item in certificates.values()), "Unexpected issuance or competing Certificate target.")
    if issuing:
        spec = platform["spec"]
        require(spec["secretName"] == ISSUED and spec["dnsNames"] == [e.data["hostname"]]
                and spec["commonName"] == e.data["hostname"] and spec["issuerRef"] == {
                    "group": "cert-manager.io", "kind": "ClusterIssuer", "name": "letsencrypt-prod"},
                "Certificate does not target private issuance.")
        if stage != "certificate-issuance":
            settled(any(c["type"] == "Ready" and c["status"] == "True" and
                        c.get("observedGeneration") == platform["metadata"]["generation"]
                        for c in platform.get("status", {}).get("conditions", [])), "Private issuance is not ready.")
    if stage in ("argocd", "cluster-closed", "candidate-staging"):
        if "ActiveGeneration" in tags:
            require(operator.certificate_registration(path) == store, "Registration belongs to another target.")
        return
    if stage == "certificate-registration" and phase == "prepare" and "ActiveGeneration" not in tags:
        require(not first or not store["versions"], "First-use registration requires empty history.")
        bootstrap_proof(operator, path, store, stage)
        return
    if stage in ("certificate-ready", "certificate-first-use"):
        require(first, "First-use stages require first-use custody of the certificate.")
    ready = stage in ACTIVATION or not first or stage == "certificate-ready" and phase == "verify"
    bootstrap = tags.get("ServingBootstrap")
    expected = ("empty", "ready") if stage == "certificate-ready" and phase == "prepare" else (
        ("ready",) if ready else ("empty",))
    require(bootstrap in expected and operator.certificate_registration(
        path, ready=stage in ACTIVATION, confirm_intent=operator.resume_intent is None) == store,
        "Registration or bootstrap phase changed.")
    if first and stage in ("certificate-registration", "certificate-issuance", "certificate-first-use"):
        require(not cert.get("current_version") and (not store["versions"] or
                stage == "certificate-first-use" and phase == "verify"), "Unexpected prior first-use publication.")
    if stage == "certificate-ready":
        require(cert.get("current_version") and store["versions"] == {cert["current_version"]: ["AWSCURRENT"]},
                "First-use readiness requires one verified publication.")
    if not issuing:
        bootstrap_proof(operator, path, store, "certificate-registration")
    elif stage == "certificate-ready" and phase == "prepare":
        bootstrap_proof(operator, path, store, stage, publication_identity)
    else:
        issuance_metadata(operator, path, store)
        if ready:
            operator.verify_certificate(path)


def cluster_evidence(operator, path, state, store, stage, phase, *, infrastructure, first_use_job_uid=None, explicit_stage=True):
    uid = operator.cluster_uid(path)
    legacy = operator.e.certificate.get("legacy_cluster_uid")
    if legacy:
        require(legacy == uid and operator.serving_uid(path) == operator.e.certificate["legacy_serving_secret_uid"],
                "Legacy migration target differs from the pinned cluster and serving Secret.")
        operator.legacy_registration_target(path, store)

    def get(api, kind, plural, namespace="trove"):
        items = inventory(operator, path, api, kind, plural, namespace)
        if namespace and not state["resources"]:
            require(not items, f"Untracked {kind} without applied cluster resources.")
        return items

    crds = get("apiextensions.k8s.io/v1", "CustomResourceDefinition", "customresourcedefinitions", None)

    def custom(api, kind, plural, namespace="trove"):
        if plural + "." + api.split("/")[0] not in crds:
            return {}
        return get(api, kind, plural, namespace)

    apps = custom("argoproj.io/v1alpha1", "Application", "applications", "argocd")
    if stage != "argocd" or phase == "verify":
        require({"applications.argoproj.io"} <= crds.keys(), "Argo CD Application API is missing.")
        helm = resource(state, "helm_release", "argocd")
        require(helm and helm["name"] == helm["namespace"] == "argocd" and helm["status"] == "deployed",
                "Argo CD Helm bootstrap is incomplete.")
    staged, issuing, gate = applications(operator, path, state, apps, stage, phase)
    if operator.e.data["recovery_policy"]["mode"] == "bounded":
        generation = operator.e.data["site"].get("archive_generation")
        for name, cluster in custom("postgresql.cnpg.io/v1", "Cluster", "clusters").items():
            require(not unexpected_database(name), unexpected_database(name))
            require(setup.encode(cluster["spec"].get("plugins")) == setup.encode(setup.archive_generation.plugins(generation, name)),
                    f"The archive target of the database {name} differs from the applied generation.")
    if staged:
        settled({"ingressroutes.traefik.io", "certificates.cert-manager.io"} <= crds.keys(),
                "Candidate ingress or issuance API is missing.")
    routes = custom("traefik.io/v1alpha1", "IngressRoute", "ingressroutes")
    require(not custom("traefik.io/v1alpha1", "IngressRouteTCP", "ingressroutetcps")
            and not custom("traefik.io/v1alpha1", "IngressRouteUDP", "ingressrouteudps"),
            "Unexpected TCP or UDP ingress remains.")
    certificates = custom("cert-manager.io/v1", "Certificate", "certificates")
    migration = None
    if legacy and explicit_stage and (stage == "certificate-registration" or
            stage == "cluster-closed" and "ActiveGeneration" not in store["tags"]):
        migration = operator.legacy_migration_evidence(path, store, allow_live=stage == "cluster-closed" and phase == "prepare")
    for secret in custom("external-secrets.io/v1", "ExternalSecret", "externalsecrets").values():
        require(secret["spec"].get("target", {}).get("name", secret["metadata"]["name"]) not in (ISSUED, SERVING),
                "Legacy TLS restore remains active.")
    require(not custom("external-secrets.io/v1alpha1", "PushSecret", "pushsecrets"), "A secret publisher remains active.")

    def workloads():
        crons = get("batch/v1", "CronJob", "cronjobs")
        jobs = get("batch/v1", "Job", "jobs")
        pods = get("v1", "Pod", "pods")
        published = publication(operator.e, stage, phase, staged, issuing, gate != "closed", crons, jobs, pods,
                                role_arn=operator.publisher["arn"], closed_root={"root-aws", "infrastructure"} <= apps.keys(),
                                first_use_job_uid=first_use_job_uid)
        selected, controllers = consumers(operator.e, get, routes, jobs, pods, crons, gate)
        if published:
            pod, job = published
            selected["first-use"] = [pod]
            controllers["first-use"] = job
        return selected, controllers

    if staged:
        operator.publisher_account(path)
    if issuing:
        operator.check_active_policy()
    selected, controllers = workloads()
    publication_identity = None
    if selected:
        snapshot = setup.encode((selected, controllers))
        nodes = node_platforms(get, selected)
        verify_images(operator.e, selected, nodes)
        if "first-use" in selected:
            pod, = selected["first-use"]
            job = controllers["first-use"]["metadata"]
            node_uid, arch = nodes[pod["spec"]["nodeName"]]
            publication_identity = {"job_uid": job["uid"], "job_resource_version": job["resourceVersion"],
                                    "pod_uid": pod["metadata"]["uid"], "pod_resource_version": pod["metadata"]["resourceVersion"],
                                    "node_uid": node_uid, "node_platform": f"linux/{arch}"}
    targets(operator, path, store, stage, phase, certificates, issuing, publication_identity, legacy=migration)
    if selected:
        settled(node_platforms(get, selected) == nodes and setup.encode(workloads()) == snapshot,
                "Node, Pod or controller changed during runtime verification.")
    result = {"cluster_uid": uid, "consumer_gate": gate}
    if stage in ACTIVATION and operator.e.data["recovery_policy"]["mode"] == "bounded":
        result["barman_sha256"] = barman_evidence(operator, path, infrastructure)
    if migration is not None:
        result["legacy_migration"] = migration
    if stage != "argocd":
        root = apps.get("root-aws")
        live = operator.live_root(path)
        require((root is None and live is None) or root and live and live["metadata"]["uid"] == root["metadata"]["uid"],
                "Live root was replaced during inspection.")
        settled(root is None or observed_application(live) == observed_application(root),
                "Live root changed during inspection.")
        result["root_uid"] = root["metadata"]["uid"] if root else None
    require(operator.cluster_uid(path) == uid, "Cluster changed during inspection.")
    return result


def observe(operator, stage, phase, kubeconfig=None, *, first_use_job_uid=None):
    e, c = operator.e, operator.c
    require(stage in setup.STAGES and phase in ("prepare", "verify") and
            (stage in setup.CLUSTER_STAGES) == (kubeconfig is not None), "Unexpected stage, phase or kubeconfig.")
    if stage == "certificate-first-use" and phase == "verify":
        require(matches(first_use_job_uid, UID) and e.certificate.get("first_use_job_uid", first_use_job_uid) == first_use_job_uid,
                "Provide the exact first-use Job UID returned by submission.")
    else:
        require(first_use_job_uid is None, "Only first-use submission verification accepts a Job UID.")
    require(all(c.env.get(key) for key in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN")),
            "Use the existing provisioning operator session.")
    require(e.data["runtime_lifecycle"]["runtime_access_fenced"] is False,
            "Ordinary setup cannot proceed under a runtime access fence.")
    operator.preflight()
    e.binding()
    states = operator.state_objects()
    store = certificate_store(operator, stage, phase)
    evidence = {"states": states, "runtime_lifecycle": None, "certificate": store}
    if states["aws"] is None:
        require(stage == "infrastructure" and phase == "prepare" and states["aws-cluster"] is None,
                "Missing applied lifecycle or orphaned cluster state.")
        clusters = c.aws("eks", "list-clusters")
        require(setup.text_list(clusters["clusters"]) and not clusters.get("nextToken") and e.cluster not in clusters["clusters"],
                "Existing EKS deployment without applied lifecycle.")
    else:
        state = c.state("aws", states["aws"])
        values = {key: item["value"] for key, item in state["outputs"].items()}
        lifecycle = {key: values[key] for key in ("runtime_enabled", "runtime_access_fenced")}
        require(all(val is e.data["runtime_lifecycle"][key] for key, val in lifecycle.items()) and
                setup.encode(values["recovery_policy"]) == setup.encode(e.data["recovery_policy"]),
                "Applied runtime lifecycle or recovery policy differs.")
        evidence["runtime_lifecycle"] = lifecycle
        # The infrastructure stage itself records a new generation; every other stage finds it applied.
        if not (stage == "infrastructure" and phase == "prepare"):
            archive_generation_binding(e, values)
        require(values["account_id"] == e.account and values["region"] == e.region and
                values["hostname"] == e.data["hostname"] and values["hosted_zone_id"] == e.data["hosted_zone_id"]
                and values["cluster_name"] == e.cluster and values["tags"]["Environment"] == e.name
                and values["certificate_secret_arn"] == store["arn"], "State belongs to another site or certificate.")
        cluster = operator.cluster_endpoint(values)
        child = c.state("aws-cluster", states["aws-cluster"]) if states["aws-cluster"] else {"resources": []}
        if kubeconfig:
            check_config(e, kubeconfig, cluster)
            evidence.update(cluster_evidence(operator, kubeconfig, child, store, stage, phase,
                                             infrastructure=state, first_use_job_uid=first_use_job_uid))
            check_config(e, kubeconfig, cluster)
        else:
            # These stages receive no kubeconfig. An existing root must still
            # be checked against the previously generated, EKS-bound config.
            path = e.work / "kubeconfig.json"
            check_config(e, path, cluster)
            marker = resource(child, "terraform_data", "certificate_activation", 0)
            active = marker and marker["input"]["ready"] is True
            if active:
                require(stage in setup.GITHUB_STAGES, "Close the runtime before reconfiguring it.")
            inspection = "deployment" if active else "cluster-closed"
            if states["aws-cluster"] is None:
                require("ActiveGeneration" not in store["tags"] and not e.certificate.get("legacy_cluster_uid"),
                        "Registered or legacy deployment without cluster state.")
                # A missing state object is not evidence of an unused EKS cluster.
                inspection = "argocd"
            found = cluster_evidence(operator, path, child, store, inspection, "prepare", infrastructure=state, explicit_stage=False)
            check_config(e, path, cluster)
            if active:
                custody(operator, stage, phase)
                activation(operator, path, found["consumer_gate"] == "ready")
        if stage in ("credentials", *setup.CLOSED_STAGES, *ACTIVATION):
            evidence["custody_evidence_sha256"] = custody(operator, stage, phase)
        if stage == "deployment" or stage == "cluster" and e.activation_record is not None:
            activation(operator, kubeconfig, evidence["consumer_gate"] == "ready")
            evidence["activation_evidence_sha256"] = e.evidence("activation")[1]
    require(operator.state_objects() == states and operator.certificate_state() == store,
            "State identity or certificate changed during inspection.")
    e.binding()
    return {"schema_version": 2, **{key: e.data[key] for key in SITE}, "stage": stage, "phase": phase,
            "candidate_sha256": e.data["candidate_sha256"], "evidence": evidence}


def archive(operator, stage, kubeconfig):
    """Only the inspection of both Barman archives. Setup repeats it right before it resumes an interrupted activation, whose
    root can differ from the state until the apply ends."""
    e, c = operator.e, operator.c
    require(stage == "cluster" and kubeconfig is not None and e.data["recovery_policy"]["mode"] == "bounded",
            "Only the bounded cluster stage inspects its archives alone.")
    require(all(c.env.get(key) for key in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN")),
            "Use the existing provisioning operator session.")
    operator.preflight()
    e.binding()
    states = operator.state_objects()
    require(states["aws"] is not None and states["aws-cluster"] is not None, "Missing applied infrastructure or cluster state.")
    state = c.state("aws", states["aws"])
    cluster = operator.cluster_endpoint({key: item["value"] for key, item in state["outputs"].items()})
    check_config(e, kubeconfig, cluster)
    digest = barman_evidence(operator, kubeconfig, state)
    require(operator.state_objects() == states, "State identity changed during inspection.")
    e.binding()
    return {"schema_version": 2, **{key: e.data[key] for key in SITE}, "stage": stage, "phase": "archive",
            "candidate_sha256": e.data["candidate_sha256"], "evidence": {"barman_sha256": digest}}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--descriptor", type=Path, required=True)
    parser.add_argument("--stage", choices=setup.STAGES, required=True)
    parser.add_argument("--phase", choices=("prepare", "verify", "archive"), required=True)
    parser.add_argument("--kubeconfig", type=Path)
    parser.add_argument("--resume-intent")
    parser.add_argument("--first-use-job-uid", action="append")
    args = parser.parse_args(argv)
    try:
        e = setup.Environment(args.descriptor)
        require(len(args.first_use_job_uid or []) <= 1, "Ambiguous first-use Job UID.")
        operator = setup.Setup(e, Observations(e), args.resume_intent)
        if args.phase == "archive":
            require(args.resume_intent is None and not args.first_use_job_uid, "The archive inspection takes no other option.")
            result = archive(operator, args.stage, args.kubeconfig)
        else:
            result = observe(operator, args.stage, args.phase, args.kubeconfig,
                             first_use_job_uid=args.first_use_job_uid[0] if args.first_use_job_uid else None)
        print(json.dumps(result, allow_nan=False))
        return 0
    except Stop as error:
        for line in str(error).splitlines():
            print(setup.REFUSED + line, file=sys.stderr)
        return error.code
    except (OSError, LookupError, TypeError, ValueError, AttributeError, argparse.ArgumentTypeError):
        print(setup.REFUSED + "Invalid or unavailable runtime evidence.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
