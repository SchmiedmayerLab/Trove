# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Recreate the development Trove database at a new commit whose schema differs.

Development schemas target fresh databases, so a commit whose migrations or
schema Job differ from the deployed commit cannot start against the existing
database, and the deploy workflow stops. This command deletes the Trove
database and its data and deploys the new commit, which creates it again. It
refuses every environment other than dev. Run it with the provisioning role,
for example from aws/account:

    ./kubectl-operator.sh KUBECONFIG python3 ../../tools/reset_aws_database.py \\
      --environment dev --candidate Trove-Published-Candidate/candidate.json \\
      --artifact-bucket ARTIFACT_BUCKET --backup-bucket BACKUP_BUCKET

with the artifact_bucket and backup_bucket outputs of terraform/aws. The
prefixes it deletes follow from these names alone. The deployed commit's
manifests name the buckets too; the command fails when they name others or
lack the backup ObjectStore or the artifact copy, unless --no-backups says
that backups are not configured.

Without --yes it only lists what it would delete. With --yes, in this order:

1. Turn off automated sync on root-aws, then on infrastructure and apps, and
   end their running operations, so that no sync recreates the database at
   the old commit. The root goes first because its sync restores the
   children's sync policy.
2. Delete the trove-db Cluster and its volume claims, then for each retained
   volume first its EBS volume and then the PersistentVolume, so that a
   rerun after an interruption still finds what is left.
3. Delete the Trove database's base backups and WAL in the backup bucket:
   the server prefixes databases/trove-db/ and databases/trove-db-NUMBER/,
   the cluster's own and those of earlier archives that a cluster
   replacement left, such as databases/trove-db-2/. Other prefixes, such as
   Keycloak's, and the keyring
   records stay. The bucket is versioned: the deleted objects stay as
   noncurrent versions until the bucket's lifecycle rule expires them after
   seven days. Archiving lists only current objects, so they do not keep the
   new cluster from archiving.
4. Delete every object in the artifact bucket, then the artifact copy under
   artifacts/ in the backup bucket.
5. Set the new revision, digests and validator identity with
   set_aws_revision.py, turn automated
   sync on for root-aws again, and wait until its sync of the new commit has
   started. That sync restores the children's sync policy, and Argo CD
   creates the database and runs the schema Job.

The Keycloak database is kept.
"""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import set_aws_revision  # noqa: E402
from set_aws_revision import kubectl  # noqa: E402

ENVIRONMENT = "dev"
NAMESPACE = "trove"
CLUSTER = "trove-db"
SERVER_CONFIG = "trove-server-config"
APPLICATIONS = ("root-aws", "infrastructure", "apps")
# infrastructure/aws/backup.yaml and kustomization.yaml: the Cluster archives
# through this plugin to an ObjectStore, under destinationPath/SERVER_NAME/.
BACKUP_PLUGIN = "barman-cloud.cloudnative-pg.io"
OBJECT_STORE = "trove-backup"
ARTIFACT_BACKUP = "trove-artifact-backup"
# The root's policy in argocd-apps/aws/root-app.yaml, restored when an
# interrupted reset already turned it off.
ROOT_AUTOMATED = {"prune": True, "selfHeal": True}


def aws(*arguments: str) -> str:
    result = subprocess.run(["aws", *arguments, "--output", "json"], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"aws {' '.join(arguments[:2])} failed: {result.stderr.strip()}")
    return result.stdout


def get(*arguments: str) -> dict | None:
    """A Kubernetes object as JSON, or None when it does not exist."""
    output = kubectl("get", *arguments, "--ignore-not-found", "--output", "json")
    return json.loads(output) if output.strip() else None


def application(name: str) -> dict:
    value = get("application", name, "--namespace", "argocd")
    if value is None:
        raise RuntimeError(f"the Application {name} does not exist")
    return value


def bucket(value: str, kind: str, environment: str = ENVIRONMENT) -> str:
    """A bucket name that terraform/aws creates for this environment: trove-ENVIRONMENT-KIND- and a suffix."""
    if re.fullmatch(rf"trove-{environment}-{kind}-[0-9a-z]+", value) is None:
        raise argparse.ArgumentTypeError(f"expected the {kind} bucket trove-{environment}-{kind}-... of terraform/aws")
    return value


def require_development(environment: str) -> None:
    """Refuse anything but the dev environment's cluster with the dev provisioning role."""
    if environment != ENVIRONMENT:
        raise RuntimeError(f"the reset deletes data and runs only in the {ENVIRONMENT} environment")
    name = f"trove-{environment}"
    identity = json.loads(aws("sts", "get-caller-identity"))
    if re.fullmatch(rf"arn:aws:sts::[0-9]{{12}}:assumed-role/{name}-deployer/[^/]+", identity.get("Arn", "")) is None:
        raise RuntimeError(f"run the reset with the provisioning role {name}-deployer")
    endpoint = json.loads(aws("eks", "describe-cluster", "--name", name))["cluster"]["endpoint"]
    server = kubectl("config", "view", "--minify", "--output", "jsonpath={.clusters[0].cluster.server}").strip()
    if server != endpoint:
        raise RuntimeError(f"the kubeconfig's cluster is not {name}")


def inventory(artifact_bucket: str, backup_bucket: str | None) -> dict:
    """What the reset deletes, read before anything changes, with the buckets the manifests name checked.

    The S3 prefixes come from the validated bucket names; the manifests'
    values only have to agree with them. Without a backup bucket, backups
    are not configured and nothing in a backup bucket is deleted.
    """
    cluster = get(f"clusters.postgresql.cnpg.io/{CLUSTER}", "--namespace", NAMESPACE)
    claims = (get("persistentvolumeclaims", "--namespace", NAMESPACE, "--selector", f"cnpg.io/cluster={CLUSTER}")
              or {}).get("items", [])
    # Volumes bound to the Cluster's claims, also after the claims are gone.
    volumes = {}
    for volume in (get("persistentvolumes") or {}).get("items", []):
        claim = volume.get("spec", {}).get("claimRef") or {}
        if claim.get("namespace") != NAMESPACE or re.fullmatch(rf"{CLUSTER}-[0-9]+(-wal)?", claim.get("name", "")) is None:
            continue
        handle = (volume["spec"].get("csi") or {}).get("volumeHandle")
        if handle is None or re.fullmatch(r"vol-[0-9a-f]+", handle) is None:
            raise RuntimeError(f"the volume {volume['metadata']['name']} is not an EBS volume")
        if ebs_volume_exists(handle, claim["name"]):
            volumes[volume["metadata"]["name"]] = {"volume": handle, "claim": claim["name"]}
        else:
            volumes[volume["metadata"]["name"]] = {"volume": None, "claim": claim["name"]}
    config = get("configmap", SERVER_CONFIG, "--namespace", NAMESPACE) or {}
    if config.get("data", {}).get("S3_BUCKET") != artifact_bucket:
        raise RuntimeError(f"{SERVER_CONFIG} names another artifact bucket than {artifact_bucket}")
    backups = copy = None
    if backup_bucket is not None:
        check_backup_configuration(cluster, backup_bucket)
        backups = [f"s3://{backup_bucket}/{prefix}" for prefix in database_prefixes(backup_bucket)]
        copy = f"s3://{backup_bucket}/artifacts/"
    return {"cluster": cluster is not None, "claims": [claim["metadata"]["name"] for claim in claims],
            "volumes": volumes, "backups": backups, "bucket": artifact_bucket, "artifact_copy": copy}


def database_prefixes(backup_bucket: str) -> list[str]:
    """The Trove database's server prefixes: databases/trove-db/ and databases/trove-db-NUMBER/ of replacements."""
    listing = json.loads(aws("s3api", "list-objects-v2", "--bucket", backup_bucket, "--prefix", "databases/",
                             "--delimiter", "/", "--query", "CommonPrefixes[].Prefix"))
    return sorted(prefix for prefix in listing or [] if re.fullmatch(rf"databases/{CLUSTER}(-[0-9]+)?/", prefix))


def ebs_volume_exists(volume: str, claim: str) -> bool:
    """Whether the EBS volume still exists; refuse it when the EBS CSI driver's tags name another claim."""
    try:
        described = json.loads(aws("ec2", "describe-volumes", "--volume-ids", volume))["Volumes"][0]
    except RuntimeError as error:
        if "InvalidVolume.NotFound" in str(error):
            return False
        raise
    tags = {tag["Key"]: tag["Value"] for tag in described.get("Tags", [])}
    if (tags.get("kubernetes.io/created-for/pvc/name"), tags.get("kubernetes.io/created-for/pvc/namespace")) != (
            claim, NAMESPACE):
        raise RuntimeError(f"the EBS volume {volume} was not created for the claim {NAMESPACE}/{claim}")
    return True


def check_backup_configuration(cluster: dict | None, backup_bucket: str) -> None:
    """Require the ObjectStore, the Cluster's archive and the artifact copy to use the backup bucket."""
    store = get(f"objectstores.barmancloud.cnpg.io/{OBJECT_STORE}", "--namespace", NAMESPACE)
    if store is None:
        raise RuntimeError(f"the ObjectStore {OBJECT_STORE} does not exist; use --no-backups if backups are not configured")
    destination = store.get("spec", {}).get("configuration", {}).get("destinationPath", "").rstrip("/")
    if destination != f"s3://{backup_bucket}/databases":
        raise RuntimeError(f"the ObjectStore {OBJECT_STORE} archives to {destination}, not to databases/ in {backup_bucket}")
    for plugin in ((cluster or {}).get("spec", {}).get("plugins") or []):
        parameters = plugin.get("parameters") or {}
        if plugin.get("name") != BACKUP_PLUGIN:
            continue
        server = parameters.get("serverName") or CLUSTER
        if parameters.get("barmanObjectName") != OBJECT_STORE or re.fullmatch(rf"{CLUSTER}(-[0-9]+)?", server) is None:
            raise RuntimeError(f"the Cluster archives to {parameters.get('barmanObjectName')}/{server}, "
                               f"not to a {CLUSTER} or {CLUSTER}-NUMBER server in {OBJECT_STORE}")
    job = get("cronjob", ARTIFACT_BACKUP, "--namespace", NAMESPACE)
    if job is None:
        raise RuntimeError(f"the CronJob {ARTIFACT_BACKUP} does not exist; use --no-backups if backups are not configured")
    containers = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"]
    environment = {item["name"]: item.get("value") for container in containers for item in container.get("env", [])}
    if environment.get("BACKUP_BUCKET") != backup_bucket:
        raise RuntimeError(f"the artifact copy goes to {environment.get('BACKUP_BUCKET')}, not to {backup_bucket}")


def automated(name: str) -> dict | None:
    return application(name)["spec"].get("syncPolicy", {}).get("automated")


def stop_automated_sync() -> dict:
    """Turn off automated sync, root first, and end running operations; return the root's policy to restore.

    A root operation that was still running can restore a child's policy, so
    the steps repeat until none of the three has automated sync.
    """
    policy = automated("root-aws") or ROOT_AUTOMATED
    for _ in range(3):
        for name in APPLICATIONS:
            if automated(name) is not None:
                kubectl("patch", "application", name, "--namespace", "argocd", "--type", "json",
                        f"--field-manager={set_aws_revision.FIELD_MANAGER}",
                        "--patch", '[{"op": "remove", "path": "/spec/syncPolicy/automated"}]')
                print(f"Turned off automated sync of {name}.")
        for name in APPLICATIONS:
            end_operation(name)
        if all(automated(name) is None for name in APPLICATIONS):
            return policy
    raise RuntimeError("automated sync came back on; check kubectl get applications -n argocd")


def end_operation(name: str, wait_seconds: float = 300) -> None:
    deadline = time.monotonic() + wait_seconds
    while (app := application(name)).get("operation"):
        try:
            kubectl("patch", "application", name, "--namespace", "argocd", "--type", "merge",
                    f"--field-manager={set_aws_revision.FIELD_MANAGER}",
                    "--patch", json.dumps(set_aws_revision.terminate(app["metadata"]["resourceVersion"])))
        except RuntimeError as error:
            if "conflict" not in str(error).lower() and "modified" not in str(error).lower():
                raise
        if time.monotonic() >= deadline:
            raise RuntimeError(f"the running operation of {name} did not end")
        time.sleep(2)


def delete_data(found: dict) -> None:
    kubectl("delete", f"clusters.postgresql.cnpg.io/{CLUSTER}", "--namespace", NAMESPACE, "--ignore-not-found",
            "--wait=true", "--timeout=300s")
    kubectl("delete", "persistentvolumeclaims", "--namespace", NAMESPACE, "--selector", f"cnpg.io/cluster={CLUSTER}",
            "--ignore-not-found", "--wait=true", "--timeout=300s")
    print(f"Deleted the {CLUSTER} Cluster and its claims.")
    for name, volume in found["volumes"].items():
        delete_ebs_volume(volume["volume"])
        kubectl("delete", "persistentvolume", name, "--ignore-not-found", "--wait=true", "--timeout=300s")
        print(f"Deleted the EBS volume {volume['volume']} and the volume {name}.")
    # Every server prefix of the Trove database, also of earlier archives after a replacement.
    for prefix in found["backups"] or []:
        aws("s3", "rm", prefix, "--recursive", "--only-show-errors")
        print(f"Deleted the backups in {prefix}.")
    aws("s3", "rm", f"s3://{found['bucket']}", "--recursive", "--only-show-errors")
    print(f"Deleted the objects in the artifact bucket {found['bucket']}.")
    if found["artifact_copy"]:
        aws("s3", "rm", found["artifact_copy"], "--recursive", "--only-show-errors")
        print(f"Deleted the artifact copy in {found['artifact_copy']}.")


def delete_ebs_volume(volume: str | None) -> None:
    """Delete the EBS volume, checked during the inventory, once it is detached; an earlier run may have deleted it."""
    if volume is None:
        return
    try:
        aws("ec2", "wait", "volume-available", "--volume-ids", volume)
        aws("ec2", "delete-volume", "--volume-id", volume)
    except RuntimeError as error:
        if "InvalidVolume.NotFound" not in str(error):
            raise


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--environment", required=True, help=f"must be {ENVIRONMENT}")
    parser.add_argument("--candidate", required=True,
                        help="candidate.json from the new commit's Trove-Published-Candidate artifact")
    parser.add_argument("--artifact-bucket", required=True, help="the artifact_bucket output of terraform/aws")
    backups = parser.add_mutually_exclusive_group(required=True)
    backups.add_argument("--backup-bucket", help="the backup_bucket output of terraform/aws")
    backups.add_argument("--no-backups", action="store_true", help="backups are not configured in this environment")
    parser.add_argument("--yes", action="store_true", help="delete and deploy; without it, only list what is deleted")
    parser.add_argument("--wait-seconds", type=int, default=300,
                        help="how long to wait for a sync of the new revision to start (default 300)")
    arguments = parser.parse_args()
    try:
        revision, digests, validator_identity = set_aws_revision.candidate(arguments.candidate)
    except (OSError, ValueError, argparse.ArgumentTypeError) as error:
        parser.error(str(error))
    require_development(arguments.environment)
    try:
        artifact_bucket = bucket(arguments.artifact_bucket, "artifacts")
        backup_bucket = None if arguments.no_backups else bucket(arguments.backup_bucket, "backups")
    except argparse.ArgumentTypeError as error:
        parser.error(str(error))
    found = inventory(artifact_bucket, backup_bucket)
    print(f"Reset of the {arguments.environment} Trove database for {revision}:")
    print(f"  Cluster {CLUSTER}: {'present' if found['cluster'] else 'absent'}")
    print(f"  Claims: {', '.join(found['claims']) or 'none'}")
    volumes = [f"{name} ({volume['volume'] or 'EBS volume already deleted'})" for name, volume in found["volumes"].items()]
    print(f"  Volumes: {', '.join(volumes) or 'none'}")
    print(f"  Backups: {', '.join(found['backups'] or []) or 'none'}")
    print(f"  Artifact bucket: s3://{found['bucket']} (every object)")
    print(f"  Artifact copy: {found['artifact_copy'] or 'none'}")
    if not arguments.yes:
        print("Nothing was changed. Run again with --yes to delete these and deploy the new commit.")
        return
    policy = stop_automated_sync()
    delete_data(found)
    root = set_aws_revision.Kubectl()
    root.patch(set_aws_revision.patch(revision, digests, validator_identity))
    root.patch({"spec": {"syncPolicy": {"automated": policy}}})
    print(f"Set root-aws to {revision} and turned its automated sync on again.")
    set_aws_revision.wait_for_operation(root, revision, arguments.wait_seconds)


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as error:
        sys.exit(f"Failed: {error}")
