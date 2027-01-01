# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Reset the development environment to a new candidate, from the preflight to the open site.

    python3 tools/run_aws_procedure.py SITE_JSON reset [--restart] [--approve SHA256]

The published candidate lies at the descriptor's `candidate` path. Every other
value is derived, and the command writes the descriptor. It runs
setup_aws_environment.py, reset_aws_database.py and recover_aws_environment.py
in the order of the steps below, each with a fresh provisioning session, and
asks for three approvals: the start, the deletion and public access. Without a
terminal it prints the approval's hash and ends; repeat it with --approve.
Every other stage continues only when its plan holds exactly the changes that
the stage makes.

Repeat the command after a failure or an interruption. The private directory
reset-GENERATION next to the setup records holds what is approved and finished.
A step that was interrupted finds its own progress in the tools' records and
the live state. After the deletion, --restart continues the reset under
another archive generation from a new inventory, with approvals of its own.
"""

import argparse
import copy
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_aws_environment_runtime as observer  # noqa: E402
import recover_aws_environment  # noqa: E402
import reset_aws_database  # noqa: E402
import setup_aws_environment as setup  # noqa: E402
from reset_aws_database import OUTAGE, WINDOW_TEXT, backup_window  # noqa: E402
from setup_aws_environment import Stop, encode, read_object, require, sha  # noqa: E402
import verify_aws_runtime_plan  # noqa: E402

SCRIPT = Path(__file__).resolve()
CERTIFICATE = "trove-main-tls-cert"
PUBLISHER = "trove-certificate-publisher"
# The status of a run that ends at an approval.
AWAITING_APPROVAL = 3
# cert-manager requests a certificate at its renewal time, also when the Certificate is created again.
RENEWAL_MARGIN = timedelta(days=1)
# A step that can create it must have ended before. A sync that it started can outlast the provisioning session of one hour:
# Argo CD ends it after controller.sync.timeout.seconds in bootstrap/helm-values/aws.yaml, which is 6 hours.
RENEWAL_REST = timedelta(hours=8)
# The publisher runs every two minutes for at most 720 seconds.
PUBLICATION_LIMIT = 900
# The names of the steps in their order. The approval of the same step precedes it.
STEPS = ("infrastructure", "inventory", "deletion", "closed", "certificate-issuance", "internal", "finish", "reconcile",
         "verify", "activation", "public", "site")
# Between the deletion and the first verified plan of the public site.
OFFLINE = ("closed", "finish", "reconcile", "verify", "activation")
# The setup stage of a step.
STAGES = {"certificate-issuance": "certificate-issuance", "internal": "cluster", "public": "cluster"}
# The resources that a cluster stage updates. The Argo CD release, for example, is not among them.
CLUSTER_CHANGES = {"kubernetes_manifest.root", "terraform_data.certificate_activation[0]",
                   "terraform_data.certificate_activation_refresh", "terraform_data.site_values"}


class ApprovalNeeded(Exception):
    """The run ends until someone approves the printed hash."""


def now():
    return datetime.now(timezone.utc)


def next_run(schedule, after):
    """The next time of a daily schedule in UTC. CloudNativePG puts the seconds first."""
    fields = schedule.split()
    minute, hour, *rest = fields[1:] if len(fields) == 6 else fields
    require(len(fields) in (5, 6) and minute.isdigit() and hour.isdigit() and rest == ["*"] * 3,
            f"The backup schedule {schedule} is not a daily one, so the outage cannot be planned around it.")
    run = after.replace(hour=int(hour), minute=int(minute), second=0, microsecond=0)
    return run if run >= after else run + timedelta(days=1)


def next_descriptor(site, *, configuration, candidate_sha256, generation, version, leaf):
    """The descriptor of the next generation. Its certificate stays registered, so only its current version is named."""
    result = copy.deepcopy(site)
    result.update(configuration_revision=configuration, candidate_sha256=candidate_sha256)
    result["site"]["archive_generation"] = generation
    result.pop("activation_evidence", None)
    result.pop("database_evidence", None)
    bootstrap = result["site"].get("recovery_bootstrap")
    if bootstrap:
        # The new Trove database is empty. A restored keycloak-db stays as it is.
        bootstrap["clusters"] = [name for name in bootstrap["clusters"] if name != "trove-db"]
        if not bootstrap["clusters"]:
            del result["site"]["recovery_bootstrap"]
    result["certificate"] = {key: site["certificate"][key] for key in ("store_arn", "generation", "trust_roots")} | {
        "source": "retained", "current_version": version, "leaf_sha256": leaf}
    return result


def require_infrastructure_change(plan):
    """The infrastructure plan records the archive generation and changes nothing else."""
    found = [item["address"] for item in plan.get("resource_changes", []) if item["change"]["actions"] not in (["no-op"], ["read"])]
    found += [f"{item['address']} (drift)" for item in plan.get("resource_drift", []) if not verify_aws_runtime_plan.bucket_readback(item)]
    found += [f"output {name}" for name, change in plan.get("output_changes", {}).items()
              if change["actions"] != ["no-op"] and name != "archive_generation"]
    require(not found, "The infrastructure plan has other changes than the archive generation: " + ", ".join(found))


def require_cluster_change(environment, step, changes, values, root):
    """A plan of a cluster stage updates only what the stage changes, each site value to exactly its new value.

    The verifier derives the patches of the root Application from the site values, and no other field of the root changes."""
    site = environment.data["site"]
    public, consumers, issuing = step == "public", step in ("internal", "public"), step != "closed"
    found = [f"{'+'.join(item['actions'])} {item['address']}" for item in changes if item["actions"] != ["read"] and not (
        item["actions"] == ["update"] and item["address"] in (
            CLUSTER_CHANGES if item["section"] == "resource_changes" else {"kubernetes_manifest.root"}))]
    recovered = (site.get("recovery_bootstrap") or {}).get("clusters", [])
    expected = {"archive_generation": site["archive_generation"], "apps_overlay": site["overlay"] if consumers else "closed",
                "public_access": "true" if public else "false", "certificate_publisher_suspended": "false" if consumers else "true",
                "certificate_generation": environment.certificate["generation"] if issuing else "disabled"}
    if "trove-db" not in recovered:
        expected["trove_db_recovery_source"] = ""
    internal = ["../components/consumers-internal"] if consumers and not public else []
    components = {
        "infrastructure_components": (["../components/certificate-issuance"] if issuing else []) + internal +
                                     ([] if consumers else ["../components/consumers-closed"]),
        "apps_components": internal + (["../components/inference-provider"] if consumers and site.get("inference_provider") else [])}
    stages = {f"../components/{name}" for name in ("certificate-issuance", "consumers-internal", "consumers-closed",
                                                   "inference-provider", *(["trove-db-recovery"] if "trove-db" not in recovered else []))}
    for name, (before, after) in values.items():
        if name in components:
            # The components of the site itself, such as its identity provider, stay.
            kept = [item for item in json.loads(before or "[]") if item not in stages]
            valid = sorted(json.loads(after)) == sorted(kept + components[name])
        else:
            valid = name in expected and after == expected[name]
        if not valid:
            found.append(f"site value {name}")
    found += [f"root Application field {name}" for name in root]
    require(not found, f"The plan of the step {step} has unexpected changes: " + ", ".join(found))


class Procedure:
    """The descriptor and the private records of the unfinished reset."""

    def __init__(self, site):
        self.site = setup.outside(site)
        data = read_object(self.site.read_bytes())
        self.environment = data.get("environment")
        require(self.environment == "dev", "The reset deletes data and runs only in dev. Every other environment keeps one approval "
                "per stage of setup_aws_environment.py.")
        self.work = self.site.parent / f"trove-{self.environment}-operator"
        self.next = self.site.with_name(self.site.name + ".next")
        self.directory, self.state = None, None
        states = {path.parent: read_object(path.read_bytes()) for path in self.work.glob("reset-*/procedure.json")}
        # A restart continues a reset under another generation in a directory of its own, which ends the earlier one.
        restarted = {state.get("restarted_from") for state in states.values()}
        found = [directory for directory, state in states.items()
                 if not state.get("finished") and state["archive_generation"] not in restarted]
        require(len(found) <= 1, "More than one reset is unfinished: " + ", ".join(map(str, found)))
        if found:
            self.directory, self.state = found[0], read_object((found[0] / "procedure.json").read_bytes())

    def save(self):
        reset_aws_database.replace_record(self.directory / "procedure.json", self.state)

    def renewed(self):
        """Drop the activation record of an earlier version of the certificate, and the plan and the approval of public access."""
        site = read_object(self.site.read_bytes())
        reference = site.get("activation_evidence")
        if reference is None:
            return
        pin, certificate = read_object((self.site.parent / reference["path"]).read_bytes())["certificate"], site["certificate"]
        if (pin["version"], pin["leaf_sha256"]) == (certificate["current_version"], certificate["leaf_sha256"]):
            return
        self.state["completed"] = [name for name in self.state["completed"] if name not in ("activation", "public")]
        for part in ("records", "approvals"):
            self.state[part].pop("public", None)
        self.save()
        # Last, so that a run that is interrupted before this finds the difference again.
        del site["activation_evidence"]
        reset_aws_database.replace_record(self.site, site)
        print("The descriptor names another version of the certificate, so the activation record and the approval of public access are made again.")

    def begin(self):
        if self.directory:
            # Nothing was approved, so nothing was changed.
            shutil.rmtree(self.directory)
        generation = str(uuid.uuid4())
        self.directory = setup.private_directory(setup.private_directory(self.work) / f"reset-{generation}")
        self.state = {"archive_generation": generation, "approvals": {}, "completed": [], "records": {}}
        self.save()

    def restart(self, generation):
        """Continue the reset under another archive generation, from its inventory. The earlier records stay."""
        state = self.state
        self.directory = setup.private_directory(setup.private_directory(self.work) / f"reset-{generation}")
        if (self.work / f"reset-{state['archive_generation']}/previous-site.json").exists():
            shutil.copyfile(self.work / f"reset-{state['archive_generation']}/previous-site.json", self.directory / "previous-site.json")
        site = read_object(self.site.read_bytes())
        site["site"]["archive_generation"] = generation
        # The activation record names the earlier generation.
        site.pop("activation_evidence", None)
        reset_aws_database.replace_record(self.site, site)
        # The new state comes last, so an interrupted restart repeats from the earlier one.
        self.state = {"archive_generation": generation, "restarted_from": state["archive_generation"],
                      "approvals": {"restart": state["approvals"]["restart"]}, "completed": [], "records": {},
                      **{key: state[key] for key in ("certificate_requests", "renewal", "descriptor_sha256")}}
        self.save()

    def reference(self, path):
        """An evidence reference of the descriptor."""
        return {"path": str(path.relative_to(self.site.parent)), "sha256": sha(path.read_bytes())}

    def describe(self, **references):
        """Write evidence references into the descriptor."""
        reset_aws_database.replace_record(self.site, read_object(self.site.read_bytes()) | references)

    def deletion(self):
        """The review and the approval hash of the deletion. The state's serial number says nothing about its content."""
        listing, record = (self.directory / "inventory.txt").read_bytes(), read_object((self.directory / "reset.json").read_bytes())
        progress = ("state", "started", "credential_deletions", "deleted")
        return sha(encode({"listing": listing.decode(), "record": {key: value for key, value in record.items() if key not in progress}}))


class Session:
    """The steps that run inside one provisioning session."""

    def __init__(self, procedure, commands=setup.Commands):
        self.p, self.commands = procedure, commands

    def run(self, step):
        environment = setup.Environment(self.p.site) if step != "preflight" else None
        account = environment.data if environment else read_object(self.p.site.read_bytes())
        setup.private_directory(setup.GLOBAL_ROOT)
        ledger = setup.private_directory(setup.GLOBAL_ROOT / f"{account['account']}-{account['environment']}")
        checkout = setup.GLOBAL_ROOT / f"checkout-{sha(str(setup.REPO.resolve()).encode())}.lock"
        with setup.lock_file(ledger / "operator.lock"), setup.lock_file(checkout):
            if environment:
                require(environment.data["site"]["archive_generation"] == self.p.state["archive_generation"],
                        "The descriptor names another archive generation than the unfinished reset.")
                self.open(environment)
            if step in OFFLINE and backup_window(now(), now()):
                self.warn_backup()
            getattr(self, step.replace("-", "_"))()

    def open(self, environment):
        self.e = environment
        self.c = self.commands(environment)
        self.s = setup.Setup(environment, self.c)
        self.s.source()
        self.s.preflight()
        self.s.initialize()
        self.values = self.s.outputs()
        self.kubeconfig = self.s.kubeconfig(self.values)

    @staticmethod
    def head():
        result = subprocess.run(["git", "rev-parse", "HEAD"], cwd=setup.REPO, capture_output=True, text=True)
        require(result.returncode == 0, "The commit of the checkout cannot be read.")
        return result.stdout.strip()

    def kubectl(self, *arguments):
        return self.c.run("kubectl", "--kubeconfig", str(self.kubeconfig), *arguments)

    def get(self, *arguments):
        return read_object(self.kubectl("get", *arguments, "--output", "json") or b"{}")

    def tool(self, name, *arguments, capture=False):
        """Run a tool in this session. It finds the cluster and the initialized infrastructure state in its environment."""
        env = dict(self.c.env, KUBECONFIG=str(self.kubeconfig), TF_DATA_DIR=str(self.e.work / "data-aws"))
        try:
            return self.c.run(sys.executable, "-B", str(setup.TOOLS / name), *map(str, arguments), env=env, foreground=not capture)
        except setup.CommandFailed as error:
            # These tools report their own reason. In the foreground it precedes this line.
            raise Stop(setup.without_traceback((error.diagnostic or b"").decode(errors="replace")) or f"{name} stopped.") from None

    def reset(self, *arguments, capture=False):
        return self.tool("reset_aws_database.py", "--environment", self.e.name, "--candidate", self.e.candidate_path,
                         "--artifact-bucket", self.values["artifact_bucket"], "--backup-bucket", self.values["backup_bucket"],
                         "--new-generation", self.p.state["archive_generation"], *arguments, capture=capture)

    def recover(self, *arguments):
        records = setup.private_directory(self.p.directory / "records")
        self.tool("recover_aws_environment.py", "--environment", self.e.name, "--records", records, *arguments,
                  "--reset-record", self.p.directory / "reset.json")

    def plan(self, root, variables, record, *, verified=True, **options):
        """A plan in a private directory of the reset. Only a verified one can be applied."""
        record.mkdir(mode=0o700, exist_ok=True)
        (record / "site.tfvars.json").write_bytes(encode(variables))
        plan = record / "saved.tfplan"
        arguments = ("plan", "-input=false", "-lock-timeout=60s", "-no-color", f"-var-file={record / 'site.tfvars.json'}", f"-out={plan}")
        if verified:
            self.c.verified_tofu(root, "plan", plan, *arguments, **options)
        else:
            self.c.tofu(root, *arguments)
        return plan, read_object(self.c.tofu(root, "show", "-json", str(plan)))

    def apply(self, root, plan, **options):
        receipt = plan.with_suffix(".tfplan.trove-receipt").read_bytes()
        self.c.verified_tofu(root, "apply", plan, receipt_sha256=sha(receipt), **options)

    def closing_plan(self, record, generation, *, verified=True):
        """The plan that closes the site. The setup stage cluster-closed refuses a site with an active certificate."""
        variables = self.e.variables("aws-cluster", "cluster-closed") | {"archive_generation": generation}
        options = {"close_public_access": True} if verified else {}
        plan, document = self.plan("aws-cluster", variables, record, verified=verified, **options)
        changes = setup.safe_plan(document, "cluster-closed", revision=self.e.revision, live_root=self.s.live_root(self.kubeconfig),
                                  certificate_inputs={key: variables[key] for key in (
                                      "certificate_generation", "certificate_candidate", "certificate_serving_ready", "public_access")})
        environment = copy.copy(self.e)
        environment.data = self.e.data | {"site": self.e.data["site"] | {"archive_generation": generation}}
        require_cluster_change(environment, "closed", changes, setup.site_value_changes(document), setup.root_changes(document))
        return plan, document, any(item["section"] == "resource_changes" and item["actions"] == ["update"] for item in changes)

    def backups_due(self):
        """The daily backups that the expected outage would meet, or None."""
        schedules = {item["metadata"]["name"]: item["spec"]["schedule"]
                     for item in self.get("scheduledbackups.postgresql.cnpg.io", "--namespace", "trove")["items"]}
        artifacts = reset_aws_database.ARTIFACT_BACKUP
        schedules[artifacts] = self.get("cronjob", artifacts, "--namespace", "trove")["spec"]["schedule"]
        start = now()
        if reason := reset_aws_database.outage_in_backup_window(start):
            return reason
        due = {name: next_run(schedule, start) for name, schedule in schedules.items()}
        due = {name: run for name, run in due.items() if run <= start + OUTAGE}
        return "A daily backup starts within the expected outage: " + ", ".join(
            f"{name} at {run:%H:%M} UTC" for name, run in sorted(due.items())) + "." if due else None

    def require_no_backup_due(self):
        due = self.backups_due()
        require(due is None, f"{due} Run the command again afterwards. {reset_aws_database.WAY_BACK}")

    @staticmethod
    def warn_backup():
        """Once the deletion has started, waiting would only prolong the outage."""
        print(f"Warning: The site is offline during the daily backup window, {WINDOW_TEXT}. The run continues, because waiting would "
              "prolong the outage. A daily backup can fail while the databases change. The reset starts its own base backups.", flush=True)

    # Steps

    def connect(self):
        """Every session writes the kubeconfig, which the certificate guard reads."""

    def preflight(self):
        """Check everything that would otherwise stop the reset after the deletion, and write the next descriptor."""
        site = read_object(self.p.site.read_bytes())
        require(site["recovery_policy"]["mode"] == "bounded", "The command resets an environment with bounded recovery. "
                "Reset a disposable one with reset_aws_database.py --no-backups.")
        require(recover_aws_environment.yaml is not None, "The Python environment has no PyYAML, which the verification needs.")
        configuration = self.head()
        candidate = (self.p.site.parent / site["candidate"]).read_bytes()

        def described(version, leaf):
            data = next_descriptor(site, configuration=configuration, candidate_sha256=sha(candidate),
                                   generation=self.p.state["archive_generation"], version=version, leaf=leaf)
            reset_aws_database.replace_record(self.p.next, data)
            self.open(setup.Environment(self.p.next))

        known = tuple(site["certificate"].get(key) or "0" * size for key, size in (("current_version", 32), ("leaf_sha256", 64)))
        described(*known)
        applied = self.values["archive_generation"]
        require(applied == site["site"]["archive_generation"], "The applied infrastructure names another archive generation than the "
                "descriptor. Complete or abandon the earlier reset first.")
        version = self.s.certificate_state()["current"]
        require(version, "The certificate store holds no certificate, so a new one would be requested.")
        current = (version, self.s.verified_leaf(version))
        if current != known:
            described(*current)
        renewal = self.certificate()
        self.source()
        observer.custody(self.s, "candidate-staging", "prepare")
        self.credentials()
        self.applications()
        self.workloads()
        self.require_no_backup_due()
        infrastructure = self.p.directory / "preflight-aws"
        try:
            require_infrastructure_change(self.plan("aws", self.e.variables("aws") | {"archive_generation": applied}, infrastructure)[1])
            self.closing_plan(self.p.directory / "preflight-aws-cluster", applied)
        except Stop as error:
            raise Stop(f"{error}\nNothing was changed. Apply other changes of the configuration on their own before the reset. "
                       f"The variables of the applied state are in {infrastructure / 'site.tfvars.json'}.") from None
        finally:
            for plan in self.p.directory.glob("preflight-*/saved.tfplan"):
                plan.unlink()
        self.reset(capture=True)
        requests = self.get("certificaterequests.cert-manager.io", "--namespace", "trove")["items"]
        self.p.state["certificate_requests"] = [item["metadata"]["uid"] for item in site_requests(requests)]
        self.p.state["descriptor_sha256"] = sha(self.p.site.read_bytes())
        self.p.save()
        cost = self.e.data["cost"]
        (self.p.directory / "start.txt").write_text(f"""Reset of {self.e.account} / {self.e.name} / {self.e.region} / {self.e.data['hostname']}
Candidate: {self.e.revision} from the publication {read_object(candidate)['tag']}
Configuration and tools: {configuration}
Archive generation: {applied} -> {self.p.state['archive_generation']}
Certificate: version {version} stays registered and is not requested again; its renewal is due {renewal:%Y-%m-%d}
First change: the archive generation in the infrastructure outputs. The site stays online until the deletion.
Later approvals: the deletion of the Trove database, and public access
Estimate: USD {cost['daily_usd']}/day, {cost['monthly_usd']}/month, unchanged by the reset
""")

    def certificate(self):
        """The registered certificate serves, and a Certificate that is created again finds it valid and requests none."""
        self.s.certificate_registration(self.kubeconfig, ready=True)
        self.s.verify_certificate(self.kubeconfig)
        # Compares the Secret that cert-manager adopts and the serving Secret with the stored pair, as the issuance stage does.
        self.s.certificate_bootstrap("certificate-registration", self.kubeconfig)
        status = self.get("certificates.cert-manager.io", CERTIFICATE, "--namespace", "trove").get("status", {})
        require(any(item["type"] == "Ready" and item["status"] == "True" for item in status.get("conditions", [])) and
                status.get("renewalTime"), f"The Certificate {CERTIFICATE} is not ready.")
        renewal = datetime.fromisoformat(status["renewalTime"])
        require(renewal > now() + RENEWAL_MARGIN, f"cert-manager renews the certificate at {status['renewalTime']}. Reset after the "
                "renewal, because a Certificate that the reset creates again would request one.")
        self.p.state["renewal"] = renewal.isoformat()
        self.p.save()
        return renewal

    def credentials(self):
        credentials = self.s.credential_versions((*setup.write_aws_secrets.NAMES, *self.s.external_names()))
        require(all(item["current"] for item in credentials.values()), "A required credential has no current version.")
        require(self.e.external_kinds() == self.e.configured_external, "Name a credential source for every configured provider.")
        # Reads every Keychain source, so that no dialog can stop the run later.
        require(not self.e.configured_external or self.c.external_credentials(apply=False),
                "Run the external-credentials stage of setup_aws_environment.py first.")

    def workloads(self):
        """The closed site and the later stages accept what runs next to the site."""
        objects = {kind: {item["metadata"]["name"]: item for item in self.get(plural, "--namespace", "trove")["items"]}
                   for plural, kind in observer.CLOSABLE.items()}
        observer.require_closable(self.get("applications", "--namespace", "argocd")["items"], objects)
        try:
            # The schedule keeps a failed run, and the internal stage would refuse it.
            observer.finished_publications(objects["Job"], objects["Pod"])
        except setup.Publishing:
            # It ends by itself. The check after the site closes waits longer than a run can take.
            pass

    def require_unchanged_facts(self):
        """Repeat before the deletion what the preflight found, because the approvals can take any time."""
        # An earlier run can have taken the site offline without deleting anything.
        # A restarted reset comes after a deletion, so its site is offline.
        offline = ((self.s.live_root(self.kubeconfig)["spec"].get("syncPolicy") or {}).get("automated") is None or
                   "restarted_from" in self.p.state)
        self.certificate()
        self.credentials()
        if not offline:
            self.applications()
        self.workloads()
        self.require_no_backup_due()
        with tempfile.TemporaryDirectory(dir=self.p.directory) as directory:
            # The verifier would refuse this plan, because the infrastructure names the new generation already and the
            # site still synchronizes. The plan is only read. The step `closed` makes its own verified plan.
            self.closing_plan(Path(directory), self.p.state["archive_generation"], verified=False)

    def source(self):
        """The tools call the server's commands and read its schema, so both come from the same sources."""
        paths = ("TroveServer", "TroveInfrastructure", ":(exclude)TroveInfrastructure/tools", ":(exclude)TroveInfrastructure/*.md")
        changed = self.c.run("git", "diff", "--name-only", self.e.revision, "HEAD", "--", *paths).decode().split()
        require(not changed, "The checkout and the candidate differ outside the tools. Use the checkout of the candidate: " +
                ", ".join(changed[:10]))

    def applications(self):
        """The site is synchronized, healthy and synchronizes by itself."""
        apps = {app["metadata"]["name"]: app for app in self.get("applications", "--namespace", "argocd")["items"]}
        for name in reset_aws_database.APPLICATIONS:
            policy = (apps.get(name, {}).get("spec", {}).get("syncPolicy") or {}).get("automated")
            require(policy is not None and policy.get("enabled") is not False, f"Automated sync of {name} is off.")
        # The plan shows an empty policy, which turns sync on without pruning, like a removed one. The live object does not.
        policy = {key: value for key, value in apps["root-aws"]["spec"]["syncPolicy"]["automated"].items() if key != "enabled"}
        require(policy == reset_aws_database.ROOT_AUTOMATED, "The automated sync of root-aws has other settings than the committed "
                f"{json.dumps(reset_aws_database.ROOT_AUTOMATED)}: {json.dumps(policy)}. Correct it first.")
        running = [name for name, app in apps.items() if app.get("operation")]
        require(not running, "Wait for the running sync of " + ", ".join(sorted(running)))
        failed = setup.given_up_syncs(apps)
        require(not failed, "Correct the failed sync of " + ", ".join(sorted(failed)))
        for name in reset_aws_database.APPLICATIONS:
            sync, health = (apps[name].get("status", {}).get(key, {}).get("status") for key in ("sync", "health"))
            require((sync, health) == ("Synced", "Healthy"), f"The Application {name} is {sync} and {health}. Correct it first.")

    def infrastructure(self):
        if self.values["archive_generation"] == self.p.state["archive_generation"]:
            return
        plan, document = self.plan("aws", self.e.variables("aws"), self.record("infrastructure"))
        require_infrastructure_change(document)
        self.apply("aws", plan)

    def record(self, name):
        return Path(tempfile.mkdtemp(prefix=f"{name}-", dir=self.p.directory))

    def inventory(self):
        """Record what the deletion covers for its approval."""
        record, listing = self.p.directory / "reset.json", self.p.directory / "inventory.txt"
        with tempfile.TemporaryDirectory(dir=self.p.directory) as directory:
            fresh = Path(directory) / "reset.json"
            text = self.reset("--record", fresh, capture=True).decode()
            # The last two lines name the temporary record and the tool's own next command.
            listing.write_text("".join(line for line in text.splitlines(keepends=True) if not line.startswith(("Wrote ", "Nothing was "))))
            os.replace(fresh, record)

    def deletion(self):
        record = self.p.directory / "reset.json"
        reviewed = read_object(record.read_bytes())
        if not reviewed.get("deleted"):
            databases = {item["metadata"]["name"]: item for item in self.get("clusters.postgresql.cnpg.io", "--namespace", "trove")["items"]}
            started = reset_aws_database.deletion_started(reviewed, databases.get("trove-db"))
            if not started:
                # Nothing is deleted yet. The approval covers exactly the reviewed inventory.
                self.require_unchanged_facts()
                self.inventory()
            elif backup_window(now(), now()):
                self.warn_backup()
            require(self.p.deletion() == self.p.state["approvals"]["deletion"], "What the deletion covers has changed since its approval. " + (
                "Review the inventory record." if started else "Nothing was deleted. Review the new inventory."))
            self.reset("--inventory", record, "--yes")
        self.p.describe(database_evidence=self.p.reference(record))

    def closed(self):
        self.s.candidate_matches(self.s.live_root(self.kubeconfig))
        plan, document, changed = self.closing_plan(self.record("closed"), self.p.state["archive_generation"])
        if changed:
            self.e.begin_cluster_apply(document)
            self.apply("aws-cluster", plan, close_public_access=True)
        else:
            self.s.restart_given_up_syncs(self.kubeconfig)
        # The next stage needs the candidate synchronized in the closed site.
        self.s.checked_runtime("candidate-staging", self.kubeconfig, phase="verify", first_use_job_uid=None)
        # The schedule is suspended now. Only a later run shows that the publisher works again.
        self.p.state["earlier_publications"] = [job["metadata"]["uid"] for job in self.publications()]
        self.p.save()

    def finish(self):
        # The tool compares this root again before each change.
        root = self.s.live_root(self.kubeconfig)
        require(self.s.require_applied_root(root), "The root Application does not select the candidate.")
        self.reset("--inventory", self.p.directory / "reset.json", "--yes", "--root-sha256", reset_aws_database.root_sha256(root))

    def reconcile(self):
        self.recover("reconcile")

    def verify(self):
        self.recover("verify")

    def activation(self):
        """Confirm the publisher's first run and write the activation record from the verified values."""
        certificate = self.e.certificate
        registration = self.s.certificate_registration(self.kubeconfig, ready=True)
        self.confirm_publication(certificate["current_version"])
        authority = self.p.directory / "records/data-authority.json"
        path = self.p.directory / "activation.json"
        reset_aws_database.replace_record(path, {
            "schema_version": 1, **{key: self.e.data[key] for key in ("account", "environment", "region", "hostname")},
            "authorization": "activate-consumers", "archive_generation": self.p.state["archive_generation"],
            "candidate_sha256": self.e.data["candidate_sha256"], "custody_evidence_sha256": self.e.data["custody_evidence"]["sha256"],
            "certificate": setup.activation_certificate(certificate, registration),
            "data_authority": {"mode": read_object(authority.read_bytes())["mode"], "proof": self.p.reference(authority)}})
        self.p.describe(activation_evidence=self.p.reference(path))

    def publications(self):
        """The runs of the certificate publisher's schedule."""
        schedule = self.get("cronjob", PUBLISHER, "--namespace", "trove")["metadata"]["uid"]
        return [job for job in self.get("jobs", "--namespace", "trove")["items"] if observer.owner(job, "CronJob", PUBLISHER, schedule)]

    def confirm_publication(self, version):
        deadline = time.monotonic() + PUBLICATION_LIMIT
        while True:
            jobs = {job["metadata"]["name"]: job for job in self.publications()
                    if job["metadata"]["uid"] not in self.p.state["earlier_publications"] and
                    job["spec"]["template"]["spec"]["containers"][0]["image"] == observer.image(self.e)}
            failed = [name for name, job in jobs.items() if job.get("status", {}).get("failed")]
            require(not failed, f"The certificate publisher failed: {', '.join(failed)}. Inspect and remove the Job first.")
            # An earlier run can have confirmed the version before a renewal.
            finished = [name for name, job in jobs.items() if job.get("status", {}).get("succeeded")]
            for name in sorted(finished, key=lambda name: jobs[name]["metadata"]["creationTimestamp"])[-1:]:
                require(f"Confirmed TLS version {version}" in self.kubectl("logs", "--namespace", "trove", f"job/{name}").decode().splitlines(),
                        f"The certificate publisher Job {name} did not confirm the registered version {version}.")
                print(f"The certificate publisher confirmed the registered version {version}.")
                return
            require(time.monotonic() < deadline, "The certificate publisher has not completed a run in time.")
            time.sleep(15)


def site_requests(items):
    """The certificate requests of the site's Certificate."""
    return [item for item in items if any(owner["kind"] == "Certificate" and owner["name"] == CERTIFICATE
                                          for owner in item["metadata"].get("ownerReferences", [])) or
            item["metadata"].get("annotations", {}).get("cert-manager.io/certificate-name") == CERTIFICATE]


# How kubectl reports a kubeconfig that is missing or unreadable, or that names an endpoint or CA the cluster no longer has.
OUTDATED = re.compile(rb"^(?:error: (?:stat |error loading config file |no configuration has been provided)|"
                      rb"The connection to the server .* was refused|"
                      rb"Unable to connect to the server: .*(?:no such host|x509: |connection refused))", re.MULTILINE)


class Reset:
    """Run the steps in order, each once, with the approvals between them."""

    def __init__(self, site, approval=None, restart=False):
        self.p, self.given, self.restarting = Procedure(site), approval, restart

    # Commands. Each starts its own provisioning session.

    def call(self, *command, session=True):
        """Run a command and raise what it reported on standard error. Its output is shown as it appears."""
        command = ([str(setup.OPERATOR)] if session else []) + [str(item) for item in command]
        result = subprocess.run(command, stderr=subprocess.PIPE, text=True, env=dict(
            os.environ, TROVE_ENVIRONMENT=self.p.environment, PYTHONUNBUFFERED="1"))
        require(result.returncode == 0, setup.without_traceback(result.stderr) or f"A command ended with status {result.returncode}.")
        print(result.stderr, end="", file=sys.stderr)

    def step(self, name):
        self.call(sys.executable, "-B", SCRIPT, self.p.site, "reset", "--operator-session", name)
        # The preflight records what the certificate guard and the approval of the start compare.
        self.p.state = read_object((self.p.directory / "procedure.json").read_bytes())

    def setup(self, *arguments):
        self.call(sys.executable, "-B", setup.TOOLS / "setup_aws_environment.py", self.p.site, *arguments, session=False)

    def site_check(self):
        environment = setup.Environment(self.p.site)
        self.call(sys.executable, "-B", setup.TOOLS / "deploy_candidate.py", "verify", "--revision", environment.revision,
                  "--hostname", environment.data["hostname"], session=False)

    def certificates(self, kind):
        """The objects of cert-manager in the site's namespace."""
        for renewed in (False, True):
            result = self.read("get", f"{kind}.cert-manager.io", "--namespace", "trove", "--output", "json")
            if result.returncode == 0:
                return read_object(result.stdout)["items"]
            if renewed or not OUTDATED.search(result.stderr):
                raise Stop(f"The {kind} of cert-manager cannot be read. {setup.cluster_reason(result.stderr)}".strip())
            self.step("connect")

    def read(self, *arguments):
        """Read with kubectl in one provisioning session, which also holds the repetitions."""
        command = ["kubectl", "--kubeconfig", str(self.p.work / "kubeconfig.json"), f"--request-timeout={setup.REQUEST_TIMEOUT}s", *arguments]
        return subprocess.run([str(setup.OPERATOR), sys.executable, "-B", str(setup.TOOLS / "repeated_reads.py"), *command],
                              capture_output=True, env=dict(os.environ, TROVE_ENVIRONMENT=self.p.environment))

    # Approvals

    def next_command(self, *arguments):
        return shlex.join([sys.executable, str(SCRIPT), str(self.p.site), "reset", *arguments])

    def approve(self, name, review, digest):
        """Continue once someone has approved the hash of this review."""
        if self.p.state["approvals"].get(name) == digest:
            return
        given, self.given = self.given, None
        if given is None:
            print(f"\nApproval of {name}. Review {review}\n{review.read_text() if name != 'public' else ''}Approval SHA-256: {digest}", flush=True)
            if not sys.stdin.isatty():
                raise ApprovalNeeded(f"After approval continue with\n  {self.next_command('--approve', digest)}")
            given = input("Type the exact approval SHA-256 to proceed: ").strip()
        require(given == digest, f"The approval does not match {name}. Repeat the command without --approve to review it.")
        self.p.state["approvals"][name] = digest
        self.p.save()

    # Order

    def restart(self):
        """After the deletion, a trove-db that replaced the new one cannot archive into the generation. Another one starts."""
        state = self.p.state
        require(state is not None and "deletion" in state["completed"] and "public" not in state["completed"],
                "Only a reset whose deletion completed and whose public access was not applied can restart.")
        if "restart_generation" not in state:
            state["restart_generation"] = str(uuid.uuid4())
            self.p.save()
        generation, review = state["restart_generation"], self.p.directory / "restart.txt"
        review.write_text(f"""Restart of the reset under the archive generation {state['archive_generation']} with the new generation {generation}
The Trove database of the inventory is deleted. The records of the earlier generation stay in {self.p.directory}, its archives in the backup bucket.
The command applies the new generation to the infrastructure, takes a new inventory and asks for the approval of its deletion:
the Trove database that exists then, its volumes and the platform credentials that it created. It then continues as a reset does.
""")
        self.approve("restart", review, sha(review.read_bytes()))
        self.p.restart(generation)

    def run(self):
        if self.restarting or (self.p.state or {}).get("restart_generation"):
            self.restart()
        if self.p.state is None or not self.p.state["approvals"]:
            if self.given is None or self.p.state is None or not (self.p.directory / "start.txt").exists():
                require(self.given is None, "No review waits for an approval. Run the command without --approve.")
                self.p.begin()
                print("== preflight", flush=True)
                self.step("preflight")
            require(sha(self.p.site.read_bytes()) == self.p.state["descriptor_sha256"],
                    "The descriptor changed after the preflight. Repeat the command without --approve.")
            review = self.p.directory / "start.txt"
            self.approve("start", review, sha(review.read_bytes() + self.p.next.read_bytes()))
        if self.p.next.exists():
            shutil.copyfile(self.p.site, self.p.directory / "previous-site.json")
            os.replace(self.p.next, self.p.site)
        self.p.renewed()
        self.guard()
        for name in STEPS:
            if name in self.p.state["completed"]:
                continue
            if name == "deletion":
                self.approve(name, self.p.directory / "inventory.txt", self.p.deletion())
            print(f"== {name}", flush=True)
            try:
                if name in STAGES:
                    self.stage(name)
                elif name == "site":
                    self.site_check()
                elif name in ("finish", "verify"):
                    # The sync that `finish` starts can create the Certificate. Before `verify` it starts another base backup
                    # when one has failed, and none otherwise. Each waits in a session of its own.
                    self.require_no_renewal(name)
                    self.step("finish")
                    if name == "verify":
                        self.step(name)
                else:
                    self.step(name)
            except Stop as error:
                try:
                    self.guard()
                except Stop as found:
                    raise Stop(f"{error}\n{found}") from None
                raise
            self.guard()
            self.p.state["completed"].append(name)
            self.p.save()
        self.p.state["finished"] = f"{now():%Y-%m-%dT%H:%M:%SZ}"
        self.p.save()
        print(f"The reset is complete. Its records are in {self.p.directory}.")

    def guard(self):
        """The site keeps its certificate. A request would count against the issuer's rate limit and replace it."""
        new = [item["metadata"]["name"] for item in site_requests(self.certificates("certificaterequests"))
               if item["metadata"]["uid"] not in self.p.state["certificate_requests"]]
        require(not new, f"cert-manager requested a certificate for the site: {', '.join(new)}. The reset must not request one and "
                "continues only when the request no longer exists. Inspect it with kubectl describe certificaterequest "
                f"{new[0] if new else ''} --namespace trove before anything else.")

    def require_no_renewal(self, name):
        """A Certificate that is created again past its renewal time requests a certificate at once."""
        renewal = datetime.fromisoformat(self.p.state["renewal"])
        if renewal > now() + RENEWAL_REST:
            return
        # An existing Certificate that was renewed meanwhile is not created again and names its own time.
        live = [item.get("status", {}).get("renewalTime") for item in self.certificates("certificates") if item["metadata"]["name"] == CERTIFICATE]
        require(live and live[0] and datetime.fromisoformat(live[0]) > now() + RENEWAL_REST,
                f"The renewal of the certificate is due at {renewal:%Y-%m-%d %H:%M} UTC, so the step {name} would request a new "
                "certificate. Nothing was applied. AWS.md, Renewal During a Reset, describes how to continue.")

    @staticmethod
    def prepared(record):
        """Whether the plan of a stage is complete. An unreadable one was never approved."""
        try:
            return bool(read_object((record / "approval.json").read_bytes()))
        except (OSError, ValueError, Stop):
            return False

    def stage(self, name):
        """Plan and apply one setup stage. The approval of a stage also finishes its interrupted or unsettled apply."""
        record = self.p.state["records"].get(name)
        record = Path(record) if record else None
        if record and (record / "apply-completed").exists():
            return
        self.require_no_renewal(name)
        if record and (record / "apply-started").exists():
            try:
                self.setup("apply", STAGES[name], "--record", record, "--approve", sha((record / "approval.json").read_bytes()))
                return
            except Stop as error:
                if "plan again" not in str(error):
                    raise
            record = None
        # Without a person's review a prepared plan has no value, so an interrupted stage is planned again.
        if name != "public" or record is None or not self.prepared(record):
            record = self.p.work / f"{STAGES[name]}-{uuid.uuid4().hex}"
            self.p.state["records"][name] = str(record)
            self.p.save()
            self.setup("plan", STAGES[name], "--record", record)
        manifest = (record / "approval.json").read_bytes()
        metadata = read_object(manifest)
        require_cluster_change(setup.Environment(self.p.site), name, metadata["changes"], metadata["site_values"], metadata["root_changes"])
        if name == "public":
            self.approve(name, record / "review.txt", sha(manifest))
        # A plan and an approval can take any time.
        self.require_no_renewal(name)
        try:
            self.setup("apply", STAGES[name], "--record", record, "--approve", sha(manifest))
        except Stop:
            if not (record / "apply-started").exists():
                # The plan is outdated. The next run plans the stage again.
                del self.p.state["records"][name]
                self.p.save()
            raise


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], allow_abbrev=False)
    parser.add_argument("site", type=Path, help="the descriptor of the environment, site.json")
    parser.add_argument("procedure", choices=("reset",))
    parser.add_argument("--approve", metavar="SHA256", help="the approved hash that the last run printed")
    parser.add_argument("--restart", action="store_true", help="continue the reset under another archive generation")
    parser.add_argument("--operator-session", choices=("preflight", "connect", *STEPS), help=argparse.SUPPRESS)
    arguments = parser.parse_args(argv)
    os.umask(0o077)
    if arguments.operator_session:
        Session(Procedure(arguments.site)).run(arguments.operator_session)
        return 0
    reset = Reset(arguments.site, arguments.approve, arguments.restart)
    setup.private_directory(reset.p.work)
    with setup.lock_file(reset.p.work / "procedure.lock"):
        try:
            # Read again under the lock.
            reset = Reset(arguments.site, arguments.approve, arguments.restart)
            reset.run()
        except ApprovalNeeded as needed:
            print(needed)
            return AWAITING_APPROVAL
        except (Stop, OSError, ValueError, KeyError, TypeError, KeyboardInterrupt) as error:
            reason = error if isinstance(error, Stop) else "Interrupted." if isinstance(error, KeyboardInterrupt) else setup.INVALID
            raise Stop(f"{reason}\nThe reset stopped. After correcting the cause, continue with\n  {reset.next_command()}") from None
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Stop as error:
        sys.exit(str(error))
    except KeyboardInterrupt:
        sys.exit("Interrupted.")
    except (OSError, ValueError, KeyError, TypeError, argparse.ArgumentTypeError):
        sys.exit(setup.INVALID)
