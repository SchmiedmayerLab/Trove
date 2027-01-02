# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Delete the data of a retired AWS environment that lives in its cluster, after approval of its inventory.

AWS.md describes the procedure under Approved Environment Retirement. It is
only for permanent retirement and for the dev removal after a database was
replaced during a reset or restore. Run it after the approved cluster teardown has
removed Argo CD and the applied infrastructure fences the runtime access, with
the provisioning role from aws/account:

    ./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/retire_aws_environment.py \\
      --environment ENVIRONMENT inventory --record RECORD
    ./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/retire_aws_environment.py \\
      --environment ENVIRONMENT delete --record RECORD --sha256 SHA256

inventory changes nothing. It writes a new record of the cluster and the
environment's artifact bucket and the UIDs of the Certificate, the Traefik
Service, the database Clusters, the workloads and the claims in the trove
namespace, the owner of each claim, and each volume's claim binding, reclaim
policy, CSI driver and EBS volume. Workloads that an inventoried object
controls, such as the Jobs of a CronJob, go with their owner and are not
listed. It refuses databases other than trove-db and keycloak-db, a volume
that Kubernetes does not retain or that is not an EBS volume of DRIVER, a claim
that is not bound to its volume and an EBS volume that was created for another
claim. It prints the record and its SHA-256.

Both steps refuse an applied state without the access fence. delete takes the
approved record, which must have the record FORMAT, and its SHA-256 and deletes, in this order, the Certificate,
the Traefik Service, the workloads, the Clusters and the claims, each by its
recorded UID, then the EBS volumes and the objects in the artifact bucket.
Before each of these deletions it compares the live objects with the record:
an object may be gone, but none may differ or be new, apart from workloads that
a recorded object controls. This includes a recorded volume that is bound
elsewhere now and another volume with a recorded EBS volume. Kubernetes deletes
a workload's Pods before the workload, and a claim goes only when no Pod uses
it. Each EBS volume must be available or reported gone, first for all volumes
and again right before its deletion; a description without a state stops the
command. Every failed lookup, deletion or check stops the command.

released and dispose remove the volumes of earlier claims in dev with the
applied disposable recovery policy, before the inventory of the dev removal
after a replaced database. released changes nothing. It writes a new record of
each volume in trove whose nonempty claim UID differs from the current claim of
that name. Each must be Released, retained and an EBS volume of DRIVER that no
claim in any namespace requests, whose handle no other volume names, created
for that claim and available or gone. Both refuse databases other than trove-db and
keycloak-db. dispose takes the approved record, which must have the format
RELEASED_FORMAT, and its SHA-256. It checks every recorded volume and its EBS
volume again before the first deletion and each volume again right before its
own. It deletes the volume by its recorded UID and, once no claim requests the
volume, no volume at all names its EBS volume and a new description reports it
available, deletes the EBS volume. Run dispose again with the same record after
an interruption; it accepts what is already gone.

The verification of the cluster and the applied state at the start has three
times REQUEST_SECONDS for all of its requests together. After it, every
Kubernetes and AWS request has a time limit of REQUEST_SECONDS, and the removal
of the bucket's objects what remains of --timeout-seconds, a positive finite
number. No request starts or runs past that limit. Reading
or writing the record, a regular file of at most RECORD_BYTES in a local
directory, may take REQUEST_SECONDS. Output to the terminal has no time limit.
The provisioning role's session ends after an hour. Run delete again with the
same record and new credentials after an interruption; it accepts what is
already gone.
"""

import argparse
import contextlib
import hashlib
import json
import math
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import reset_aws_database as reset  # noqa: E402

NAMESPACE = "trove"
DATABASES = ("keycloak-db", "trove-db")
SERVICE = "traefik"
# The Kubernetes resources of the workloads, by kind, and the API groups of every deleted resource.
WORKLOADS = {"Deployment": "deployments.apps", "StatefulSet": "statefulsets.apps", "DaemonSet": "daemonsets.apps",
             "ReplicaSet": "replicasets.apps", "CronJob": "cronjobs.batch", "Job": "jobs.batch"}
API = {"deployments.apps": "/apis/apps/v1", "statefulsets.apps": "/apis/apps/v1", "daemonsets.apps": "/apis/apps/v1",
       "replicasets.apps": "/apis/apps/v1", "cronjobs.batch": "/apis/batch/v1", "jobs.batch": "/apis/batch/v1",
       "clusters.postgresql.cnpg.io": "/apis/postgresql.cnpg.io/v1", "certificates.cert-manager.io": "/apis/cert-manager.io/v1",
       "services": "/api/v1", "persistentvolumeclaims": "/api/v1", "persistentvolumes": "/api/v1"}
REQUEST_SECONDS = 60
# The EBS CSI driver that provisions the Trove volumes, and the largest record that delete reads.
DRIVER = "ebs.csi.aws.com"
RECORD_BYTES = 1 << 20
POLL_SECONDS = 2
# The version of the record's content. delete refuses a record of another one.
FORMAT = 2
RELEASED_FORMAT = "released-1"
# The fields of a record that identify its environment, cluster and artifact bucket.
IDENTITY = ("environment", "account", "endpoint", "region", "artifact_bucket")
DISPOSABLE = {"mode": "disposable", "window_days": None}
clock = time.monotonic
deadline = None


def certificate(environment: str) -> str:
    return "trove-rehearsal-tls-cert" if environment == "tlsrehearsal" else "trove-main-tls-cert"


def remaining(limit: float | None = REQUEST_SECONDS) -> float:
    """The time a request may take: its own limit, at most what remains of the command's."""
    left = deadline - clock()
    if left <= 0:
        raise RuntimeError("The command reached the time limit of --timeout-seconds.")
    return left if limit is None else min(limit, left)


def run(command: list[str], document: dict | None = None, limit: float | None = REQUEST_SECONDS) -> str:
    name = " ".join(command[:3])
    try:
        result = subprocess.run(command, input=None if document is None else json.dumps(document),
                                capture_output=True, text=True, timeout=remaining(limit))
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"{name} did not finish in time.") from None
    if result.returncode != 0:
        raise RuntimeError(f"{name} failed: {result.stderr.strip()}")
    return result.stdout


@contextlib.contextmanager
def time_limit(seconds: float, what: str):
    """End the enclosed calls, and the commands they run, after the time a request may take."""
    def expired(signum, frame):
        raise RuntimeError(f"{what} did not finish in time.")

    previous = signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, remaining(seconds))
    try:
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def kubectl(*arguments: str, document: dict | None = None) -> str:
    return run(["kubectl", *arguments, f"--request-timeout={REQUEST_SECONDS}s"], document)


def aws(*arguments: str, limit: float | None = REQUEST_SECONDS) -> str:
    return run(["aws", *arguments, "--cli-connect-timeout", "10", "--cli-read-timeout", str(REQUEST_SECONDS),
                "--output", "json"], limit=limit)


def listing(resources: str, namespaced: bool = True, everywhere: bool = False) -> list[dict]:
    scope = ("--all-namespaces",) if everywhere else ("--namespace", NAMESPACE) if namespaced else ()
    value = json.loads(kubectl("get", resources, *scope, "--output", "json"))
    if not isinstance(value, dict) or not isinstance(value.get("items"), list):
        raise RuntimeError(f"Could not list {resources}.")
    return value["items"]


def get(resource: str, name: str, namespaced: bool = True) -> dict | None:
    scope = ("--namespace", NAMESPACE) if namespaced else ()
    output = kubectl("get", resource, name, *scope, "--ignore-not-found", "--output", "json")
    return json.loads(output) if output.strip() else None


def uid(value: dict | None) -> str | None:
    if value is None:
        return None
    identity = value.get("metadata", {}).get("uid")
    if not isinstance(identity, str) or not identity:
        raise RuntimeError(f"{value.get('kind')} {value.get('metadata', {}).get('name')} has no UID.")
    return identity


def controller(value: dict) -> str | None:
    return next((owner.get("uid") for owner in value["metadata"].get("ownerReferences", []) if owner.get("controller")), None)


def volume_entry(item: dict) -> dict:
    """A volume in the form of the record: its claim binding, reclaim policy, CSI driver and EBS volume."""
    claim = item["spec"].get("claimRef") or {}
    csi, in_tree = item["spec"].get("csi"), item["spec"].get("awsElasticBlockStore")
    # An in-tree EBS volume names its volume as aws://ZONE/VOLUME or as the volume ID alone.
    driver, handle = ((csi.get("driver"), csi.get("volumeHandle")) if csi else
                      ("kubernetes.io/aws-ebs", (in_tree.get("volumeID") or "").rpartition("/")[2]) if in_tree else (None, None))
    return {"uid": uid(item), "namespace": claim.get("namespace"), "claim": claim.get("name"), "claim_uid": claim.get("uid"),
            "policy": item["spec"].get("persistentVolumeReclaimPolicy"), "driver": driver, "handle": handle}


def live(environment: str) -> dict:
    """The live objects in the form of the record. Workloads carry their controller, which the record leaves out."""
    workloads = {}
    for item in listing(",".join(WORKLOADS.values())):
        if item.get("kind") not in WORKLOADS:
            raise RuntimeError(f"Unexpected workload kind {item.get('kind')}.")
        workloads[f"{WORKLOADS[item['kind']]}/{item['metadata']['name']}"] = {"uid": uid(item), "owner": controller(item)}
    claims = {item["metadata"]["name"]: {"uid": uid(item), "owner": controller(item), "volume": item["spec"].get("volumeName")}
              for item in listing("persistentvolumeclaims")}
    # Every volume, also one bound elsewhere, so that delete sees a recorded one that was bound again.
    volumes = {item["metadata"]["name"]: volume_entry(item) for item in listing("persistentvolumes", namespaced=False)}
    name = certificate(environment)
    return {"certificate": {"name": name, "uid": uid(get("certificates.cert-manager.io", name))},
            "service": uid(get("services", SERVICE)),
            "clusters": {item["metadata"]["name"]: uid(item) for item in listing("clusters.postgresql.cnpg.io")},
            "workloads": workloads, "claims": claims, "volumes": volumes}


def identity(environment: str) -> dict:
    """The verified cluster and the artifact bucket of the environment's applied infrastructure state."""
    # Their kubectl, aws and tofu calls share one limit.
    with time_limit(3 * REQUEST_SECONDS, "The verification of the cluster and the applied state"):
        account, endpoint, _ = reset.require_cluster(environment)
        outputs, evidence = reset.applied_state(account, environment)
    if (outputs.get("cluster_name"), outputs.get("cluster_endpoint")) != (f"trove-{environment}", endpoint):
        raise RuntimeError(f"The applied infrastructure state does not describe the cluster trove-{environment}.")
    if outputs.get("runtime_access_fenced") is not True:
        raise RuntimeError("The applied infrastructure state does not fence the runtime access. Apply the access fence first.")
    try:
        bucket = reset.bucket(outputs.get("artifact_bucket", ""), "artifacts", environment)
    except argparse.ArgumentTypeError as error:
        raise RuntimeError(str(error)) from None
    return {"environment": environment, "account": account, "endpoint": endpoint, "region": evidence["region"],
            "artifact_bucket": bucket, "recovery_policy": outputs.get("recovery_policy")}


def verified(environment: str) -> dict:
    """The identity fields of the verified cluster and applied state."""
    found = identity(environment)
    return {key: found[key] for key in IDENTITY}


def require_known_databases(clusters) -> None:
    if other := sorted(set(clusters) - set(DATABASES)):
        raise RuntimeError(f"The namespace holds other databases than trove-db and keycloak-db: {', '.join(other)}.")


def volume_state(volume: dict) -> str | None:
    """The state of a recorded EBS volume, or None when AWS reports it gone. Refuse one that was created for another claim."""
    try:
        found = json.loads(aws("ec2", "describe-volumes", "--volume-ids", volume["handle"]))["Volumes"]
    except RuntimeError as error:
        if "InvalidVolume.NotFound" in str(error):
            return None
        raise
    if len(found) != 1 or found[0].get("VolumeId") != volume["handle"]:
        raise RuntimeError(f"Could not describe the EBS volume {volume['handle']}.")
    tags = {tag["Key"]: tag["Value"] for tag in found[0].get("Tags", [])}
    if (tags.get("kubernetes.io/created-for/pvc/name"), tags.get("kubernetes.io/created-for/pvc/namespace")) != (
            volume["claim"], NAMESPACE):
        raise RuntimeError(f"The EBS volume {volume['handle']} was not created for the claim {NAMESPACE}/{volume['claim']}.")
    state = found[0].get("State")
    if not isinstance(state, str) or not state:
        raise RuntimeError(f"AWS described the EBS volume {volume['handle']} without a state.")
    return state


def inventory(environment: str) -> dict:
    record = {"format": FORMAT} | verified(environment) | live(environment)
    record["volumes"] = {name: volume for name, volume in record["volumes"].items() if volume["namespace"] == NAMESPACE}
    require_known_databases(record["clusters"])
    owners = set(record["clusters"].values()) | {item["uid"] for item in record["workloads"].values()}
    record["workloads"] = {name: item["uid"] for name, item in record["workloads"].items() if item["owner"] not in owners}
    for name, volume in record["volumes"].items():
        if volume["policy"] != "Retain":
            raise RuntimeError(f"The volume {name} of {volume['claim']} is not retained.")
        if volume["driver"] != DRIVER or re.fullmatch(r"vol-[0-9a-f]+", volume["handle"] or "") is None:
            raise RuntimeError(f"The volume {name} is not an EBS volume of {DRIVER}.")
        claim = record["claims"].get(volume["claim"])
        if not volume["claim_uid"] or claim is not None and claim["uid"] != volume["claim_uid"]:
            raise RuntimeError(f"The volume {name} is bound to another incarnation of the claim {volume['claim']}.")
        volume_state(volume)
    for name, claim in record["claims"].items():
        # A claim that no volume names or claims, such as one of a database that never started, holds no data. It is deleted by
        # its UID, and a binding after the inventory changes it, which stops the deletion.
        if claim["volume"] is None and not any(volume["claim_uid"] == claim["uid"] for volume in record["volumes"].values()):
            continue
        if (record["volumes"].get(claim["volume"]) or {}).get("claim_uid") != claim["uid"]:
            raise RuntimeError(f"The claim {name} is not bound to a volume.")
    return record


def validate(record: dict, environment: str) -> None:
    """Refuse a live object that the record does not list with the same identity. Recorded objects may be gone."""
    found = live(environment)
    changed = []
    if found["certificate"]["uid"] not in (None, record["certificate"]["uid"]):
        changed.append(f"Certificate {record['certificate']['name']}")
    if found["service"] not in (None, record["service"]):
        changed.append(f"Service {SERVICE}")
    approved = set(record["clusters"].values()) | set(record["workloads"].values())
    handles = {volume["handle"] for volume in record["volumes"].values()}
    for kind in ("clusters", "workloads", "claims", "volumes"):
        for name, value in sorted(found[kind].items()):
            if kind == "workloads":
                if record["workloads"].get(name) == value["uid"] or value["owner"] in approved:
                    continue
            elif kind == "volumes" and name not in record["volumes"]:
                # Another volume may exist elsewhere, but not in trove and not with a recorded EBS volume.
                if value["namespace"] != NAMESPACE and value["handle"] not in handles:
                    continue
            elif record[kind].get(name) == value:
                continue
            changed.append(f"{kind[:-1]} {name}")
    if changed:
        raise RuntimeError(f"Not in the approved inventory or changed since: {', '.join(changed)}. Nothing further was deleted.")


def wait(message: str) -> None:
    if clock() + POLL_SECONDS >= deadline:
        raise RuntimeError(f"{message} at the time limit of --timeout-seconds.")
    time.sleep(POLL_SECONDS)


def delete_object(resource: str, name: str, expected: str, namespaced: bool = True) -> None:
    """Delete exactly the recorded object, after its dependents, and wait until it is gone."""
    path = f"{API[resource]}/{f'namespaces/{NAMESPACE}/' if namespaced else ''}{resource.partition('.')[0]}/{name}"
    options = {"kind": "DeleteOptions", "apiVersion": "v1", "propagationPolicy": "Foreground", "preconditions": {"uid": expected}}
    try:
        kubectl("delete", "--raw", path, "--filename", "-", document=options)
    except RuntimeError as error:
        if "(NotFound)" not in str(error):
            raise
    while uid(get(resource, name, namespaced)) == expected:
        wait(f"{resource}/{name} still exists")
    print(f"Deleted {resource}/{name}.")


def delete(record: dict, environment: str) -> None:
    if verified(environment) != {key: record[key] for key in IDENTITY}:
        raise RuntimeError("The record belongs to another environment, cluster or artifact bucket.")
    targets = [("certificates.cert-manager.io", record["certificate"]["name"], record["certificate"]["uid"]),
               ("services", SERVICE, record["service"])]
    targets += [(*name.split("/"), expected) for name, expected in sorted(record["workloads"].items())]
    targets += [("clusters.postgresql.cnpg.io", name, expected) for name, expected in sorted(record["clusters"].items())]
    targets += [("persistentvolumeclaims", name, claim["uid"]) for name, claim in sorted(record["claims"].items())]
    for resource, name, expected in targets:
        if expected is not None:
            validate(record, environment)
            delete_object(resource, name, expected)
    validate(record, environment)
    volumes = sorted(record["volumes"].values(), key=lambda volume: volume["handle"])

    def require_detached(volume: dict) -> str | None:
        state = volume_state(volume)
        if state not in ("available", None):
            raise RuntimeError(f"The EBS volume {volume['handle']} of {volume['claim']} is {state}. "
                               "Run delete again once it is available or gone.")
        return state

    for volume in volumes:
        require_detached(volume)
    for volume in volumes:
        # Kubernetes and EC2 cannot check and delete together, so the bindings are checked right before each volume.
        validate(record, environment)
        if require_detached(volume) == "available":
            aws("ec2", "delete-volume", "--volume-id", volume["handle"])
            print(f"Deleted the EBS volume {volume['handle']} of {volume['claim']}.")
    validate(record, environment)
    aws("s3", "rm", f"s3://{record['artifact_bucket']}", "--recursive", "--only-show-errors", limit=None)
    print(f"Deleted the objects in the artifact bucket {record['artifact_bucket']}.")


def current_volumes() -> tuple[dict, dict, dict]:
    """The UIDs of the claims in trove by name, the claims in every namespace by the volume they request, and every volume
    with its phase. Refuse databases other than trove-db and keycloak-db, whose volumes no step of the dev removal may delete."""
    require_known_databases(item["metadata"]["name"] for item in listing("clusters.postgresql.cnpg.io"))
    claims, requests = {}, {}
    for item in listing("persistentvolumeclaims", everywhere=True):
        metadata = item["metadata"]
        if metadata.get("namespace") == NAMESPACE:
            claims[metadata["name"]] = uid(item)
        if requested := item["spec"].get("volumeName"):
            requests.setdefault(requested, []).append(f"{metadata.get('namespace')}/{metadata['name']}")
    volumes = {item["metadata"]["name"]: volume_entry(item) | {"phase": (item.get("status") or {}).get("phase")}
               for item in listing("persistentvolumes", namespaced=False)}
    return claims, requests, volumes


def require_unclaimed(name: str, volume: dict, requests: dict, volumes: dict) -> None:
    """Refuse a volume that a claim in any namespace requests, or whose EBS volume any volume other than the recorded one
    names, also one that took its name."""
    if requested := sorted(requests.get(name, [])):
        raise RuntimeError(f"The claim {', '.join(requested)} requests the volume {name}. Nothing further was deleted.")
    if others := sorted(other for other, value in volumes.items()
                        if value["handle"] == volume["handle"] and (other, value["uid"]) != (name, volume["uid"])):
        raise RuntimeError(f"The volume {', '.join(others)} also names the EBS volume {volume['handle']} of {name}. "
                           "Nothing further was deleted.")


def released(claims: dict, requests: dict, volumes: dict) -> dict:
    """The volumes in trove bound to an earlier claim than the current one of that name. Refuse one that is not safe to delete."""
    found = {}
    for name, volume in sorted(volumes.items()):
        current = claims.get(volume["claim"]) if volume["namespace"] == NAMESPACE else None
        if current is None or not volume["claim_uid"] or volume["claim_uid"] == current:
            continue
        if ((volume["phase"], volume["policy"], volume["driver"]) != ("Released", "Retain", DRIVER) or
                re.fullmatch(r"vol-[0-9a-f]+", volume["handle"] or "") is None):
            raise RuntimeError(f"The volume {name} of an earlier claim {volume['claim']} is not a released, retained EBS volume "
                               f"of {DRIVER}.")
        require_unclaimed(name, volume, requests, volumes)
        found[name] = {key: value for key, value in volume.items() if key != "phase"}
    return found


def require_available(name: str, volume: dict) -> str | None:
    """The state of the EBS volume, which must have been created for the earlier claim and be available or gone."""
    state = volume_state(volume)
    if state not in ("available", None):
        raise RuntimeError(f"The EBS volume {volume['handle']} of {name} is {state}. Run dispose again once it is available or "
                           "gone. Nothing further was deleted.")
    return state


def replaced_database(environment: str) -> dict:
    """The verified identity of a dev environment whose applied recovery policy is disposable."""
    found = identity(environment)
    if found["environment"] != "dev" or found.get("recovery_policy") != DISPOSABLE:
        raise RuntimeError("The volumes of earlier claims are removed only in dev with the applied disposable recovery policy.")
    return {key: found[key] for key in IDENTITY}


def released_inventory(environment: str) -> dict:
    record = {"format": RELEASED_FORMAT} | replaced_database(environment) | {"volumes": released(*current_volumes())}
    for name, volume in record["volumes"].items():
        require_available(name, volume)
    return record


def outstanding(record: dict, names: list[str]) -> set[str]:
    """Check the named volumes of the record as released does, with their EBS volumes, and return those whose volume object
    remains. One that is gone may be requested by no claim, and its EBS volume named by no other volume."""
    claims, requests, volumes = current_volumes()
    found = released(claims, requests, volumes)
    for name in names:
        volume = record["volumes"][name]
        if name in volumes and found.get(name) != volume:
            raise RuntimeError(f"The volume {name} changed since the approval. Nothing further was deleted.")
        require_unclaimed(name, volume, requests, volumes)
        require_available(name, volume)
    return {name for name in names if name in volumes}


def dispose(record: dict, environment: str) -> None:
    if replaced_database(environment) != {key: record[key] for key in IDENTITY}:
        raise RuntimeError("The record belongs to another environment, cluster or artifact bucket.")
    names = sorted(record["volumes"])
    # Every approved volume first, so that none is deleted while another one is no longer safe to delete.
    outstanding(record, names)
    for name in names:
        volume = record["volumes"][name]
        if outstanding(record, [name]):
            delete_object("persistentvolumes", name, volume["uid"], namespaced=False)
        _, requests, volumes = current_volumes()
        require_unclaimed(name, volume, requests, volumes)
        if require_available(name, volume) == "available":
            aws("ec2", "delete-volume", "--volume-id", volume["handle"])
            print(f"Deleted the EBS volume {volume['handle']} of {name}.")


def write_record(path: Path, record: dict) -> None:
    content = (json.dumps(record, indent=2, sort_keys=True) + "\n").encode()
    if len(content) > RECORD_BYTES:
        raise RuntimeError(f"The record would be larger than {RECORD_BYTES} bytes, which delete refuses.")
    with time_limit(REQUEST_SECONDS, f"Writing the record {path}"), path.open("xb") as file:
        file.write(content)
    print(content.decode(), end="")
    print(f"Review and approve the record {path}, SHA-256 {hashlib.sha256(content).hexdigest()}.")


def approved(arguments: argparse.Namespace, expected: int | str) -> dict:
    content = read_record(arguments.record)
    if hashlib.sha256(content).hexdigest() != arguments.sha256:
        raise RuntimeError("The record is not the approved one.")
    record = json.loads(content)
    if record.get("format") != expected:
        raise RuntimeError(f"The record has the format {record.get('format')}, and this version reads only the format "
                           f"{expected}. Finish the retirement with the checkout that wrote it, or take and approve a new "
                           "inventory.")
    if record.get("environment") != arguments.environment:
        raise RuntimeError(f"The record belongs to the environment {record.get('environment')}.")
    return record


def seconds(value: str) -> float:
    number = float(value)
    if not math.isfinite(number) or number <= 0:
        raise argparse.ArgumentTypeError("expected a positive finite number of seconds")
    return number


def read_record(path: Path) -> bytes:
    """The bytes of a regular file of at most RECORD_BYTES. Opening does not wait for the writer of a pipe."""
    with time_limit(REQUEST_SECONDS, f"Reading the record {path}"):
        descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        try:
            if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                raise RuntimeError(f"The record {path} is not a regular file.")
            with os.fdopen(descriptor, "rb", closefd=False) as file:
                content = file.read(RECORD_BYTES + 1)
        finally:
            os.close(descriptor)
    if len(content) > RECORD_BYTES:
        raise RuntimeError(f"The record {path} is larger than {RECORD_BYTES} bytes.")
    return content


def main(argv: list[str] | None = None) -> int:
    global deadline
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--environment", required=True)
    parser.add_argument("--timeout-seconds", type=seconds, default=3600,
                        help="after how many seconds no Kubernetes or AWS request may run any more (default 3600)")
    step = parser.add_subparsers(dest="step", required=True)
    for name, text in (("inventory", "record what delete removes"), ("released", "record what dispose removes")):
        step.add_parser(name, help=text).add_argument("--record", type=Path, required=True, help="the new record file")
    for name, text in (("delete", "delete what the approved record lists"),
                       ("dispose", "delete the volumes of earlier claims that the approved record lists")):
        removal = step.add_parser(name, help=text)
        removal.add_argument("--record", type=Path, required=True, help="the approved record")
        removal.add_argument("--sha256", required=True, help="the approved record's SHA-256")
    arguments = parser.parse_args(argv)
    deadline = clock() + arguments.timeout_seconds
    try:
        if arguments.step == "inventory":
            write_record(arguments.record, inventory(arguments.environment))
        elif arguments.step == "released":
            write_record(arguments.record, released_inventory(arguments.environment))
        elif arguments.step == "delete":
            delete(approved(arguments, FORMAT), arguments.environment)
            print("Deleted the approved resources.")
        else:
            dispose(approved(arguments, RELEASED_FORMAT), arguments.environment)
            print("Deleted the approved volumes of earlier claims.")
    except (RuntimeError, OSError, ValueError, KeyError, TypeError) as error:
        print(f"{arguments.step} stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
