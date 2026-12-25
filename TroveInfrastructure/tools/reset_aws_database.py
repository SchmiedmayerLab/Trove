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

A disposable deployment without archive or copy workloads resets with
--no-backups. The initialized infrastructure state in this checkout must
explicitly select disposable recovery for the verified cluster and artifact
bucket. With managed backups, --backup-bucket alone lists what a reset would
delete, and --new-generation resets into a new archive generation:

    ... reset_aws_database.py --environment dev --candidate candidate.json \\
      --artifact-bucket ARTIFACT_BUCKET --backup-bucket BACKUP_BUCKET \\
      --new-generation UUID --record new-generation.json

The new generation's archive prefixes in the backup bucket must be empty.
Without --yes the command records the inventory. With --yes --inventory RECORD
the applied infrastructure must already name the new generation; the first run
pauses automated sync, requires both databases to archive under their earlier
names, deletes and leaves sync paused. After the cluster stage with the new
archive names, a second run turns sync on, waits until both databases archive
under the new names and starts a base backup of each. The new database holds
no generation, so the server starts only after recover_aws_environment.py
reconcile. The reset keeps the backup bucket, the earlier archives, the
keyrings and the Keycloak database.

Without --yes it only lists what it would delete. With --yes, in this order:

1. Turn off automated sync on root-aws, then on infrastructure and apps, and
   end their running operations, so that no sync recreates the database at
   the old commit. The root goes first because its sync restores the
   children's sync policy. Then stop the server and wait until neither it nor
   the database operator Job runs; both can create platform credentials.
2. Delete the trove-db Cluster and its volume claims, then for each retained
   volume first its EBS volume and then the PersistentVolume, so that a
   rerun after an interruption still finds what is left.
3. Delete every object in the live artifact bucket.
4. Delete the listed platform inference credentials without a recovery window
   and wait until they are gone. Their names derive from the route, so the new
   database creates secrets with the same names, which Secrets Manager refuses
   while the earlier ones exist or are scheduled for deletion.
5. Set the new revision, digests and validator identity with
   set_aws_revision.py, turn automated
   sync on for root-aws again, and wait until its sync of the new commit has
   started. That sync restores the children's sync policy, and Argo CD
   creates the database and runs the schema Job.

The Keycloak database is kept.
"""

import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import archive_generation  # noqa: E402
import remove_aws_platform_credentials  # noqa: E402
import set_aws_revision  # noqa: E402
from set_aws_revision import kubectl  # noqa: E402
import verify_aws_runtime_plan  # noqa: E402

ENVIRONMENT = "dev"
NAMESPACE = "trove"
CLUSTER = "trove-db"
SERVER_CONFIG = "trove-server-config"
SERVER_DEPLOYMENT = "trove-server"
DATABASE_OPERATOR = "trove-database-operator"
# terraform/aws/secrets.tf: the server and the operator Job create the secrets
# PLATFORM_CREDENTIALS-UUID outside the OpenTofu state.
PLATFORM_CREDENTIALS = f"trove-{ENVIRONMENT}-inference-platform"
APPLICATIONS = ("root-aws", "infrastructure", "apps")
# infrastructure/aws/backup.yaml and kustomization.yaml: the Cluster archives
# through this plugin to an ObjectStore, under destinationPath/SERVER_NAME/.
BACKUP_PLUGIN = "barman-cloud.cloudnative-pg.io"
OBJECT_STORE = "trove-backup"
ARTIFACT_BACKUP = "trove-artifact-backup"
GENERATION_LABEL = "troveplatform.org/archive-generation"
# The root's policy in argocd-apps/aws/root-app.yaml, restored when an
# interrupted reset already turned it off.
ROOT_AUTOMATED = {"prune": True, "selfHeal": True}
# The Trove database's archive names: the implicit name, numbered replacements
# and named archive generations.
SERVER = rf"{CLUSTER}(-[0-9]+|-{archive_generation.GENERATION_PATTERN})?"

# Every place in AWS where a workload may create or change something, by its policy in terraform/aws/identities.tf, and
# whether the reset deletes it. A test compares this list with the policies. A name that derives from the configuration, as
# those of the platform credentials do, must not outlive the database.
WORKLOAD_WRITES = {
    "server": {"aws_s3_bucket.artifacts": "deleted", "local.inference_platform_secrets": "deleted"},
    "database-operator": {"local.inference_platform_secrets": "deleted"},
    # The volumes of trove-db. Those of keycloak-db remain.
    "ebs-csi": {"service-role/AmazonEBSCSIDriverPolicy": "deleted"},
    # The new generation archives under another name.
    "trove-db-backup": {"aws_s3_bucket.backups": "kept"},
    "keycloak-db-backup": {"aws_s3_bucket.backups": "kept"},
    "artifact-backup": {"aws_s3_bucket.backups": "kept"},
    # Belong to the cluster and the site, which remain.
    "vpc-cni": {"AmazonEKS_CNI_Policy": "kept"},
    "load-balancer-controller": {"*": "kept", "security-group": "kept", "local.elb_arn": "kept"},
    "cert-manager": {"data.aws_route53_zone.this": "kept"},
    "certificate-publisher": {"data.aws_secretsmanager_secret.certificate": "kept"},
}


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


def require_development(environment: str) -> tuple[str, str, str]:
    """Refuse anything but the dev environment's cluster with the dev provisioning role."""
    if environment != ENVIRONMENT:
        raise RuntimeError(f"the reset deletes data and runs only in the {ENVIRONMENT} environment")
    return require_cluster(environment)


def require_cluster(environment: str) -> tuple[str, str, str]:
    """The account and endpoint of the environment's cluster and the caller's ARN, with its provisioning role and kubeconfig."""
    name = f"trove-{environment}"
    identity = json.loads(aws("sts", "get-caller-identity"))
    role = re.fullmatch(rf"arn:aws:sts::([0-9]{{12}}):assumed-role/{name}-deployer/[A-Za-z0-9_+=,.@-]{{2,64}}", identity.get("Arn", ""))
    if role is None:
        raise RuntimeError(f"use the provisioning role {name}-deployer")
    endpoint = json.loads(aws("eks", "describe-cluster", "--name", name))["cluster"]["endpoint"]
    server = kubectl("config", "view", "--minify", "--output", "jsonpath={.clusters[0].cluster.server}").strip()
    if server != endpoint:
        raise RuntimeError(f"the kubeconfig's cluster is not {name}")
    return role.group(1), endpoint, role.group()


def applied_state(account: str, environment: str = ENVIRONMENT) -> tuple[dict, dict]:
    """The outputs and identity of the one canonical applied infrastructure state."""
    directory = Path(__file__).resolve().parents[1] / "terraform/aws"
    for name in list(os.environ):
        if name in ("TF_CLI_ARGS", "TOFU_CLI_ARGS") or name.startswith(("TF_CLI_ARGS_", "TOFU_CLI_ARGS_")):
            os.environ.pop(name)
    try:
        binding = verify_aws_runtime_plan.operator_binding(directory, environment)
        identity, backend = binding["identity"], binding["backend"]
        if identity["account"] != account or backend["key"] != "aws/terraform.tfstate" or backend["workspace"] != "default":
            raise ValueError("Expected the canonical applied AWS infrastructure backend and default workspace.")
        state = verify_aws_runtime_plan.command_json(["tofu", f"-chdir={directory}", "state", "pull"])
        if (state.get("version") != 4 or not isinstance(state.get("lineage"), str) or not state["lineage"] or
                type(state.get("serial")) is not int or state["serial"] < 0):
            raise ValueError("Expected an identified applied AWS infrastructure state.")
        outputs = {name: value["value"] for name, value in state["outputs"].items()}
    except (KeyError, OSError, subprocess.CalledProcessError, TypeError, ValueError) as error:
        raise RuntimeError(str(error) if type(error) is ValueError else "Could not verify the canonical applied AWS infrastructure state.") from None
    return outputs, {"backend": backend, "lineage": state["lineage"], "serial": state["serial"], "region": identity["region"]}


def require_disposable_policy(account: str, endpoint: str, artifact_bucket: str) -> dict:
    """Bind the disposable policy to one canonical applied infrastructure state."""
    outputs, evidence = applied_state(account)
    expected = {"account_id": account, "cluster_name": f"trove-{ENVIRONMENT}",
                "cluster_endpoint": endpoint, "artifact_bucket": artifact_bucket,
                "region": evidence["region"], "recovery_policy": {"mode": "disposable", "window_days": None}}
    for name, value in expected.items():
        if outputs.get(name) != value:
            raise RuntimeError("Reset requires matching applied disposable recovery policy and cluster identity.")
    spec = application("infrastructure").get("spec", {})
    source = spec.get("source", {})
    if (spec.get("sources") or source.get("repoURL") != set_aws_revision.REPOSITORY or
            source.get("path") not in ("TroveInfrastructure/infrastructure/aws-disposable",
                                       "TroveInfrastructure/infrastructure/aws-dev-disposable")):
        raise RuntimeError("Reset requires the deployed disposable infrastructure overlay.")
    return {key: evidence[key] for key in ("backend", "lineage", "serial")}


def backup_items(kind: str) -> list[dict]:
    value = get(kind, "--namespace", NAMESPACE)
    if not isinstance(value, dict) or not isinstance(value.get("items"), list):
        raise RuntimeError("Could not verify outstanding backup workloads.")
    return value["items"]


def require_no_backup_workloads(schedules: bool = True) -> None:
    """Reject outstanding backups, including jobs left by removed CronJobs, and unless allowed, schedules."""
    if schedules and backup_items("scheduledbackups.postgresql.cnpg.io"):
        raise RuntimeError("--no-backups conflicts with deployed backup schedules")
    for backup in backup_items("backups.postgresql.cnpg.io"):
        if backup.get("status", {}).get("phase") not in ("completed", "failed"):
            raise RuntimeError("Reset is blocked by an outstanding database backup.")
    for job in backup_items("jobs.batch"):
        metadata = job.get("metadata", {})
        template = job.get("spec", {}).get("template", {})
        if (metadata.get("name") == ARTIFACT_BACKUP or metadata.get("name", "").startswith(f"{ARTIFACT_BACKUP}-") or
                any(ref.get("kind") == "CronJob" and ref.get("name") == ARTIFACT_BACKUP
                    or ref.get("kind") in ("Backup", "ScheduledBackup")
                    and ref.get("apiVersion", "").partition("/")[0] == "postgresql.cnpg.io"
                    for ref in metadata.get("ownerReferences", [])) or
                metadata.get("labels", {}).get("troveplatform.org/backup") == "true" or
                template.get("metadata", {}).get("labels", {}).get("troveplatform.org/backup") == "true" or
                template.get("spec", {}).get("serviceAccountName") == ARTIFACT_BACKUP):
            status = job.get("status", {})
            if status.get("active", 0) or status.get("terminating", 0) or not any(
                    condition.get("type") in ("Complete", "Failed") and condition.get("status") == "True"
                    for condition in status.get("conditions", [])):
                raise RuntimeError("Reset is blocked by an outstanding backup job.")


def inventory(artifact_bucket: str, backup_bucket: str | None) -> dict:
    """Check the live bucket and inventory retained archives separately."""
    def uid(value: dict) -> str:
        identity = value.get("metadata", {}).get("uid")
        if not isinstance(identity, str) or not identity:
            raise RuntimeError("Reset target lacks an immutable Kubernetes identity.")
        return identity

    cluster = get(f"clusters.postgresql.cnpg.io/{CLUSTER}", "--namespace", NAMESPACE)
    claims = (get("persistentvolumeclaims", "--namespace", NAMESPACE, "--selector", f"cnpg.io/cluster={CLUSTER}")
              or {}).get("items", [])
    claim_uids = {claim["metadata"]["name"]: uid(claim) for claim in claims}
    if len(claim_uids) != len(claims):
        raise RuntimeError("Reset claim inventory contains duplicate identities.")
    # Volumes bound to the Cluster's claims, also after the claims are gone.
    volumes = {}
    for volume in (get("persistentvolumes") or {}).get("items", []):
        claim = volume.get("spec", {}).get("claimRef") or {}
        if claim.get("namespace") != NAMESPACE or re.fullmatch(rf"{CLUSTER}-[0-9]+(-wal)?", claim.get("name", "")) is None:
            continue
        handle = (volume["spec"].get("csi") or {}).get("volumeHandle")
        if handle is None or re.fullmatch(r"vol-[0-9a-f]+", handle) is None:
            raise RuntimeError(f"the volume {volume['metadata']['name']} is not an EBS volume")
        claim_uid = claim.get("uid")
        if not isinstance(claim_uid, str) or not claim_uid:
            raise RuntimeError(f"Reset volume {volume['metadata']['name']} names the claim {claim['name']} without a UID, "
                               "so its incarnation is unknown. Review the volume before the reset.")
        if claim["name"] in claim_uids and claim_uid != claim_uids[claim["name"]]:
            raise RuntimeError(f"Reset volume {volume['metadata']['name']} names an earlier incarnation of the claim "
                               f"{claim['name']}, not the reviewed one. A restore keeps such a volume; remove it after "
                               "review, then run the reset again.")
        name = volume["metadata"]["name"]
        if name in volumes:
            raise RuntimeError("Reset volume inventory contains duplicate identities.")
        if ebs_volume_exists(handle, claim["name"]):
            volumes[name] = {"volume": handle, "claim": claim["name"], "uid": uid(volume), "claim_uid": claim_uid}
        else:
            volumes[name] = {"volume": None, "claim": claim["name"], "uid": uid(volume), "claim_uid": claim_uid}
    config = get("configmap", SERVER_CONFIG, "--namespace", NAMESPACE)
    if config is None:
        raise RuntimeError(f"{SERVER_CONFIG} does not exist, because the site is closed. Run the cluster stage without "
                           "activation evidence first; it opens no public access.")
    if config.get("data", {}).get("S3_BUCKET") != artifact_bucket:
        raise RuntimeError(f"{SERVER_CONFIG} names another artifact bucket than {artifact_bucket}")
    backups = copy = None
    if backup_bucket is not None:
        check_backup_configuration(cluster, backup_bucket)
        backups = [f"s3://{backup_bucket}/{prefix}" for prefix in database_prefixes(backup_bucket)]
        copy = f"s3://{backup_bucket}/artifacts/"
    elif (get(f"objectstores.barmancloud.cnpg.io/{OBJECT_STORE}", "--namespace", NAMESPACE) is not None or
          get("cronjob", ARTIFACT_BACKUP, "--namespace", NAMESPACE) is not None or
          any(plugin.get("name") == BACKUP_PLUGIN
              for database in (cluster, get("clusters.postgresql.cnpg.io/keycloak-db", "--namespace", NAMESPACE))
              for plugin in (database or {}).get("spec", {}).get("plugins", []))):
        raise RuntimeError("--no-backups conflicts with deployed backup resources")
    else:
        require_no_backup_workloads()
    return {"cluster": cluster is not None, "cluster_uid": uid(cluster) if cluster is not None else None,
            "claims": sorted(claim_uids), "claim_uids": claim_uids,
            "volumes": volumes, "backups": backups, "bucket": artifact_bucket, "artifact_copy": copy}


def platform_credential(name: str) -> dict | None:
    """The identity of a platform credential's secret, never its value, or None when it does not exist."""
    try:
        secret = json.loads(aws("secretsmanager", "describe-secret", "--secret-id", name))
    except RuntimeError as error:
        if "ResourceNotFoundException" in str(error):
            return None
        raise
    arn = secret.get("ARN")
    if (secret.get("Name") != name or not isinstance(arn, str) or
            re.fullmatch(rf"arn:aws:secretsmanager:[a-z0-9-]+:[0-9]{{12}}:secret:{name}-[A-Za-z0-9]{{6}}", arn) is None):
        raise RuntimeError(f"the secret {name} has no valid identity")
    return {"name": name, "arn": arn, "versions": sorted(secret.get("VersionIdsToStages") or {}),
            "scheduled": secret.get("DeletedDate") is not None}


def platform_credentials() -> list[dict]:
    """The platform credentials of the environment, also those that are scheduled for deletion."""
    names = remove_aws_platform_credentials.names(
        lambda *arguments: json.loads(aws(*arguments) or "null"), PLATFORM_CREDENTIALS, planned_deletion=True)
    for name in names:
        if not remove_aws_platform_credentials.is_credential(PLATFORM_CREDENTIALS, name):
            raise RuntimeError(f"the secret {name} is not a platform credential; review it before the reset")
    # The listing can lag behind by some minutes and still name a deleted secret.
    return [credential for credential in map(platform_credential, names) if credential is not None]


def valid_credential_record(entries) -> bool:
    return isinstance(entries, list) and all(
        isinstance(entry, dict) and all(isinstance(entry.get(key), str) for key in ("name", "arn")) and
        remove_aws_platform_credentials.is_credential(PLATFORM_CREDENTIALS, entry["name"]) and
        isinstance(entry.get("versions"), list) and all(isinstance(version, str) for version in entry["versions"])
        for entry in entries)


def require_reviewed_credentials(found: list[dict], reviewed: list[dict], database_exists: bool) -> None:
    """Refuse a credential that is not the reviewed one. Once the database is gone, an earlier run may have deleted some."""
    def same(credential: dict, other: dict) -> bool:
        # A secret that is scheduled for deletion takes no new version.
        return (credential["arn"] == other["arn"] and
                (credential["scheduled"] or credential["versions"] == other["versions"]))

    changed = [credential["name"] for credential in found if not any(same(credential, other) for other in reviewed)]
    if database_exists:
        changed += sorted({other["name"] for other in reviewed} - {credential["name"] for credential in found})
    if changed:
        raise RuntimeError(f"Platform credentials changed after the reviewed inventory: {', '.join(changed)}. " + (
            "Nothing was deleted. Review a new inventory." if database_exists else
            "The database is already deleted. Review them, delete them with remove_aws_platform_credentials.py and run the reset again."))


def delete_platform_credentials(credentials: list[dict], wait_seconds: float = 300) -> None:
    """Delete the secrets at once and wait until their names are gone; Secrets Manager deletes asynchronously."""
    for credential in credentials:
        aws("secretsmanager", "delete-secret", "--secret-id", credential["arn"], "--force-delete-without-recovery",
            "--query", "Name")
    deadline = time.monotonic() + wait_seconds
    for credential in credentials:
        while platform_credential(credential["name"]) is not None:
            if time.monotonic() >= deadline:
                raise RuntimeError(f"the platform credential {credential['name']} still exists; run the reset again")
            time.sleep(2)
        print(f"Deleted the platform credential {credential['name']}.")
    require_reviewed_credentials(platform_credentials(), [], database_exists=False)


@contextlib.contextmanager
def stopped_site():
    """Add to every failure while the site is stopped what state it is in and how to continue."""
    try:
        yield
    except RuntimeError as error:
        raise RuntimeError(f"{error}\nAutomated sync is off and the server is stopped, or the reset was stopping them. Correct the "
                           "cause and run the reset again, which deletes what is left. While the database exists and is "
                           "not being deleted, the reset can also be abandoned as AWS.md describes under Abandoning a Reset.") from error


def stop_credential_writers(wait_seconds: float = 600) -> None:
    """Stop the server, which the next sync starts again, and wait until neither it nor the operator Job runs."""
    if get("deployment", SERVER_DEPLOYMENT, "--namespace", NAMESPACE) is not None:
        kubectl("scale", "deployment", SERVER_DEPLOYMENT, "--namespace", NAMESPACE, "--replicas=0")
    deadline = time.monotonic() + wait_seconds

    def running() -> list[str]:
        # Between two attempts the Job has no pod.
        job = get("job", DATABASE_OPERATOR, "--namespace", NAMESPACE)
        finished = job is None or any(condition.get("type") in ("Complete", "Failed") and condition.get("status") == "True"
                                      for condition in job.get("status", {}).get("conditions", []))
        pods = get("pods", "--namespace", NAMESPACE, "--selector", f"app in ({SERVER_DEPLOYMENT},{DATABASE_OPERATOR})") or {}
        names = [f"pod {pod['metadata']['name']}" for pod in pods.get("items", [])
                 if pod.get("status", {}).get("phase") not in ("Succeeded", "Failed")]
        return names + ([] if finished else [f"Job {DATABASE_OPERATOR}"])

    while names := running():
        if time.monotonic() >= deadline:
            raise RuntimeError(f"These still run: {', '.join(names)}. Nothing was deleted by this run.")
        time.sleep(5)


def database_prefixes(backup_bucket: str) -> list[str]:
    """The Trove database's server prefixes: databases/trove-db/ and databases/trove-db-NUMBER/ of replacements."""
    listing = json.loads(aws("s3api", "list-objects-v2", "--bucket", backup_bucket, "--prefix", "databases/",
                             "--delimiter", "/", "--query", "CommonPrefixes[].Prefix"))
    return sorted(prefix for prefix in listing or [] if re.fullmatch(rf"databases/{SERVER}/", prefix))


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
        if parameters.get("barmanObjectName") != OBJECT_STORE or re.fullmatch(SERVER, server) is None:
            raise RuntimeError(f"the Cluster archives to {parameters.get('barmanObjectName')}/{server}, "
                               f"not to a {CLUSTER}, {CLUSTER}-NUMBER or {CLUSTER}-GENERATION server in {OBJECT_STORE}")
    job = get("cronjob", ARTIFACT_BACKUP, "--namespace", NAMESPACE)
    if job is None:
        raise RuntimeError(f"the CronJob {ARTIFACT_BACKUP} does not exist; use --no-backups if backups are not configured")
    containers = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"]
    environment = {item["name"]: item.get("value") for container in containers for item in container.get("env", [])}
    if environment.get("BACKUP_BUCKET") != backup_bucket:
        raise RuntimeError(f"the artifact copy goes to {environment.get('BACKUP_BUCKET')}, not to {backup_bucket}")


def kubectl_input(document: dict, *arguments: str) -> str:
    """kubectl with a JSON document on standard input."""
    result = subprocess.run(["kubectl", *arguments], input=json.dumps(document), capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"kubectl {arguments[0]} failed: {result.stderr.strip()}")
    return result.stdout


def empty_prefix(bucket: str, account: str, prefix: str) -> bool:
    """Whether the bucket has no object version, delete marker or multipart upload under the prefix."""
    def first(operation: str, limit: str) -> dict:
        output = aws("s3api", operation, "--bucket", bucket, "--prefix", prefix, "--expected-bucket-owner", account,
                     limit, "1", "--no-paginate")
        return json.loads(output) if output.strip() else {}

    versions = first("list-object-versions", "--max-keys")
    uploads = first("list-multipart-uploads", "--max-uploads")
    return not (versions.get("Versions") or versions.get("DeleteMarkers") or uploads.get("Uploads"))


def archive_servers() -> dict[str, str]:
    """The archive server name each existing database Cluster uses now."""
    servers = {}
    for database in archive_generation.DATABASES:
        cluster = get(f"clusters.postgresql.cnpg.io/{database}", "--namespace", NAMESPACE)
        for plugin in (cluster or {}).get("spec", {}).get("plugins") or []:
            if plugin.get("name") == BACKUP_PLUGIN:
                servers[database] = (plugin.get("parameters") or {}).get("serverName") or database
    return servers


def new_generation(arguments: argparse.Namespace, account: str, endpoint: str, artifact_bucket: str,
                   backup_bucket: str, *, phase: str = "inventory") -> dict:
    """Check the new archive generation and return the inventory record.

    inventory and delete require unused targets and both databases still
    archiving under their earlier names. delete and finish also require the
    applied infrastructure to name the new generation; finish requires the
    root Application to carry the new archive names.
    """
    generation = arguments.new_generation
    names = archive_generation.names(generation)
    outputs, evidence = applied_state(account)
    policy = outputs.get("recovery_policy") or {}
    expected = {"account_id": account, "cluster_name": f"trove-{ENVIRONMENT}", "cluster_endpoint": endpoint,
                "artifact_bucket": artifact_bucket, "backup_bucket": backup_bucket, "region": evidence["region"],
                "runtime_enabled": True, "runtime_access_fenced": False}
    if (any(outputs.get(name) != value for name, value in expected.items()) or policy.get("mode") != "bounded" or
            type(policy.get("window_days")) is not int or policy["window_days"] <= 0):
        raise RuntimeError("A new generation requires the matching applied bounded recovery with open runtime access.")
    if phase != "inventory" and outputs.get("archive_generation") != generation:
        raise RuntimeError("Apply the new archive generation to the infrastructure before the reset.")
    if phase == "finish":
        root = json.dumps(application("root-aws").get("spec", {})).replace('\\"', '"')
        if any(f'"{name}' not in root for name in names.values()):
            raise RuntimeError("Apply the cluster stage with the new archive names, then run the reset again.")
        return {}
    servers = archive_servers()
    if any(servers.get(database) == name for database, name in names.items()):
        raise RuntimeError("A database already archives under the new archive generation. The cluster stage "
                           "reached the running databases before the reset; reconcile the archives first.")
    archives = [f"databases/{name}" for name in names.values()]
    # Bare prefixes, so a key that merely starts with the name also counts.
    if not all(empty_prefix(backup_bucket, account, prefix) for prefix in archives):
        raise RuntimeError("The new archive generation's prefixes in the backup bucket are not empty.")
    clusters = {database: get(f"clusters.postgresql.cnpg.io/{database}", "--namespace", NAMESPACE) or {} for database in names}
    uids = {database: cluster.get("metadata", {}).get("uid") for database, cluster in clusters.items()}
    # An empty replacement of a lost database cannot archive into the archive that its predecessor left.
    if not any(condition.get("type") == "ContinuousArchiving" and condition.get("status") == "True"
               for condition in clusters["keycloak-db"].get("status", {}).get("conditions", [])):
        raise RuntimeError("The retained keycloak-db does not archive its WAL. Restore it, or repair its archiving, before the reset.")
    return {"format_version": 1, "kind": "new-generation", "environment": ENVIRONMENT, "account": account,
            "region": evidence["region"], "archive_generation": generation,
            "retained_servers": servers, "trove_db_uid": uids["trove-db"],
            "keycloak_db_uid": uids["keycloak-db"],
            "empty_prefixes": [f"s3://{backup_bucket}/{prefix}" for prefix in archives],
            "state": {"lineage": evidence["lineage"], "serial": evidence["serial"]}}


def generation_phase(arguments: argparse.Namespace, found: dict) -> tuple[str, dict]:
    """delete until the deletion is recorded; finish afterwards."""
    try:
        record = json.loads(Path(arguments.inventory).read_bytes())
    except (OSError, ValueError):
        raise RuntimeError("Could not read the new generation's inventory record.") from None
    if (not isinstance(record, dict) or record.get("kind") != "new-generation" or
            record.get("archive_generation") != arguments.new_generation or not record.get("trove_db_uid")):
        raise RuntimeError("The inventory record belongs to another generation or names no Trove database.")
    if record.get("deleted") is not None:
        return "finish", record
    if not valid_credential_record(record.get("platform_credentials")):
        raise RuntimeError("The inventory record holds no valid list of platform credentials. Record and review a new inventory.")
    if found["cluster_uid"] not in (None, record["trove_db_uid"]):
        raise RuntimeError("Another Trove database exists before the reset recorded its deletion, for example because the "
                           "cluster stage was applied early. Start again with another new generation.")
    return "delete", record


def replace_record(path: Path, record: dict) -> None:
    """Replace the inventory record atomically and durably, readable only by the operator."""
    temporary = path.with_name(f".{path.name}.{os.getpid()}")
    try:
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, "w") as stream:
            stream.write(json.dumps(record, indent=2, sort_keys=True) + "\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def write_record(path: Path, record: dict) -> None:
    """Write the reviewed evidence record once, readable only by the operator."""
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "w") as stream:
        stream.write(json.dumps(record, indent=2, sort_keys=True) + "\n")


def start_generation(generation: str, wait_seconds: float) -> list[str]:
    """Wait until both databases archive under the new names and are ready, then start a base backup of each."""
    names = archive_generation.names(generation)
    deadline = time.monotonic() + wait_seconds
    while True:
        clusters = {database: get(f"clusters.postgresql.cnpg.io/{database}", "--namespace", NAMESPACE)
                    for database in names}
        if archive_servers() == names and all(
                any(condition.get("type") == "Ready" and condition.get("status") == "True"
                    for condition in (cluster or {}).get("status", {}).get("conditions", []))
                for cluster in clusters.values()):
            break
        if time.monotonic() >= deadline:
            raise RuntimeError("The databases did not become ready under the new archive generation in time; "
                               "check kubectl get clusters -n trove, then rerun the reset to resume.")
        time.sleep(5)
    backups = [start_backup(database, generation) for database in names]
    print(f"Started the base backups {', '.join(backups)} under the new archive generation.")
    return backups


def base_backups(database: str, generation: str) -> list[dict]:
    """The base backups that this tool or the restore tool started under the generation."""
    items = (get("backups.postgresql.cnpg.io", "--namespace", NAMESPACE, "--selector", f"{GENERATION_LABEL}={generation}")
             or {}).get("items", [])
    return [item for item in items if item["spec"]["cluster"]["name"] == database]


def start_backup(database: str, generation: str) -> str:
    """Start the generation's base backup of a database, which the schedule took under the earlier name; keep one that has not failed."""
    for item in base_backups(database, generation):
        if item.get("status", {}).get("phase") != "failed":
            return item["metadata"]["name"]
    created = json.loads(kubectl_input(
        {"apiVersion": "postgresql.cnpg.io/v1", "kind": "Backup",
         "metadata": {"generateName": f"{database}-{generation[:8]}-", "namespace": NAMESPACE,
                      "labels": {GENERATION_LABEL: generation}},
         "spec": {"cluster": {"name": database}, "method": "plugin", "pluginConfiguration": {"name": BACKUP_PLUGIN}}},
        "create", "-f", "-", "--output", "json"))
    return created["metadata"]["name"]


def automated(name: str) -> dict | None:
    return application(name)["spec"].get("syncPolicy", {}).get("automated")


def stop_automated_sync() -> dict:
    """Turn off automated sync, root first, and end running operations; return the root's policy to restore.

    A root operation that was still running can restore a child's policy, so
    the steps repeat until none of the three has automated sync.
    """
    policy = {key: value for key, value in (automated("root-aws") or {}).items() if key != "enabled"} or ROOT_AUTOMATED
    for _ in range(3):
        for name in APPLICATIONS:
            if not paused(name):
                kubectl("patch", "application", name, "--namespace", "argocd", "--type", "json",
                        f"--field-manager={set_aws_revision.FIELD_MANAGER}",
                        "--patch", '[{"op": "remove", "path": "/spec/syncPolicy/automated"}]')
                print(f"Turned off automated sync of {name}.")
        for name in APPLICATIONS:
            end_operation(name)
        if all(paused(name) for name in APPLICATIONS):
            return policy
    raise RuntimeError("automated sync came back on; check kubectl get applications -n argocd")


def paused(name: str) -> bool:
    """No automated sync, or one that a restore holds with enabled: false."""
    policy = automated(name)
    return policy is None or policy.get("enabled") is False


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
    aws("s3", "rm", f"s3://{found['bucket']}", "--recursive", "--only-show-errors")
    print(f"Deleted the objects in the artifact bucket {found['bucket']}.")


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
    parser.add_argument("--new-generation", metavar="UUID",
                        help="reset a bounded deployment into this new site.archive_generation")
    parser.add_argument("--record", type=Path, help="write the new generation's inventory record here (without --yes)")
    parser.add_argument("--inventory", type=Path, help="the inventory record that --new-generation --yes resets from")
    parser.add_argument("--yes", action="store_true", help="delete and deploy; without it, only list what is deleted")
    parser.add_argument("--wait-seconds", type=int, default=300,
                        help="how long to wait for a sync of the new revision to start (default 300)")
    parser.add_argument("--generation-wait-seconds", type=int, default=1800,
                        help="how long to wait for both databases under the new archive generation (default 1800)")
    arguments = parser.parse_args()
    try:
        archive_generation.names(arguments.new_generation)
    except ValueError as error:
        parser.error(str(error))
    if arguments.new_generation and arguments.no_backups:
        parser.error("--new-generation requires --backup-bucket")
    if arguments.record is not None and (not arguments.new_generation or arguments.yes):
        parser.error("--record writes the inventory of --new-generation without --yes")
    if (arguments.inventory is not None) != bool(arguments.new_generation and arguments.yes):
        parser.error("--new-generation --yes takes the --inventory record of the inventory run")
    try:
        revision, digests, validator_identity = set_aws_revision.candidate(arguments.candidate)
    except (OSError, ValueError, argparse.ArgumentTypeError) as error:
        parser.error(str(error))
    account, endpoint, operator = require_development(arguments.environment)
    try:
        artifact_bucket = bucket(arguments.artifact_bucket, "artifacts")
        backup_bucket = None if arguments.no_backups else bucket(arguments.backup_bucket, "backups")
    except argparse.ArgumentTypeError as error:
        parser.error(str(error))
    found = inventory(artifact_bucket, backup_bucket)
    if backup_bucket is None:
        policy_evidence = require_disposable_policy(account, endpoint, artifact_bucket)
    elif arguments.new_generation and not arguments.yes:
        policy_evidence = new_generation(arguments, account, endpoint, artifact_bucket, backup_bucket)
    phase, record = generation_phase(arguments, found) if arguments.new_generation and arguments.yes else (None, None)
    # The finish run deletes nothing, and the new database may already have created its own credentials.
    credentials = [] if phase == "finish" else platform_credentials()
    print(f"Reset of the {arguments.environment} Trove database for {revision}:")
    print(f"  Cluster {CLUSTER}: {'present' if found['cluster'] else 'absent'}")
    print(f"  Claims: {', '.join(found['claims']) or 'none'}")
    volumes = [f"{name} ({volume['volume'] or 'EBS volume already deleted'})" for name, volume in found["volumes"].items()]
    print(f"  Volumes: {', '.join(volumes) or 'none'}")
    print(f"  Backups: {', '.join(found['backups'] or []) or 'none'}")
    print(f"  Artifact bucket: s3://{found['bucket']} (every object)")
    print(f"  Artifact copy: {found['artifact_copy'] or 'none'}")
    if phase != "finish":
        print(f"  Platform inference credentials, deleted without recovery: {'' if credentials else 'none'}".rstrip())
        for credential in credentials:
            print(f"    {credential['arn']} (versions {', '.join(credential['versions']) or 'none'})")
    if backup_bucket is not None and not arguments.new_generation:
        if arguments.yes:
            raise RuntimeError("Reset is blocked with managed backups. Reset into a new generation with --new-generation.")
        print("Inventory only. Managed backups require --new-generation.")
        return
    if arguments.new_generation:
        print(f"  New archive generation: {arguments.new_generation}")
        print("  Kept: the backup bucket with every earlier archive, the keyrings and the Keycloak database")
        if certificate_active():
            print(f"  Certificate: active. {CLOSED_FIRST}")
    if not arguments.yes:
        if arguments.record is not None:
            write_record(arguments.record, policy_evidence | {"platform_credentials": credentials})
            print(f"Wrote the new generation's inventory record to {arguments.record}.")
        print("Nothing was changed. Run again with --yes to delete these and deploy the new commit.")
        return
    if arguments.new_generation:
        new_generation_reset(arguments, account, endpoint, operator, artifact_bucket, backup_bucket, found,
                             credentials, phase, record, (revision, digests, validator_identity))
        return
    # The first inventory made every check that needs no stopped site.
    with stopped_site():
        policy = stop_automated_sync()
        stop_credential_writers()
        # Recheck after ending any Argo operation that could have recreated a
        # schedule or started a backup since the first inventory.
        if require_disposable_policy(account, endpoint, artifact_bucket) != policy_evidence:
            raise RuntimeError("Applied disposable policy or state identity changed during reset preparation.")
        refreshed = inventory(artifact_bucket, backup_bucket)
        if refreshed != found:
            raise RuntimeError("Reset targets changed after the reviewed inventory; no deletion was started.")
        remaining = platform_credentials()
        require_reviewed_credentials(remaining, credentials, found["cluster"])
        delete_data(found)
        delete_platform_credentials(remaining)
        root = set_aws_revision.Kubectl()
        root.patch(set_aws_revision.patch(revision, digests, validator_identity))
        root.patch({"spec": {"syncPolicy": {"automated": policy}}})
    print(f"Set root-aws to {revision} and turned its automated sync on again.")
    set_aws_revision.wait_for_operation(root, revision, arguments.wait_seconds)


CLOSED_FIRST = ("The cluster stage closes the site first, without certificate generation and candidate, because an active certificate "
                "requires a synchronized candidate. Then run the setup stages from certificate-issuance.")


def certificate_active() -> bool:
    """Whether the cluster stage applied last rendered the platform certificate into the root Application."""
    return "../components/certificate-issuance" in json.dumps(application("root-aws")["spec"]["source"])


def new_generation_reset(arguments, account, endpoint, operator, artifact_bucket, backup_bucket, found, credentials,
                         phase, record, candidate) -> None:
    """Delete the earlier generation's database with sync paused, then finish after the cluster stage.

    The cluster stage turns automated sync on again, and its sync moves both
    databases to the new archive names. Applied before the deletion, it would
    archive the earlier database into the new generation. The first run
    therefore pauses sync first, requires both databases to archive under
    their earlier names and deletes; the cluster stage follows; a second run
    waits for the new databases and starts their base backups.
    """
    revision, digests, validator_identity = candidate
    root = set_aws_revision.Kubectl()
    if phase == "delete":
        require_reviewed_credentials(credentials, record["platform_credentials"], found["cluster"])
        require_no_backup_workloads(schedules=False)
        # Refuse everything that needs no stopped site before stopping it.
        new_generation(arguments, account, endpoint, artifact_bucket, backup_bucket, phase="delete")
        with stopped_site():
            stop_automated_sync()
            stop_credential_writers()
            # Recheck after ending any Argo operation that could have changed the databases or started a backup.
            new_generation(arguments, account, endpoint, artifact_bucket, backup_bucket, phase="delete")
            require_no_backup_workloads(schedules=False)
            if inventory(artifact_bucket, backup_bucket) != found:
                raise RuntimeError("Reset targets changed after the reviewed inventory; no deletion was started.")
            remaining = platform_credentials()
            require_reviewed_credentials(remaining, record["platform_credentials"], found["cluster"])
            # A rerun after an interruption deletes what is left, empties the bucket and sets the revision again.
            delete_data(found)
            delete_platform_credentials(remaining)
            root.patch(set_aws_revision.patch(revision, digests, validator_identity))
            record["deleted"] = {"revision": revision, "artifact_bucket": artifact_bucket, "operator": operator,
                                 "recorded_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
            replace_record(Path(arguments.inventory), record)
        print(f"Set root-aws to {revision} with automated sync paused. Apply the cluster stage with the new "
              "archive generation, then run the reset again with --yes to finish.")
        if certificate_active():
            print(CLOSED_FIRST)
        return
    deleted = record["deleted"]
    if (found["cluster_uid"] == record["trove_db_uid"] or deleted.get("revision") != revision or
            deleted.get("artifact_bucket") != artifact_bucket):
        raise RuntimeError("The recorded deletion belongs to another candidate or bucket, or the inventoried "
                           "Trove database still exists.")
    new_generation(arguments, account, endpoint, artifact_bucket, backup_bucket, phase="finish")
    if paused("root-aws"):
        root.patch({"spec": {"syncPolicy": {"automated": {**ROOT_AUTOMATED, "enabled": True}}}})
        print("Turned automated sync of root-aws on again.")
    set_aws_revision.wait_for_operation(root, revision, arguments.wait_seconds)
    start_generation(arguments.new_generation, arguments.generation_wait_seconds)
    print("Run recover_aws_environment.py reconcile next, then verify, both with this record as --reset-record; the "
          "server starts only on a reconciled database.")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as error:
        sys.exit(f"Failed: {error}")
