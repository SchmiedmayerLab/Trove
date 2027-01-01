#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Plan and apply individual stages of an AWS environment using the provisioning role."""

import argparse
from contextlib import contextmanager, nullcontext, redirect_stdout
import base64
import fcntl
import hashlib
import ipaddress
import io
import json
import math
import os
import pwd
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from urllib.parse import urlsplit
import uuid

import certificate_publisher_identity as publisher
import deploy_function
import repeated_reads
import set_aws_revision
import archive_generation
import write_aws_secrets

TOOLS = Path(__file__).resolve().parent
INFRA = TOOLS.parent
REPO = INFRA.parent
OPERATOR = INFRA / "aws/account/aws-operator.sh"
RUNTIME_CHECK = TOOLS / "check_aws_environment_runtime.py"
# Seconds that the check after an apply waits for the cluster to settle, and between two observations. The longest sync of
# the root on the development environment took 873 s, the first one with all operators; later ones took up to 110 s, and
# Keycloak 121 s to become ready. The limit leaves time for a retried sync, and one stage stays within the one-hour role
# session that each plan and apply obtains.
SETTLE_LIMIT = 1200
SETTLE_INTERVAL = 15
# Seconds for one observation and for one Kubernetes request, so that a lost connection cannot hold the wait. The public
# site takes about 75 commands and 32 registry requests, and a command took up to 2 s against the development environment.
OBSERVATION_LIMIT = 420
REQUEST_TIMEOUT = 30
# A publisher Job takes until its deadline only after a renewal. A running base backup has the same time to end.
PUBLISHER_LIMIT = publisher.JOB_DEADLINE + 60
# Seconds that the controllers have to stop before the registration of the certificate, and to run again after it.
PAUSE_LIMIT = 300
RUNTIME_PLAN = TOOLS / "verify_aws_runtime_plan.py"
GLOBAL_ROOT = Path(pwd.getpwuid(os.getuid()).pw_dir) / ".trove-operator"
LAMBDA_ARCHIVE = ".terraform/deploy-function.zip"
GITHUB_STAGES = ("github", "github-initial-setup")
CLOSED_STAGES = ("cluster-closed", "candidate-staging", "certificate-registration", "certificate-issuance",
                 "certificate-first-use", "certificate-ready")
# The same approval finishes an interrupted apply of these stages.
RESUMABLE = ("certificate-registration", "certificate-issuance", "cluster")
CLUSTER_STAGES = ("argocd", *CLOSED_STAGES, "cluster", "deployment")
CERTIFICATE_BOOTSTRAP_STAGES = ("certificate-registration", "certificate-ready")
CERTIFICATE_VERSION = r"[a-zA-Z0-9-]{32,64}"
UID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
STAGES = ("infrastructure", "refresh", "credentials", "external-credentials", *CLUSTER_STAGES, *GITHUB_STAGES)
ROOTS = {"infrastructure": "aws", "refresh": "aws", "argocd": "aws-cluster", "cluster-closed": "aws-cluster",
         "certificate-issuance": "aws-cluster", "cluster": "aws-cluster"}
STATE_KEYS = {"aws": "aws/terraform.tfstate", "aws-cluster": "aws-cluster/terraform.tfstate"}
SITE_FIELDS = {
    "overlay", "staging_certificate", "identity_provider", "team_invitation_domains", "initial_teams",
    "inference_provider", "directory", "archive_generation", "recovery_bootstrap",
}
EXTERNAL_KINDS = {"identity": "identity_provider", "inference": "inference_provider", "directory": "directory"}
PROVIDERS = {
    "identity_provider": (
        "identity-provider-credentials",
        {"alias", "display_name", "issuer", "authorization_url", "token_url", "jwks_url", "user_info_url",
         "client_id", "scopes", "identity_claim", "administrators"},
    ),
    "inference_provider": (
        "inference-provider-key",
        {"base_url", "model", "data_handling_policy", "generation", "daily_input_tokens", "daily_output_tokens",
         "egress_cidrs"},
    ),
    "directory": (
        "directory-credentials",
        {"url", "bind_dn", "search_base", "identity_attribute", "name_attribute", "email_attribute",
         "object_class", "result_fields"},
    ),
}


# Marks the reason of one of our own tools among the lines of its standard error.
REFUSED = "Refused: "
# The same for the plan verifier, verify_aws_runtime_plan.py.
PLAN_REJECTED = "AWS infrastructure plan rejected: "
# The fixed texts of set_aws_revision.py, without the output of kubectl that it repeats. That file is also part of the
# deployment function, so a change for a marker would change the infrastructure.
REVISION_REFUSED = re.compile(r"Failed: (?:kubectl \w+ failed|could not terminate .*|No sync of .*|Automated sync of root-aws is held off "
                              r"by a restore until it opens; no revision is deployed and no sync is started\.)|Not every child received .*")
# How the output of kubectl or the operator wrapper starts, and what is shown for it.
CLUSTER_FAILURES = (
    ("error: You must be logged in to the server", "The API server answered Unauthorized."),
    ("Error from server", "The API server answered with an error."),
    ("(?:Unable to connect to the server|error): .*(?:[Tt]imeout|deadline exceeded)|kubectl [a-z]+ did not answer", "The API server did not answer in time."),
    ("Unable to connect to the server|The connection to the server", "The API server cannot be reached."),
    ("The provisioning role could not be assumed", "The provisioning role could not be assumed."),
    ("The Keychain holds no ", "The Keychain holds no operator key."),
)
TRACEBACK = "Traceback (most recent call last)"
INVALID = "Invalid configuration, evidence or operator command result."


class Stop(RuntimeError):
    code = 1


class Settling(Stop):
    """A state that can still become the required one. Only this refusal is observed again after an apply."""
    code = 75


class Conflict(Settling):
    """The API server refused a change, because the object changed after it was read."""


class Running(Settling):
    """A job that ends by itself runs. This refusal is also observed again before an apply."""
    code = 76


class Publishing(Running):
    """The scheduled certificate publisher runs."""


class CommandFailed(Stop):
    """The diagnostic may include configuration or secret material. Only what refusals() returns may be shown."""

    def __init__(self, message, returncode, diagnostic):
        super().__init__(message)
        self.returncode, self.diagnostic = returncode, diagnostic


def require(condition, message):
    if not condition:
        raise Stop(message)


def refusals(diagnostic):
    """The reasons that one of our own tools marked. Everything else, such as a traceback, can contain values."""
    lines = (diagnostic or b"").decode(errors="replace").splitlines()
    if any(TRACEBACK in line for line in lines):
        return []
    marked = [line.removeprefix(REFUSED) for line in lines if line.startswith((REFUSED, PLAN_REJECTED))]
    return marked + [found[0] for line in lines if (found := REVISION_REFUSED.match(line))]


def cluster_reason(diagnostic):
    """Why kubectl or the operator wrapper failed, without their text, which can repeat configuration and what was sent."""
    text = (diagnostic or b"").decode(errors="replace")
    if status := re.search(r"^Error from server \(([A-Za-z]+)\)", text, re.MULTILINE):
        return f"The API server answered {status[1]}."
    return next((reason for pattern, reason in CLUSTER_FAILURES if re.search(f"^(?:{pattern})", text, re.MULTILINE)), "")


def without_traceback(diagnostic):
    """What a tool reported before an unexpected error. The traceback and everything after it can contain values."""
    lines = diagnostic.splitlines()
    return "\n".join(lines[:next((number for number, line in enumerate(lines) if TRACEBACK in line), None)]).strip()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(value):
    return (json.dumps(value, indent=2, sort_keys=True, allow_nan=False) + "\n").encode()


def read_object(data):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "Duplicate JSON field.")
            result[key] = value
        return result

    value = json.loads(data, object_pairs_hook=unique)
    require(isinstance(value, dict), "Expected a JSON object.")
    return value


def fields(value, required, optional=()):
    require(isinstance(value, dict) and required <= value.keys() and value.keys() <= required | set(optional),
            "Missing or unexpected configuration fields.")


def matches(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def text_value(value):
    return isinstance(value, str) and bool(value.strip()) and "\0" not in value


def text_list(value):
    return isinstance(value, list) and all(text_value(item) for item in value)


def provider_url(value, schemes):
    require(text_value(value) and not any(character.isspace() for character in value), "Invalid provider URL.")
    url = urlsplit(value)
    require(url.scheme in schemes and url.hostname and url.username is None and url.password is None and
            url.query == url.fragment == "" and "@" not in url.netloc and "%" not in url.netloc and
            not any(character in value for character in ("\\", '"')) and all(32 <= ord(character) < 127 for character in value),
            "Provider URLs must omit credentials, query strings and fragments.")
    try:
        port = url.port
    except ValueError:
        raise Stop("Invalid provider URL port.") from None
    try:
        ipaddress.ip_address(url.hostname)
    except ValueError:
        require(matches(url.hostname, r"(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
                        r"(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*"), "Invalid provider URL host.")
    require(port is None or 1 <= port <= 65535, "Invalid provider URL port.")


def domain(value):
    return matches(value, r"(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")


def validate_resume_intent(stage, intent):
    if intent is None:
        return
    pattern = r"(?:empty|retained):[0-9a-f]{64}|legacy:" + UID + r":[0-9a-f]{64}"
    if stage == "certificate-ready":
        pattern = r"ready:[0-9a-f]{64}"
    require(stage in CERTIFICATE_BOOTSTRAP_STAGES and matches(intent, pattern),
            "Resume requires the exact pending bootstrap intent for this stage.")


def outside(path):
    path = path.resolve()
    require(not path.is_relative_to(REPO), "Keep environment files and evidence outside the repository.")
    return path


def exclusive_file(path, data):
    """Create the file with its complete content or not at all."""
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}")
    try:
        with temporary.open("xb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.link(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def replace_file(path, data):
    """Replace the file with complete content or leave it as it is."""
    temporary = path.with_name(f"{path.name}.{uuid.uuid4().hex}")
    exclusive_file(temporary, data)
    os.replace(temporary, path)


@contextmanager
def lock_file(path):
    with path.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Stop("Another operator operation holds the environment or checkout lock.") from None
        yield


def private_directory(path):
    require(not path.is_symlink(), "The operator directory cannot be a symbolic link.")
    path.mkdir(mode=0o700, parents=False, exist_ok=True)
    require(path.is_dir() and path.stat().st_uid == os.getuid() and path.stat().st_mode & 0o077 == 0,
            "The operator directory must be private to its owner.")
    return path


def settled_history(versions):
    """Require that the certificate store has at most one current and one previous version and no outstanding publication."""
    labels = [label for stages in versions.values() for label in stages]
    require(len(set(labels)) == len(labels) and set(labels) <= {"AWSCURRENT", "AWSPREVIOUS"} and
            all(matches(version, CERTIFICATE_VERSION) and len(stages) <= 1 for version, stages in versions.items()),
            "Reconcile ambiguous certificate history or an outstanding publication.")


def activation_certificate(certificate, registration):
    """What an activation record pins: the certificate of the descriptor and the targets of the live registration."""
    return {"arn": certificate["store_arn"], "generation": certificate["generation"],
            "version": certificate["current_version"], "leaf_sha256": certificate["leaf_sha256"],
            "cluster_uid": registration["tags"]["ClusterUID"], "serving_secret_uid": registration["tags"]["ServingSecretUID"]}


class Environment:
    def __init__(self, descriptor):
        self.path = outside(descriptor)
        self.descriptor_bytes = self.path.read_bytes()
        self.data = read_object(self.descriptor_bytes)
        fields(self.data, {"schema_version", "account", "environment", "region", "hosted_zone_id", "dns_zone",
                           "hostname", "github_repository", "api_access", "api_allowed_cidrs", "configuration_revision",
                           "credential_mode",
                           "candidate", "candidate_sha256", "cost", "site", "external_credentials", "runtime_lifecycle", "certificate",
                           "custody_evidence", "recovery_policy"}, {"github_protection", "oidc_discovery", "activation_evidence", "database_evidence"})
        d = self.data
        require(type(d["schema_version"]) is int and d["schema_version"] == 1, "Unsupported descriptor version.")
        require(matches(d["account"], r"[0-9]{12}") and matches(d["environment"], r"[a-z][a-z0-9]{1,15}") and
                matches(d["region"], r"[a-z]{2}-[a-z]+-[0-9]+"), "Invalid account, environment or region.")
        require(matches(d["hosted_zone_id"], r"Z[A-Z0-9]+") and domain(d["dns_zone"]) and domain(d["hostname"]) and
                d["hostname"].endswith("." + d["dns_zone"]), "Invalid hosted zone or hostname.")
        require(matches(d["github_repository"], r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+"), "Invalid GitHub repository.")
        self.github_protection = d.get("github_protection")
        if self.github_protection is not None:
            protection = self.github_protection
            fields(protection, {"reviewers", "deployment_refs"})
            reviewers, refs = protection["reviewers"], protection["deployment_refs"]
            require(isinstance(reviewers, list) and reviewers and
                    all(matches(login, r"[A-Za-z0-9][A-Za-z0-9-]*") for login in reviewers) and
                    len({login.casefold() for login in reviewers}) == len(reviewers), "Invalid GitHub reviewers.")
            require(isinstance(refs, list) and refs and all(isinstance(ref, list) and len(ref) == 2 and
                    ref[0] in ("branch", "tag") and matches(ref[1], r"[A-Za-z0-9][^\s]*") for ref in refs) and
                    len({tuple(ref) for ref in refs}) == len(refs), "Invalid GitHub deployment refs.")
        require(d["credential_mode"] in ("initialize", "adopt"), "Select initial or retained credential custody.")
        lifecycle = d["runtime_lifecycle"]
        fields(lifecycle, {"runtime_enabled", "runtime_access_fenced"})
        require(lifecycle["runtime_enabled"] is True and type(lifecycle["runtime_access_fenced"]) is bool,
                "Setup needs an explicit enabled runtime lifecycle and access fence setting.")
        policy = d["recovery_policy"]
        fields(policy, {"mode", "window_days"})
        require((policy["mode"] == "bounded" and type(policy["window_days"]) is int and policy["window_days"] > 0) or
                (policy["mode"] == "disposable" and d["environment"] == "dev" and policy["window_days"] is None),
                "Select bounded recovery days or explicitly disposable dev recovery.")
        require(d["api_access"] in ("development", "production") and isinstance(d["api_allowed_cidrs"], list),
                "Invalid API access setting.")
        for cidr in d["api_allowed_cidrs"]:
            require(isinstance(cidr, str), "API CIDRs must be text.")
            network = ipaddress.IPv4Network(cidr)
            require(network.prefixlen >= 8, "Public API CIDR must have a prefix of at least /8.")
        require(bool(d["api_allowed_cidrs"]) == (d["api_access"] == "development"),
                "Development needs CIDRs; private API access must have none.")
        require(d["environment"] == "dev" or d["api_access"] == "production",
                "Environments other than dev require a private Kubernetes API.")
        require(matches(d["configuration_revision"], r"[0-9a-f]{40}") and
                matches(d["candidate_sha256"], r"[0-9a-f]{64}"), "Expected reviewed commit and candidate SHA-256.")
        cost = d["cost"]
        fields(cost, {"daily_usd", "monthly_usd", "monthly_budget_usd", "basis"})
        for name in ("daily_usd", "monthly_usd", "monthly_budget_usd"):
            require(type(cost[name]) in (int, float) and math.isfinite(cost[name]) and cost[name] > 0,
                    "Cost estimate and budget must be positive USD amounts.")
        require(cost["monthly_usd"] <= cost["monthly_budget_usd"] and isinstance(cost["basis"], str) and
                cost["basis"].strip(), "Review cost assumptions and keep the estimate within budget.")
        self.evidence_files = {}
        self.add_evidence("custody", d["custody_evidence"])
        if d.get("activation_evidence"):
            self.add_evidence("activation", d["activation_evidence"])
        if d.get("database_evidence"):
            self.add_evidence("databases", d["database_evidence"])
        certificate = d["certificate"]
        fields(certificate, {"store_arn", "generation", "source", "trust_roots"},
               {"current_version", "leaf_sha256", "first_use_job", "first_use_job_uid", "server_platform_record",
                "server_runtime_manifest", "retained_authorization", "legacy_cluster_uid", "legacy_serving_secret_uid"})
        certificate_prefix = f"arn:aws:secretsmanager:{d['region']}:{d['account']}:secret:tls-certificate-"
        require(matches(certificate["store_arn"], re.escape(certificate_prefix) + r"[A-Za-z0-9]{6}") and
                matches(certificate["generation"], r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}") and
                certificate["generation"].lower() != "disabled" and certificate["source"] in ("first-use", "retained"),
                "Provide the exact trusted certificate store, generation and source.")
        version, leaf = certificate.get("current_version"), certificate.get("leaf_sha256")
        require((version is None and leaf is None or matches(version, r"[A-Za-z0-9-]{32,64}") and
                 matches(leaf, r"[0-9a-f]{64}")) and (certificate["source"] != "retained" or version is not None),
                "Retained or published certificate evidence requires its exact version and leaf fingerprint.")
        self.add_evidence("trust_roots", certificate["trust_roots"])
        for kind in ("server_platform_record", "server_runtime_manifest", "retained_authorization"):
            if certificate.get(kind):
                self.add_evidence(kind, certificate[kind])
        if certificate["source"] == "first-use":
            require(matches(certificate.get("first_use_job"), r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?") and
                    "retained_authorization" not in certificate, "First use requires an explicitly named Job.")
        else:
            require(not any(certificate.get(key) for key in ("first_use_job", "first_use_job_uid", "server_platform_record",
                                                             "server_runtime_manifest")),
                    "Retained certificate registration does not run a first-use Job.")
        if "legacy_cluster_uid" in certificate or "legacy_serving_secret_uid" in certificate:
            require(certificate["source"] == "retained" and
                    all(matches(certificate.get(key), UID) for key in ("legacy_cluster_uid", "legacy_serving_secret_uid")),
                    "Legacy migration requires independently pinned cluster and serving Secret UIDs and a retained certificate.")
        if certificate.get("first_use_job_uid"):
            require(matches(certificate["first_use_job_uid"], r"[0-9a-fA-F-]{36}"), "Invalid first-use Job UID.")
        self.certificate = certificate
        self.validate_authority_records()
        site = d["site"]
        fields(site, {"overlay", "staging_certificate", "identity_provider"}, SITE_FIELDS)
        try:
            archive_generation.validate(site.get("archive_generation"), policy)
        except ValueError as error:
            raise Stop(str(error)) from None
        bootstrap = site.get("recovery_bootstrap")
        if bootstrap is not None:
            fields(bootstrap, {"clusters"}, {"clusters", "source_archive_generation"})
            source, clusters = bootstrap.get("source_archive_generation"), bootstrap["clusters"]
            require(site.get("archive_generation") is not None and source != site["archive_generation"] and
                    (source is None or matches(source, archive_generation.GENERATION_PATTERN)) and
                    clusters in (["trove-db"], ["keycloak-db"], ["trove-db", "keycloak-db"]),
                    "A recovery bootstrap names trove-db, keycloak-db or both, and another archive generation than the site's.")
        require(site["overlay"] in ("aws", "aws-dev") and site["staging_certificate"] is False and
                d["environment"] != "tlsrehearsal", "Use the trusted issuer for setup; TLS rehearsal has a separate procedure.")
        require(d["environment"] == "dev" or site["identity_provider"] is not None, "Institutional SSO is required.")
        required_settings = {
            "identity_provider": PROVIDERS["identity_provider"][1],
            "inference_provider": {"base_url", "model", "data_handling_policy"},
            "directory": {"url", "bind_dn", "search_base"},
        }
        for provider, (_, allowed) in PROVIDERS.items():
            if site.get(provider) is not None:
                fields(site[provider], required_settings[provider], allowed)
                for key, value in site[provider].items():
                    if key in ("scopes", "administrators", "egress_cidrs", "result_fields"):
                        require(text_list(value), "Invalid provider list setting.")
                    elif key in ("generation", "daily_input_tokens", "daily_output_tokens"):
                        require(type(value) is int and value > 0, "Invalid provider numeric setting.")
                    else:
                        require(text_value(value), "Provider settings must be nonempty text.")
        identity = site["identity_provider"]
        if identity:
            require(matches(identity["alias"], r"[a-z][a-z0-9-]{0,39}"), "Invalid OIDC provider alias.")
            require(identity["administrators"] and "openid" in identity["scopes"] and "email" in identity["scopes"],
                    "Institutional SSO needs its required scopes and an initial administrator.")
            for key in ("issuer", "authorization_url", "token_url", "jwks_url", "user_info_url"):
                provider_url(identity[key], {"https"})
        if site.get("inference_provider"):
            provider_url(site["inference_provider"]["base_url"], {"https"})
        if site.get("directory"):
            provider_url(site["directory"]["url"], {"ldap", "ldaps"})
            require(urlsplit(site["directory"]["url"]).path in ("", "/"), "Directory URL must name only the host and port.")
        self.discovery_path = None
        if "oidc_discovery" in d:
            discovery = d["oidc_discovery"]
            fields(discovery, {"path", "sha256"})
            require(identity is not None and text_value(discovery["path"]) and matches(discovery["sha256"], r"[0-9a-f]{64}"),
                    "OIDC discovery evidence requires an identity provider, path and reviewed SHA-256.")
            self.discovery_path = outside(self.path.parent / discovery["path"])
            self.discovery_bytes = self.discovery_path.read_bytes()
            require(sha(self.discovery_bytes) == discovery["sha256"], "OIDC discovery evidence changed.")
            metadata = read_object(self.discovery_bytes)
            expected = {"issuer": "issuer", "authorization_endpoint": "authorization_url", "token_endpoint": "token_url",
                        "jwks_uri": "jwks_url", "userinfo_endpoint": "user_info_url"}
            require(all(metadata.get(key) == identity[field] for key, field in expected.items()),
                    "OIDC discovery evidence does not match the reviewed issuer and endpoints.")
        domains = site.get("team_invitation_domains", [])
        require(isinstance(domains, list) and all(domain(item) for item in domains), "Invalid invitation domains.")
        teams = site.get("initial_teams", [])
        require(isinstance(teams, list), "Initial teams must be a list.")
        for team in teams:
            fields(team, {"name", "administrators"})
            require(text_value(team["name"]) and text_list(team["administrators"]) and team["administrators"],
                    "Initial teams need a name and administrators.")
        require(site.get("inference_provider") is None or teams, "An inference provider needs initial teams.")
        external = d["external_credentials"]
        fields(external, {"sources"}, {"retained_identity_arn"})
        fields(external["sources"], set(), EXTERNAL_KINDS)
        self.external_sources = []
        for kind, reference in external["sources"].items():
            fields(reference, {"service", "account"})
            require(all(isinstance(value, str) and value.strip() and "\0" not in value for value in reference.values()),
                    "Keychain references must name their service and account.")
            require(site.get(EXTERNAL_KINDS[kind]) is not None, "Credential source has no configured provider.")
            self.external_sources.append((kind, reference["service"], reference["account"]))
        self.retained_identity = external.get("retained_identity_arn")
        if self.retained_identity is not None:
            prefix = f"arn:aws:secretsmanager:{d['region']}:{d['account']}:secret:identity-provider-client-secret-"
            require(matches(self.retained_identity, re.escape(prefix) + r"[A-Za-z0-9]{6}") and
                    "identity" not in external["sources"] and site["identity_provider"] is not None,
                    "Select exactly one valid retained or Keychain identity source.")
        self.configured_external = {kind for kind, provider in EXTERNAL_KINDS.items() if site.get(provider) is not None}
        require(isinstance(d["candidate"], str), "Candidate must be the path to the published candidate JSON.")
        self.candidate_path = outside(self.path.parent / d["candidate"])
        self.candidate_bytes = self.candidate_path.read_bytes()
        require(sha(self.candidate_bytes) == d["candidate_sha256"], "Candidate evidence differs from the reviewed hash.")
        evidence = read_object(self.candidate_bytes)
        require(type(evidence.get("schemaVersion")) is int, "Invalid candidate schema version.")
        self.revision, self.digests, self.validator = set_aws_revision.candidate_values(evidence)
        run, attempt = evidence.get("run"), evidence.get("attempt")
        require(matches(run, r"[1-9][0-9]*") and matches(attempt, r"[1-9][0-9]*") and
                evidence.get("tag") == f"sha-{self.revision}-{run}-{attempt}", "Invalid publication run identity.")
        for image in evidence["images"].values():
            platforms = image.get("platforms")
            fields(platforms, {"amd64", "arm64"})
            for digest in platforms.values():
                set_aws_revision.digest(digest)

        self.account = d["account"]
        self.name = d["environment"]
        self.region = d["region"]
        self.bucket = f"trove-{self.name}-tofu-state-{self.account}"
        self.cluster = f"trove-{self.name}"
        self.role = f"{self.cluster}-deployer"
        self.private_api = d["api_access"] == "production"
        self.work = self.path.parent / f"{self.cluster}-operator"

    def add_evidence(self, name, reference):
        fields(reference, {"path", "sha256"})
        require(text_value(reference["path"]) and matches(reference["sha256"], r"[0-9a-f]{64}"),
                "Evidence requires a path and independently reviewed SHA-256.")
        path = outside(self.path.parent / reference["path"])
        require(sha(path.read_bytes()) == reference["sha256"], f"{name} evidence differs from its reviewed hash.")
        self.evidence_files[name] = (path, reference["sha256"])

    def evidence(self, name):
        require(name in self.evidence_files, f"Reviewed {name} evidence is pending.")
        path, digest = self.evidence_files[name]
        require(sha(path.read_bytes()) == digest, f"{name} evidence changed.")
        return path, digest

    def validate_authority_records(self):
        site = {name: self.data[name] for name in ("account", "environment", "region", "hostname")}
        path, custody_digest = self.evidence("custody")
        custody = read_object(path.read_bytes())
        fields(custody, {"schema_version", *site, "credential_mode", "authorization", "keyrings", "proof"})
        mode = self.data["credential_mode"]
        require(type(custody["schema_version"]) is int and custody["schema_version"] == 1 and
                all(custody[key] == value for key, value in site.items()) and custody["credential_mode"] == mode and
                custody["authorization"] == ("initialize-fresh-environment" if mode == "initialize" else "adopt-retained-identity"),
                "Identity custody record differs from the reviewed site or custody mode.")
        fields(custody["keyrings"], set(write_aws_secrets.KEYRINGS))
        for name, pin in custody["keyrings"].items():
            if mode == "initialize":
                require(pin is None, "Fresh initialization cannot claim retained keyring versions.")
            else:
                fields(pin, {"arn", "version"})
                prefix = f"arn:aws:secretsmanager:{site['region']}:{site['account']}:secret:{name}-"
                require(matches(pin["arn"], re.escape(prefix) + r"[A-Za-z0-9]{6}") and
                        matches(pin["version"], r"[A-Za-z0-9-]{32,64}"), "Retained custody must pin each keyring ARN and version.")
        self.add_evidence("custody_proof", custody["proof"])
        self.custody_record = custody
        self.activation_record = None
        if "activation" in self.evidence_files:
            path, _ = self.evidence("activation")
            activation = read_object(path.read_bytes())
            fields(activation, {"schema_version", *site, "authorization", "archive_generation", "candidate_sha256",
                                "custody_evidence_sha256", "certificate", "data_authority"})
            require(type(activation["schema_version"]) is int and activation["schema_version"] == 1 and
                    all(activation[key] == value for key, value in site.items()) and
                    activation["authorization"] == "activate-consumers" and
                    activation["archive_generation"] == self.data["site"].get("archive_generation") and
                    activation["candidate_sha256"] == self.data["candidate_sha256"] and
                    activation["custody_evidence_sha256"] == custody_digest, "Activation record differs from the site, archive generation, candidate or custody.")
            pin = activation["certificate"]
            fields(pin, {"arn", "generation", "version", "leaf_sha256", "cluster_uid", "serving_secret_uid"})
            require(pin["arn"] == self.certificate["store_arn"] and pin["generation"] == self.certificate["generation"] and
                    pin["version"] == self.certificate.get("current_version") and matches(pin["version"], r"[A-Za-z0-9-]{32,64}") and
                    pin["leaf_sha256"] == self.certificate.get("leaf_sha256") and matches(pin["leaf_sha256"], r"[0-9a-f]{64}") and
                    all(matches(pin[key], r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
                        for key in ("cluster_uid", "serving_secret_uid")), "Activation must pin the verified certificate and both target UIDs.")
            authority = activation["data_authority"]
            fields(authority, {"mode", "proof"})
            # A reset or restore of an initialized environment keeps its custody mode; retained custody has no first setup.
            require(authority["mode"] in (("fresh-empty", "retained-restored") if mode == "initialize" else ("retained-restored",)),
                    "Activation data authority differs from custody mode.")
            self.add_evidence("data_authority_proof", authority["proof"])
            self.activation_record = activation

    def require_known_databases(self):
        """Keycloak creates its tables when it starts. After that nothing can prove that the databases were new."""
        if self.activation_record is not None or self.data["site"].get("recovery_bootstrap") is not None:
            return
        require("databases" in self.evidence_files,
                "Before Keycloak starts, run recover_aws_environment.py verify, which proves that the databases are empty. "
                "Add its record as database_evidence to the descriptor. After a reset, add the reset's inventory record.")
        record = read_object(self.evidence("databases")[0].read_bytes())
        reset = record.get("kind") == "new-generation"
        names = ("account", "environment", "region") if reset else ("account", "environment", "region", "hostname")
        require(all(record.get(name) == self.data[name] for name in names) and
                record.get("archive_generation") == self.data["site"].get("archive_generation") and
                (record.get("deleted") if reset else record.get("mode") in ("fresh-empty", "retained-restored")),
                "The database evidence belongs to another site or archive generation, or shows no completed verification or reset.")

    def certificate_candidate(self):
        return {"revision": self.revision, "server_digest": self.digests["server"], "web_digest": self.digests["web"],
                "fhir_validator_digest": self.digests["fhir-validator"], "document_extractor_digest": self.digests["document-extractor"],
                "fhir_validator_identity": self.validator}

    def ledger(self):
        private_directory(GLOBAL_ROOT)
        return private_directory(GLOBAL_ROOT / f"{self.account}-{self.name}")

    @property
    def earlier_site_values(self):
        return self.work / "earlier-site-values.json"

    @property
    def last_cluster_apply(self):
        return self.ledger() / "last-cluster-apply"

    def begin_cluster_apply(self, plan, record_id=None):
        """Keep the approval of this apply, and the site values that the root still shows if it ends before it changes the root."""
        replace_file(self.last_cluster_apply, encode({"record_id": record_id}))
        before, _ = site_values_change(plan)
        if before is not None:
            path = self.earlier_site_values
            known = json.loads(path.read_bytes()) if path.exists() else []
            replace_file(path, encode(([item for item in known if item != before] + [before])[-8:]))

    def oidc_registration(self):
        identity = self.data["site"]["identity_provider"]
        if not identity:
            return {"configured": False}
        return {"configured": True, "issuer": identity["issuer"], "scopes": identity["scopes"],
                "redirect_uri": f"https://{self.data['hostname']}/auth/realms/trove-researchers/broker/{identity['alias']}/endpoint",
                "authorization_endpoint": identity["authorization_url"], "token_endpoint": identity["token_url"],
                "jwks_uri": identity["jwks_url"], "userinfo_endpoint": identity["user_info_url"],
                "discovery_verified": self.discovery_path is not None}

    def external_kinds(self):
        return {source[0] for source in self.external_sources} | ({"identity"} if self.retained_identity else set())

    def variables(self, root, stage=None):
        d = self.data
        if root == "aws":
            return dict(environment=self.name, region=self.region, dns_zone_name=d["dns_zone"],
                        hostname=d["hostname"], api_access=d["api_access"], api_allowed_cidrs=d["api_allowed_cidrs"],
                        certificate_secret_arn=self.certificate["store_arn"],
                        certificate_publisher_generation=self.certificate["generation"], recovery_policy=d["recovery_policy"],
                        archive_generation=d["site"].get("archive_generation"),
                        **d["runtime_lifecycle"])
        return dict(region=self.region, state_bucket=self.bucket, infrastructure_state_key=STATE_KEYS["aws"],
                    initial_revision=self.revision, kubernetes_api_url="https://127.0.0.1:8443" if self.private_api else None,
                    certificate_generation=self.certificate["generation"] if stage in ("certificate-issuance", "cluster") else None,
                    certificate_candidate=self.certificate_candidate() if stage in ("certificate-issuance", "cluster") else None,
                    certificate_serving_ready=stage == "cluster", public_access=stage == "cluster" and self.activation_record is not None,
                    **({"archive_generation": None} | d["site"]))

    def binding(self):
        require(self.path.read_bytes() == self.descriptor_bytes and self.candidate_path.read_bytes() == self.candidate_bytes and
                (self.discovery_path is None or self.discovery_path.read_bytes() == self.discovery_bytes),
                "The descriptor, candidate or discovery evidence changed during this invocation.")
        for name in self.evidence_files:
            self.evidence(name)
        return {"descriptor_sha256": sha(self.descriptor_bytes), "candidate_sha256": sha(self.candidate_bytes),
                "configuration_revision": self.data["configuration_revision"], "account": self.account,
                "environment": self.name, "region": self.region, "cost": self.data["cost"]}


class Commands:
    """Run under one isolated provisioning-role session; keep raw output out of logs."""

    def __init__(self, environment):
        self.environment = environment
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(("TF_", "TOFU_", "KUBE_", "HELM_")) and key != "KUBECONFIG"}
        for key in list(self.env):
            if key.startswith("AWS_") and key not in {"AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY",
                    "AWS_SESSION_TOKEN", "AWS_REGION", "AWS_DEFAULT_REGION", "AWS_PAGER", "AWS_CONFIG_FILE",
                    "AWS_SHARED_CREDENTIALS_FILE", "AWS_CA_BUNDLE"}:
                raise Stop("Unexpected AWS environment override; use the operator wrapper.")
        self.env.update(TF_IN_AUTOMATION="1", TF_INPUT="0", TF_WORKSPACE="default",
                        TF_CLI_CONFIG_FILE=os.devnull, AWS_PAGER="")

    def run(self, *args, env=None, foreground=False, stdin=None, timeout=None):
        # Our own tools are named by their file, everything else by the command and its first argument.
        script = next((Path(arg).name for arg in args[1:] if args[0] == sys.executable and arg.endswith(".py")), None)
        name = script or f"{Path(args[0]).name} {args[1] if len(args) > 1 else ''}"
        if args[0] == "kubectl" and not any(arg.startswith("--request-timeout") for arg in args):
            args = (args[0], f"--request-timeout={REQUEST_TIMEOUT}s", *args[1:])
        try:
            result = repeated_reads.run(args, cwd=REPO, env=self.env if env is None else env, input=stdin,
                                        capture_output=not foreground, check=False, timeout=timeout)
        except repeated_reads.Unanswered as error:
            raise Settling(str(error)) from None
        except subprocess.TimeoutExpired:
            raise Settling(f"{name} did not finish within {timeout} seconds.") from None
        if result.returncode != 0:
            message = f"{name} failed (exit {result.returncode})."
            if args[0] == "kubectl":
                # Also a refusal, because access can settle during a setup. An observation must still pass completely.
                reason = cluster_reason(result.stderr)
                kind = Conflict if reason == "The API server answered Conflict." else Settling
                raise kind(f"{message} {reason}".strip())
            # Only our own tools mark a reason that is safe to show. The output of any other program stays hidden.
            reasons = refusals(result.stderr) if args[0] == sys.executable else []
            raise CommandFailed(" ".join([message, *reasons]), result.returncode, result.stderr)
        return result.stdout

    def aws(self, *args, stdin=None):
        body = stdin.encode() if isinstance(stdin, str) else stdin
        return json.loads(self.run("aws", "--region", self.environment.region, "--output", "json", *args, stdin=body) or b"null")

    def external_credentials(self, *, apply):
        import sync_aws_external_credentials
        e = self.environment
        class CompleteHistoryStore(sync_aws_external_credentials.Store):
            def describe(self, name, *, retained_arn=None):
                # The standalone helper's DescribeSecret view can omit deprecated versions.
                # Apply the complete-history check at every read, including before a PUT or promotion.
                try:
                    snapshot = write_aws_secrets.inspect_container(
                        self.aws, name, account=e.account, region=e.region, environment=e.name,
                        allow_pending=retained_arn is None, retained_arn=retained_arn)
                except ValueError as error:
                    raise sync_aws_external_credentials.Refused(str(error)) from None
                return snapshot["arn"], snapshot["versions"], snapshot["current"]

        try:
            store = CompleteHistoryStore(e.name, e.account, e.region)
            return sync_aws_external_credentials.synchronize(store, e.external_sources, e.retained_identity, apply=apply)
        except sync_aws_external_credentials.Refused as error:
            raise Stop(str(error)) from None

    def github(self, *, apply, create=False):
        # This helper distinguishes verified-but-missing settings from a refused trust check.
        import configure_aws_github
        e = self.environment
        options = {"apply": apply}
        if create:
            options.update(create=True, reviewers=e.github_protection["reviewers"],
                           refs=e.github_protection["deployment_refs"])
        try:
            return configure_aws_github.configure(e.name, e.account, e.region, e.data["github_repository"],
                                                   e.data["hostname"], **options)
        except configure_aws_github.Refused as error:
            raise Stop(str(error)) from None

    def stop_session(self, session):
        try:
            self.aws("ssm", "terminate-session", "--session-id", session)
        except Stop:
            # The foreground plugin may already have terminated the exact session.
            pass
        deadline = time.monotonic() + 30
        while True:
            active = self.aws("ssm", "describe-sessions", "--state", "Active",
                              "--filters", f"key=SessionId,value={session}")["Sessions"]
            history = self.aws("ssm", "describe-sessions", "--state", "History",
                               "--filters", f"key=SessionId,value={session}")["Sessions"]
            if not any(item["SessionId"] == session for item in active) and any(
                    item["SessionId"] == session and item["Status"] in ("Terminated", "Failed") for item in history):
                return
            require(time.monotonic() < deadline, "Session Manager termination could not be confirmed; inspect the session.")
            time.sleep(1)

    @contextmanager
    def session(self, instance, parameters):
        existing = self.aws("ssm", "describe-sessions", "--state", "Active",
                            "--filters", f"key=Target,value={instance}")["Sessions"]
        require(not existing, "A Session Manager session already targets this instance; resolve it first.")
        arguments = ["aws", "--region", self.environment.region, "ssm", "start-session", "--target", instance,
                     "--document-name", "AWS-StartPortForwardingSessionToRemoteHost", "--parameters", json.dumps(parameters)]
        process = subprocess.Popen(arguments, cwd=REPO, env=self.env, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        session = None
        drain = None
        try:
            output = b""
            deadline = time.monotonic() + 30
            while not session:
                require(time.monotonic() < deadline and len(output) < 65536, "Session Manager did not report its session ID.")
                ready, _, _ = select.select([process.stdout], [], [], 1)
                if ready:
                    data = os.read(process.stdout.fileno(), 4096)
                    require(data, "Session Manager exited before reporting its session ID.")
                    output += data
                    found = re.search(rb"Starting session with SessionId:\s*([A-Za-z0-9_.:@+=,-]+)\s", output)
                    if found:
                        session = found.group(1).decode()
            # Confirm the exact session belongs to the requested target before using the tunnel.
            sessions = self.aws("ssm", "describe-sessions", "--state", "Active",
                                "--filters", f"key=SessionId,value={session}")["Sessions"]
            require(any(item["SessionId"] == session and item["Target"] == instance for item in sessions),
                    "Session Manager session did not match the requested instance.")
            # Drain plugin progress output without printing or recording it.
            def drain_output():
                while process.stdout.read(4096):
                    pass
            drain = threading.Thread(target=drain_output, daemon=True)
            drain.start()
            yield process
        finally:
            try:
                if process.poll() is None:
                    self.signal_session_process(process, signal.SIGINT)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        self.signal_session_process(process, signal.SIGTERM)
                        try:
                            process.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            self.signal_session_process(process, signal.SIGKILL)
                            process.wait()
            finally:
                try:
                    if session:
                        self.stop_session(session)
                        print("Session Manager termination confirmed.", flush=True)
                    else:
                        # The CLI may have failed after StartSession but before handing out the ID.
                        active = self.aws("ssm", "describe-sessions", "--state", "Active",
                                          "--filters", f"key=Target,value={instance}")["Sessions"]
                        require(not active, "Session ID was unavailable and a session remains active; explicit recovery is required.")
                finally:
                    if drain:
                        drain.join(timeout=5)
                        require(not drain.is_alive(), "Session Manager output did not close after cleanup.")
                    process.stdout.close()

    @staticmethod
    def signal_session_process(process, signum):
        try:
            os.killpg(process.pid, signum)
        except ProcessLookupError:
            # The plugin may exit between poll and signal. The exact remote session
            # still needs explicit termination and verification.
            pass

    def verified_tofu(self, root, action, plan, *args, receipt_sha256=None, open_public_access=False, close_public_access=False):
        # Invoke exactly the operator verifier used by tofu-operator.sh, in the
        # same already authenticated provisioning session and backend directory.
        env = dict(self.env, TF_DATA_DIR=str(self.environment.work / f"data-{root}"))
        options = ["--mode", "setup"] if root == "aws" else [
            "--mode", "cluster", "--infrastructure-data-dir", str(self.environment.work / "data-aws")]
        if action == "apply":
            options.extend(["--approved-receipt-sha256", receipt_sha256])
        if open_public_access:
            options.append("--open-public-access")
        if close_public_access:
            options.append("--close-public-access")
        if root == "aws-cluster" and self.environment.earlier_site_values.exists():
            options.extend(["--earlier-site-values", str(self.environment.earlier_site_values)])
        try:
            return self.run(sys.executable, "-I", "-B", str(RUNTIME_PLAN), *options,
                            "--operator", action, "--configuration", str(INFRA / "terraform" / root),
                            "--plan-file", str(plan), *args, env=env)
        except CommandFailed as error:
            reasons = tofu_reasons((error.diagnostic or b"").decode(errors="replace"))
            raise Stop("\n".join((f"OpenTofu {action} of {root} failed (exit {error.returncode}).", *reasons))) from None

    def tofu(self, root, *args):
        env = dict(self.env, TF_DATA_DIR=str(self.environment.work / f"data-{root}"))
        return self.run("tofu", f"-chdir={INFRA / 'terraform' / root}", *args, env=env)


ROOT_COMPUTED_FIELDS = {
    "metadata.annotations", "metadata.labels", "spec.source.targetRevision",
    "spec.source.kustomize.commonAnnotations",
}
INITIAL_REVISION = "terraform_data.initial_revision"
# Terraform records the time of every apply here, so each plan of an active site changes it.
ACTIVATION_REFRESH = "terraform_data.certificate_activation_refresh"


def normalize_source(value):
    """Kubernetes provider schema fields can be null or empty when absent on the live object."""
    if isinstance(value, dict):
        normalized = {key: normalize_source(item) for key, item in value.items()}
        return {key: item for key, item in normalized.items() if item is not None and item != {} and item != []}
    if isinstance(value, list):
        return [normalize_source(item) for item in value]
    return value


def unpaused_spec(spec, live=None):
    """The normalized spec of an Application without what a pause changes.

    A pause sets `enabled` of the automated sync, and the reset removes the automated sync. Its other settings are compared
    unless the live spec has none.
    """
    policy, live = dict(spec.get("syncPolicy") or {}), ((spec if live is None else live).get("syncPolicy") or {}).get("automated")
    automated = policy.pop("automated", None)
    # The provider returns a removed policy as an object whose members are all null. An empty object turns sync on.
    if automated and (live == {} or normalize_source(live)):
        policy["automated"] = {key: value for key, value in automated.items() if key != "enabled"}
    return normalize_source({**spec, "syncPolicy": policy})


def sources(value):
    return value.get("sources") or value.get("source")


def synchronizes_spec(app):
    """Whether the last sync used the current source. One that names no source counts."""
    if not app["spec"].get("sources"):
        return set_aws_revision.operation_source(app) is None or set_aws_revision.uses_spec(app)
    state = app["status"]["operationState"]
    used = sources((state.get("operation") or {}).get("sync") or {}) or sources(state.get("syncResult") or {})
    return not used or set_aws_revision.without_empty(used) == set_aws_revision.without_empty(app["spec"]["sources"])


def given_up_sync(app):
    """How the last sync of the current source ended when it failed and Argo CD does not retry it, otherwise None."""
    status = app.get("status", {})
    # The operation stays while Argo CD retries. A failure of an earlier source says nothing about the current one.
    if app.get("operation"):
        return None
    state = status.get("operationState") or {}
    if state.get("phase") in ("Failed", "Error") and synchronizes_spec(app) and not ended_repetition(app):
        return state["phase"]
    # The condition belongs to the source that Argo CD compared last.
    current = compared_spec(app)
    # With any other message Argo CD could not start the sync, for example because the API server did not answer. It tries
    # again, and until then the Application is out of sync.
    return next((c["type"] for c in status.get("conditions") or [] if current and c["type"] == "SyncError" and
                 (not c.get("message") or c["message"].startswith(("Failed last sync attempt to ", "Skipping sync attempt to ")))), None)


def compared_spec(app):
    """Whether the sync status describes the current source."""
    compared = sources(app.get("status", {}).get("sync", {}).get("comparedTo", {}))
    return compared is None or normalize_source(compared) == normalize_source(sources(app["spec"]))


def ended_repetition(app):
    """Someone ended the last sync, for example a reset or a restore, after an earlier one of the same source had completed.

    The history holds only completed syncs. Without one the hooks of the source, such as the realm import, may not have
    run. Argo CD adds to the message when a sync failed before it was ended, or when its own time limit ended it.
    """
    status = app["status"]
    history = status.get("history") or []
    return (status["operationState"].get("message") == "Operation terminated" and bool(history) and
            set_aws_revision.without_empty(sources(history[-1])) == set_aws_revision.without_empty(sources(app["spec"])))


def given_up_syncs(apps):
    """The Applications whose sync Argo CD gave up, the root last, because it fails with its children.

    Until the root has synchronized a child, the child has the source from before the change, whose failure says nothing.
    That holds also when the root itself failed.
    """
    failed = {name: app for name, app in sorted(apps.items(), key=lambda entry: entry[0] == "root-aws") if given_up_sync(app)}
    root = apps.get("root-aws")
    if not root:
        return failed
    sync = root.get("status", {}).get("sync", {})
    current = {item["name"] for item in root.get("status", {}).get("resources") or []
               if item["kind"] == "Application" and item.get("status") == "Synced"}
    return {name: app for name, app in failed.items()
            if app is root or compared_spec(root) and (sync.get("status") == "Synced" or name in current)}


def root_source(document):
    """The only source field the cluster configuration may change is site patches."""
    require(isinstance(document, dict), "Missing root Application evidence.")
    spec = document.get("spec", {})
    require(not spec.get("sources") and isinstance(spec.get("source"), dict), "Unexpected root Application source.")
    source = dict(spec["source"])
    kustomize = dict(source.get("kustomize") or {})
    kustomize.pop("patches", None)
    source["kustomize"] = kustomize
    return normalize_source(source)


def configured_root_source(revision):
    return {"repoURL": set_aws_revision.REPOSITORY, "path": "TroveInfrastructure/argocd-apps/aws",
            "targetRevision": revision, "kustomize": {"forceCommonAnnotations": True}}


def has_unknown(value):
    if isinstance(value, dict):
        return any(has_unknown(item) for item in value.values())
    if isinstance(value, list):
        return any(has_unknown(item) for item in value)
    return value is True


def source_unknown(mask):
    """Extract the source-level unknown mask; an unknown ancestor cannot prove any source field."""
    if mask is True:
        return True
    if not isinstance(mask, dict):
        return {}
    spec = mask.get("spec", {})
    if spec is True or isinstance(spec, dict) and has_unknown(spec.get("sources")):
        return True
    return spec.get("source", {}) if isinstance(spec, dict) else {}


def known_manifest_source(document, mask):
    unknown = source_unknown(mask)
    require(isinstance(unknown, dict), "The configured root source is unknown.")
    kustomize = unknown.get("kustomize", {})
    require(not any(has_unknown(value) for key, value in unknown.items() if key != "kustomize") and
            isinstance(kustomize, dict) and not any(has_unknown(value) for value in kustomize.values()),
            "The configured root Application source is unknown.")
    return root_source(document)


def provider_root_source(document, mask, expected, *, creating=False):
    """Resolve only provider-declared computed fields against independently known source evidence."""
    if mask is True:
        require(creating and document in (None, {}), "Existing root provider object is unknown.")
        # A fresh Kubernetes manifest has no observed API object until it is created.
        return expected
    unknown = source_unknown(mask)
    require(isinstance(unknown, dict), "The provider root source is unknown.")
    kustomize_unknown = unknown.get("kustomize", {})
    require(not any(has_unknown(value) for key, value in unknown.items() if key not in ("targetRevision", "kustomize")) and
            isinstance(kustomize_unknown, dict) and not any(has_unknown(value) for key, value in kustomize_unknown.items()
                                                           if key not in ("commonAnnotations", "patches")),
            "Unexpected unknown provider source field.")
    source = root_source(document)
    computed_revision = unknown.get("targetRevision")
    computed_annotations = kustomize_unknown.get("commonAnnotations")
    if has_unknown(computed_revision):
        require(computed_revision is True and source.get("targetRevision") in (None, expected["targetRevision"]),
                "Provider revision conflicts with the independently known source.")
        source["targetRevision"] = expected["targetRevision"]
    if has_unknown(computed_annotations):
        configured = source.setdefault("kustomize", {})
        expected_annotations = expected.get("kustomize", {}).get("commonAnnotations")
        known = configured.get("commonAnnotations")
        if computed_annotations is True:
            require(known in (None, expected_annotations), "Provider annotations conflict with the independently known source.")
            if expected_annotations:
                configured["commonAnnotations"] = expected_annotations
        else:
            require(isinstance(computed_annotations, dict) and isinstance(expected_annotations, dict) and
                    set(computed_annotations) <= set(expected_annotations), "Unexpected unknown annotation field.")
            actual = dict(known or {})
            for key, value in computed_annotations.items():
                if has_unknown(value):
                    require(value is True and actual.get(key) in (None, expected_annotations[key]),
                            "Provider annotation conflicts with the independently known source.")
                    actual[key] = expected_annotations[key]
            configured["commonAnnotations"] = actual
    return source


def initial_revision_change(plan, stage, revision, live_root):
    matches = [item for item in plan.get("resource_changes", []) if item["address"] == INITIAL_REVISION]
    require(len(matches) == 1, "The plan must identify the persisted initial revision.")
    change = matches[0]["change"]
    before, after, unknown = change.get("before"), change.get("after"), change.get("after_unknown", {})
    require(isinstance(after, dict) and isinstance(unknown, dict) and not has_unknown(unknown.get("input")) and
            isinstance(after.get("input"), str) and re.fullmatch(r"[0-9a-f]{40}", after["input"]),
            "The initial revision input must be a known immutable commit.")
    initial = after["input"]
    if change["actions"] == ["create"]:
        require(stage == "argocd" and before is None and initial == revision and
                (after.get("output") == initial or after.get("output") is None and unknown.get("output") is True),
                "Establish the reviewed initial revision in the gated Argo CD bootstrap first.")
    else:
        require(change["actions"] == ["no-op"] and isinstance(before, dict) and
                before.get("input") == before.get("output") == after.get("output") == initial and
                not has_unknown(unknown.get("output")), "The persisted initial revision must remain immutable and known.")
    if stage == "cluster-closed" and live_root is None:
        require(initial == revision, "The persisted bootstrap revision differs from the reviewed candidate.")
    return initial


def verify_root_change(change, initial, live):
    before, after = change.get("before"), change.get("after")
    unknown = change.get("after_unknown", {})
    require(isinstance(unknown, dict) and not has_unknown(unknown.get("computed_fields")) and isinstance(after, dict),
            "The root Application configuration is unknown.")
    computed = after.get("computed_fields")
    require(isinstance(computed, list) and len(computed) == len(ROOT_COMPUTED_FIELDS) and
            set(computed) == ROOT_COMPUTED_FIELDS, "Unexpected provider-computed root fields.")
    configured = configured_root_source(initial)
    require(known_manifest_source(after.get("manifest"), unknown.get("manifest", {})) == configured,
            "The configured root must use the persisted initial revision and reviewed source.")
    if change["actions"] == ["create"]:
        require(before is None and live is None, "Root bootstrap requires an absent Application.")
        observed = provider_root_source(after.get("object"), unknown.get("object", {}), configured, creating=True)
        require(observed == configured, "Root bootstrap has conflicting provider deployment source.")
        return
    require(change["actions"] in (["no-op"], ["update"]) and isinstance(before, dict) and live is not None,
            "Existing root Application evidence is missing.")
    expected = root_source(live)
    require(expected.get("repoURL") == configured["repoURL"] and expected.get("path") == configured["path"] and
            root_source(before.get("manifest")) == configured and root_source(before.get("object")) == expected and
            provider_root_source(after.get("object"), unknown.get("object", {}), expected) == expected,
            "The cluster plan would change deployment-owned root source, revision or annotations.")


def root_changes(plan):
    """The fields of the root Application that the plan changes, in its configuration or on the live object.

    Its patches follow from the site values. On the live object a deployment sets the revision and the annotations, and a
    pause turns automated sync off.
    """
    patches = ("spec", "source", "kustomize", "patches")
    live = {patches, ("spec", "source", "targetRevision"), ("spec", "source", "kustomize", "commonAnnotations")}

    def fields(before, after, expected, path=()):
        if path in expected or before == after:
            return []
        if all(value is None or isinstance(value, dict) for value in (before, after)):
            before, after = before or {}, after or {}
            return [name for key in before.keys() | after.keys() for name in fields(before.get(key), after.get(key), expected, (*path, key))]
        return [".".join(path)]

    changes = [item["change"] for item in plan.get("resource_changes", []) if item["address"] == "kubernetes_manifest.root" and
               item["change"]["actions"] == ["update"]]
    return sorted({name for change in changes for name in (
        *fields(*(normalize_source(change[key]["manifest"]) for key in ("before", "after")), {patches}),
        *fields(*({"spec": unpaused_spec(value["spec"], change["before"]["object"]["spec"])}
                  for value in (change["before"]["object"], change["after"]["manifest"])), live))})


def tofu_reasons(diagnostic):
    """What the plan verifier and OpenTofu reported, without the excerpts of sources and values around an error."""
    from check_aws_environment_runtime import redacted_lines
    reasons, block, lock, shown, boxed = [], [], False, False, False

    def redact():
        # The name of a credential and its value can stand in different lines.
        reasons.extend("  " + line for line in redacted_lines("\n".join(block)) if line)
        block.clear()

    for line in re.sub(r"\x1b\[[0-9;]*m", "", diagnostic).splitlines():
        if line.startswith(PLAN_REJECTED):
            redact()
            reasons.append(line)
            continue
        text = re.sub(r"^[╷│╵]\s?", "", line).rstrip()
        # With colors a frame marks the lines of an error. Without them everything after its first line belongs to it.
        if text.startswith("Error:"):
            shown, boxed = True, line.startswith("│")
        elif boxed and not line.startswith("│"):
            shown = False
        if not shown or not text or re.match(r"\s*(?:[├│╵]|\d+:|on .* line \d+)", text):
            continue
        lock |= "state lock" in text
        # The title is no YAML, although it begins like it.
        title = text.startswith("Error:")
        if title:
            redact()
        # The identifier of a lock looks like a credential, and removing the lock needs it.
        if re.fullmatch(r"\s*ID:\s+[0-9a-f-]{36}", text):
            redact()
            reasons.append("  " + text.strip())
        else:
            block.append(text)
        if title:
            redact()
    redact()
    if lock:
        reasons.append("An interrupted OpenTofu run can leave its lock. When no other operation runs, remove exactly this lock "
                       "with tofu force-unlock. It is never removed automatically.")
    return reasons if len(reasons) <= 20 else reasons[:19] + reasons[-1:]


def site_values_change(plan):
    """The rendered site values before and after a cluster plan."""
    for item in plan.get("resource_changes", []):
        if item["address"] == "terraform_data.site_values":
            return [(item["change"].get(key) or {}).get("input") for key in ("before", "after")]
    return None, None


def site_value_changes(plan):
    """The rendered site values that a cluster plan changes, as [before, after] by name."""
    before, after = (values or {} for values in site_values_change(plan))
    return {name: [before.get(name), after.get(name)] for name in sorted(before.keys() | after.keys())
            if before.get(name) != after.get(name)}


def safe_plan(plan, stage, *, revision=None, live_root=None, certificate_inputs=None):
    require(isinstance(plan, dict) and plan.get("errored") is not True and
            (plan.get("complete") is not False or stage == "argocd") and not plan.get("deferred_changes"), "Incomplete or errored OpenTofu plan.")
    require(isinstance(plan.get("format_version"), str) and plan["format_version"].split(".")[0] == "1",
            "Unsupported OpenTofu plan format.")
    summary = []
    for section in ("resource_changes", "resource_drift"):
        changes = plan.get(section, [])
        require(isinstance(changes, list), "Malformed OpenTofu plan changes.")
        for item in changes:
            actions = item["change"]["actions"]
            address = item["address"]
            require(actions in (["no-op"], ["read"], ["create"], ["update"]),
                    f"Unsafe action for {address}: {actions}. Destroy, replacement and forgetting require a separate procedure.")
            require(not item.get("previous_address") and not item["change"].get("importing"),
                    f"State move or import for {address} requires a separate review.")
            if stage == "argocd" and section == "resource_changes" and actions in (["create"], ["update"]):
                require(address in ("helm_release.argocd", INITIAL_REVISION),
                        "Argo CD bootstrap plans may only change the Helm release and establish the initial revision.")
            if stage == "refresh" and section == "resource_changes":
                require(actions in (["no-op"], ["read"]), "Refresh must not change resources.")
            if actions != ["no-op"]:
                summary.append({"section": section, "address": address, "actions": actions})
    if stage in ("argocd", "cluster-closed", "certificate-issuance", "cluster"):
        initial = initial_revision_change(plan, stage, revision, live_root)
    if stage in ("cluster-closed", "certificate-issuance", "cluster"):
        require(stage == "cluster-closed" or live_root is not None, "Stage the closed root before certificate or consumer activation.")
        roots = [item for item in plan.get("resource_changes", []) if item["address"] == "kubernetes_manifest.root"]
        require(len(roots) == 1, "A cluster plan must identify exactly one root Application.")
        verify_root_change(roots[0]["change"], initial, live_root)
        if certificate_inputs:
            require(all(plan["variables"][name]["value"] == value for name, value in certificate_inputs.items()),
                    "The plan certificate inputs differ from the reviewed stage.")
            markers = [item for item in plan.get("resource_changes", []) if
                       item["address"] == "terraform_data.certificate_activation[0]"]
            expected = {"candidate": certificate_inputs["certificate_candidate"],
                        "generation": certificate_inputs["certificate_generation"],
                        "ready": certificate_inputs["certificate_serving_ready"]}
            require(len(markers) == 1 and markers[0].get("type") == "terraform_data" and
                    markers[0]["change"]["after"]["input"] == expected and
                    not has_unknown(markers[0]["change"].get("after_unknown", {}).get("input")),
                    "The preserved certificate activation marker differs from the reviewed stage.")
        for drift in plan.get("resource_drift", []):
            if drift["address"] == "kubernetes_manifest.root":
                change = drift["change"]
                require(live_root is not None and root_source(change["after"]["object"]) == root_source(live_root),
                        "Root Application source drift differs from the live Application.")
    require(not any(check.get("status") in ("fail", "error") for check in plan.get("checks", [])),
            "An OpenTofu check failed.")
    return summary


class Setup:
    def __init__(self, environment, commands, resume_intent=None, clock=time):
        self.e = environment
        self.c = commands
        self.resume_intent = resume_intent
        self.clock = clock
        self.publisher = None

    def source(self):
        e, c = self.e, self.c
        require(c.run("git", "rev-parse", "HEAD").decode().strip() == e.data["configuration_revision"],
                "Use the reviewed configuration checkout.")
        status = c.run("git", "status", "--porcelain", "--untracked-files=all").decode().splitlines()
        locks = {f"?? TroveInfrastructure/terraform/{root}/.terraform.lock.hcl" for root in STATE_KEYS}
        require(not set(status) - locks, "Use a clean, dedicated configuration checkout.")
        manifest = c.run("git", "show", f"{e.revision}:TroveInfrastructure/validator/manifest.json")
        require("sha256:" + sha(manifest) == e.validator, "Candidate validator identity differs from its source.")
        for root in STATE_KEYS:
            directory = INFRA / "terraform" / root
            require(not any(directory.glob("*.tfvars")) and not any(directory.glob("*.tfvars.json")),
                    f"Remove local variable files from {root}; the descriptor supplies every site setting.")
            require(not (directory / "override.tf").exists() and not (directory / "override.tf.json").exists() and
                    not any(directory.glob("*_override.tf")) and not any(directory.glob("*_override.tf.json")),
                    f"Local Terraform overrides are refused in {root}.")
            tracked = set(c.run("git", "ls-files", "-z", "--", str(directory)).decode().split("\0"))
            require(all(str(path.relative_to(REPO)) in tracked
                        for pattern in ("*.tf", "*.tf.json") for path in directory.glob(pattern)),
                    f"Untracked Terraform sources are refused in {root}.")

    def preflight(self):
        e, c = self.e, self.c
        require(c.env.get("TROVE_ENVIRONMENT") == e.name and c.env.get("AWS_REGION") == e.region and
                c.env.get("AWS_DEFAULT_REGION") == e.region and
                c.env.get("AWS_CONFIG_FILE") == c.env.get("AWS_SHARED_CREDENTIALS_FILE") == os.devnull and
                bool(c.env.get("AWS_SESSION_TOKEN")), "Run through the matching isolated provisioning operator wrapper.")
        who = c.aws("sts", "get-caller-identity")
        require(who["Account"] == e.account and who["Arn"].startswith(f"arn:aws:sts::{e.account}:assumed-role/{e.role}/"),
                "The AWS account or provisioning role differs from the descriptor.")
        policies = c.aws("iam", "list-attached-role-policies", "--role-name", e.role)["AttachedPolicies"]
        names = {policy["PolicyName"] for policy in policies}
        require({f"{e.cluster}-boundary", e.role} <= names, "Account setup policies are missing.")
        require(f"{e.cluster}-spend-stop" not in names, "A spend stop is active; ask the account administrator.")
        zone = c.aws("route53", "get-hosted-zone", "--id", e.data["hosted_zone_id"])
        require(zone["HostedZone"]["Name"].rstrip(".") == e.data["dns_zone"] and
                zone["HostedZone"]["Config"]["PrivateZone"] is False, "The configured public hosted zone does not match.")
        zones = c.aws("route53", "list-hosted-zones-by-name", "--dns-name", e.data["dns_zone"])
        matching = {item["Id"].split("/")[-1] for item in zones["HostedZones"]
                    if item["Name"].rstrip(".") == e.data["dns_zone"] and not item["Config"]["PrivateZone"]}
        require(matching == {e.data["hosted_zone_id"]}, "The public hosted zone is missing or ambiguous.")
        expected = {name.rstrip(".").lower() for name in zone["DelegationSet"]["NameServers"]}
        observed = {name.rstrip(".").lower() for name in c.run(
            "dig", "+short", "+time=5", "+tries=2", "NS", e.data["dns_zone"]).decode().splitlines() if name}
        require(expected and observed == expected, "DNS delegation is pending or differs from the hosted zone; ask the parent-zone administrator.")

        def bucket(operation):
            return c.aws("s3api", operation, "--bucket", e.bucket, "--expected-bucket-owner", e.account)

        location = bucket("get-bucket-location")["LocationConstraint"]
        require({None: "us-east-1", "EU": "eu-west-1"}.get(location, location) == e.region,
                "The state bucket is in a different region.")
        require(bucket("get-bucket-versioning").get("Status") == "Enabled", "State bucket versioning is required.")
        block = bucket("get-public-access-block")["PublicAccessBlockConfiguration"]
        require(all(block.get(name) is True for name in
                    ("BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets")),
                "State bucket public access must be blocked.")
        encryption = bucket("get-bucket-encryption")["ServerSideEncryptionConfiguration"]["Rules"]
        require(any(rule["ApplyServerSideEncryptionByDefault"]["SSEAlgorithm"] == "AES256" for rule in encryption),
                "The account setup's encrypted state bucket is required.")

    def initialize(self):
        # The archive provider writes the deployment function into this ignored directory.
        (INFRA / "terraform/aws/.terraform").mkdir(mode=0o700, exist_ok=True)
        for root, key in STATE_KEYS.items():
            self.c.tofu(root, "init", "-input=false", f"-backend-config=bucket={self.e.bucket}",
                        f"-backend-config=key={key}", f"-backend-config=region={self.e.region}",
                        "-backend-config=encrypt=true", "-backend-config=use_lockfile=true")

    def outputs(self, refreshed=True, optional=False):
        raw = json.loads(self.c.tofu("aws", "output", "-json"))
        values = {name: output["value"] for name, output in raw.items()}
        if optional and not values:
            return None
        e = self.e
        require(all(values.get(name) == expected for name, expected in
                    {"account_id": e.account, "region": e.region, "hostname": e.data["hostname"],
                     "cluster_name": e.cluster, "hosted_zone_id": e.data["hosted_zone_id"]}.items()) and
                values.get("tags", {}).get("Environment") == e.name,
                "Infrastructure outputs do not match this environment; apply infrastructure first.")
        require(values.get("certificate_secret_arn") == e.certificate["store_arn"],
                "Infrastructure certificate store ARN differs from the reviewed descriptor.")
        require(values.get("runtime_enabled") is True and values.get("runtime_access_fenced") is False and
                e.data["runtime_lifecycle"]["runtime_access_fenced"] is False,
                "Applied infrastructure is disabled or fenced; ordinary setup cannot proceed.")
        require(bool(values.get("session_manager_instance_id")) == e.private_api, "The API access mode differs from the descriptor.")
        if refreshed:
            require(all(values.get(name) for name in
                        ("storage_endpoint_ips", "secrets_manager_endpoint_ips")),
                    "Refresh infrastructure outputs before cluster bootstrap.")
        return values

    def bind_publisher(self, values, cluster):
        e = self.e
        generation = e.certificate["generation"]
        role_id = values.get("certificate_publisher_role_id")
        require(values.get("certificate_secret_arn") == e.certificate["store_arn"] and
                values.get("certificate_publisher_generation") == generation and
                matches(role_id, publisher.ROLE_ID_PATTERN), "Missing or stale publisher generation or role ID.")
        try:
            issuer = publisher.issuer_name(e.region, cluster["identity"]["oidc"]["issuer"])
            arn = publisher.verify_identity(self.c.aws, arn=e.certificate["store_arn"], environment=e.name,
                                            hostname=e.data["hostname"], generation=generation, issuer=issuer, role_id=role_id)
        except (KeyError, TypeError, ValueError):
            raise Stop("The live publisher identity, trust or permissions differ from infrastructure.") from None
        pin = {"generation": generation, "role_id": role_id, "arn": arn}
        require(values.get("certificate_publisher_role_arn") == arn and self.publisher in (None, pin),
                "The infrastructure publisher ARN or pinned identity changed.")
        self.publisher = pin

    def publisher_id(self):
        require(self.publisher and self.publisher["generation"] == self.e.certificate["generation"],
                "Verify the current infrastructure publisher before certificate operations.")
        return self.publisher["role_id"]

    def check_active_policy(self):
        try:
            publisher.verify_retained_policy(self.c.aws, arn=self.e.certificate["store_arn"],
                                             environment=self.e.name, role_id=self.publisher_id())
        except (KeyError, TypeError, ValueError):
            raise Stop("The active certificate store policy differs from the pinned publisher.") from None

    def cluster_endpoint(self, values):
        e = self.e
        cluster = self.c.aws("eks", "describe-cluster", "--name", e.cluster)["cluster"]
        require(cluster["arn"] == f"arn:aws:eks:{e.region}:{e.account}:cluster/{e.cluster}" and
                cluster["endpoint"] == values["cluster_endpoint"] and cluster["status"] == "ACTIVE",
                "The EKS cluster or endpoint does not match the state.")
        require(cluster["resourcesVpcConfig"]["endpointPrivateAccess"] is True and
                cluster["resourcesVpcConfig"]["endpointPublicAccess"] is (not e.private_api),
                "EKS API access differs from the descriptor.")
        if not e.private_api:
            require(set(cluster["resourcesVpcConfig"]["publicAccessCidrs"]) == set(e.data["api_allowed_cidrs"]),
                    "EKS public API CIDRs differ from the descriptor.")
        endpoint = cluster["endpoint"]
        require(matches(endpoint, r"https://[A-Za-z0-9.-]+"), "Unexpected EKS endpoint.")
        self.bind_publisher(values, cluster)
        return cluster

    def kubeconfig(self, values, *, check=True):
        e = self.e
        cluster = self.cluster_endpoint(values)
        original = cluster["endpoint"]
        address = {"server": original, "certificate-authority-data": cluster["certificateAuthority"]["data"]}
        require(bool(address["certificate-authority-data"]), "EKS did not report its CA.")
        if e.private_api:
            address.update(server="https://127.0.0.1:8443", **{"tls-server-name": original.removeprefix("https://")})
        path = e.work / "kubeconfig.json"
        require(not path.is_symlink(), "Unexpected scoped kubeconfig link.")
        config = {"apiVersion": "v1", "kind": "Config", "current-context": e.cluster,
                  "clusters": [{"name": e.cluster, "cluster": address}],
                  "contexts": [{"name": e.cluster, "context": {"cluster": e.cluster, "user": e.role}}],
                  "users": [{"name": e.role, "user": {"exec": {"apiVersion": "client.authentication.k8s.io/v1beta1",
                            "command": "aws", "args": ["eks", "get-token", "--region", e.region,
                                                        "--cluster-name", e.cluster, "--output", "json"]}}}]}
        replace_file(path, encode(config))
        if check:
            self.ready(path)
        return path

    def ready(self, path):
        self.c.run("kubectl", "--kubeconfig", str(path), "--request-timeout=15s", "get", "--raw=/readyz")

    def runtime_path(self, stage, before=None):
        if stage in CLUSTER_STAGES:
            return before
        states = self.state_objects()
        clusters = self.c.aws("eks", "list-clusters")
        require(text_list(clusters["clusters"]) and not clusters.get("nextToken"), "Incomplete EKS cluster inventory.")
        if self.e.cluster not in clusters["clusters"]:
            require(all(identity is None for identity in states.values()), "Infrastructure state exists without its EKS cluster.")
            path = None
        else:
            require(states["aws"] is not None, "Existing EKS cluster has no verified infrastructure state.")
            path = self.kubeconfig(self.outputs(refreshed=stage not in ("infrastructure", "refresh")), check=not self.e.private_api)
        self.require_no_open_pause(path)
        require(self.state_objects() == states, "Infrastructure state changed during API connection verification.")
        return path

    @contextmanager
    def private_api_session(self):
        require(self.e.private_api, "The development API does not need a port forward.")
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            try:
                probe.bind(("127.0.0.1", 8443))
            except OSError:
                raise Stop("Local port 8443 is occupied; stop the existing tunnel first.") from None
        states = self.state_objects()
        require(states["aws"] is not None, "Infrastructure state is missing.")
        values = self.outputs(refreshed=False)
        cluster = self.cluster_endpoint(values)
        instance = values["session_manager_instance_id"]
        online = self.c.aws("ssm", "describe-instance-information", "--filters", f"Key=InstanceIds,Values={instance}")
        require(any(item["InstanceId"] == instance and item["PingStatus"] == "Online"
                    for item in online["InstanceInformationList"]), "The Session Manager instance is not online.")
        parameters = {"host": [cluster["endpoint"].removeprefix("https://")], "portNumber": ["443"],
                      "localPortNumber": ["8443"]}
        path = self.kubeconfig(values, check=False)
        require(self.state_objects() == states, "Infrastructure state changed before opening the private API.")
        with self.c.session(instance, parameters) as process:
            deadline = time.monotonic() + 45
            while True:
                require(process.poll() is None, "Session Manager exited before the private API became ready.")
                try:
                    self.ready(path)
                    break
                except Stop:
                    require(time.monotonic() < deadline, "The private API never became ready through the verified tunnel.")
                    time.sleep(1)
            current_cluster = self.cluster_endpoint(values)
            require(self.state_objects() == states and all(current_cluster[key] == cluster[key]
                    for key in ("arn", "endpoint", "createdAt", "certificateAuthority")),
                    "Infrastructure or EKS identity changed while opening the private API.")
            yield path, process

    def connect(self, ready_file=None):
        with self.private_api_session() as (path, process):
            if ready_file:
                exclusive_file(ready_file, encode({"kubeconfig": str(path), "account": self.e.account,
                                                  "environment": self.e.name}))
            print("Private Kubernetes API is ready. End the session with Ctrl-C.", flush=True)
            try:
                require(process.wait() == 0, "Session Manager exited unexpectedly.")
            except KeyboardInterrupt:
                pass

    def credential_versions(self, names, *, allow_pending=False):
        try:
            return {name: write_aws_secrets.inspect_container(self.c.aws, name, account=self.e.account,
                        region=self.e.region, environment=self.e.name, allow_pending=allow_pending) for name in names}
        except ValueError as error:
            raise Stop(str(error)) from None

    def state_objects(self):
        result = {}
        for root, key in STATE_KEYS.items():
            response = self.c.aws("s3api", "list-object-versions", "--bucket", self.e.bucket, "--prefix", key,
                                  "--expected-bucket-owner", self.e.account)
            require(not response.get("NextToken") and not response.get("IsTruncated"), "State version inventory is incomplete.")
            history = [item for item in response.get("Versions", []) if item["Key"] == key]
            markers = [item for item in response.get("DeleteMarkers", []) if item["Key"] == key]
            versions = [item for item in history if item["IsLatest"]]
            deleted = [item for item in markers if item["IsLatest"]]
            require(not deleted and len(versions) <= 1 and (not (history or markers) or len(versions) == 1),
                    "State object deletion or ambiguous latest version requires recovery.")
            if versions:
                latest = versions[0]
                require(latest.get("VersionId") and latest["VersionId"] != "null" and latest.get("ETag"),
                        "State object has no immutable version identity.")
                result[root] = {"version": latest["VersionId"], "etag": latest["ETag"]}
            else:
                result[root] = None
        return result

    def certificate_state(self):
        arn = self.e.certificate["store_arn"]
        info = self.c.aws("secretsmanager", "describe-secret", "--secret-id", arn)
        require(info.get("ARN") == arn and info.get("Name") == "tls-certificate" and
                not info.get("DeletedDate") and not info.get("RotationEnabled"), "Unexpected independent certificate store.")
        tags = {}
        for tag in info.get("Tags", []):
            require(tag["Key"] not in tags, "Ambiguous certificate registration tag.")
            tags[tag["Key"]] = tag["Value"]
        base = {"Environment": self.e.name, "Hostname": self.e.data["hostname"], "managed-by": "external-secrets"}
        registration = {"ActiveGeneration", "ClusterUID", "ServingSecretUID", "ServingBootstrap"}
        registered = set(tags).intersection(registration)
        require(all(tags.get(key) == value for key, value in base.items()) and
                set(tags) <= set(base) | registration | {"BootstrapIntent"} and
                (not registered or registered == registration), "Unexpected independent certificate registration or environment.")
        response = self.c.aws("secretsmanager", "list-secret-version-ids", "--secret-id", arn, "--include-deprecated")
        require(not response.get("NextToken"), "Incomplete certificate version history.")
        versions = {item["VersionId"]: sorted(item.get("VersionStages") or []) for item in response["Versions"]}
        require(len(versions) == len(response["Versions"]) and
                {key: sorted(value) for key, value in (info.get("VersionIdsToStages") or {}).items() if value} ==
                {key: value for key, value in versions.items() if value}, "Certificate metadata changed during inspection.")
        current = [version for version, labels in versions.items() if "AWSCURRENT" in labels]
        require(len(current) <= 1 and (current or not versions), "Certificate history lacks an unambiguous current version.")
        return {"arn": arn, "tags": tags, "versions": versions, "current": current[0] if current else None}

    def certificate_source(self):
        state = self.certificate_state()
        if self.e.certificate["source"] == "retained" or self.e.certificate.get("current_version"):
            self.verify_certificate()
        else:
            require(state["current"] is None and not state["versions"], "Fresh issuance requires independently verified empty history.")
        return state

    def external_names(self):
        return [name for provider, (name, _) in PROVIDERS.items() if self.e.data["site"].get(provider) is not None]

    def cluster_uid(self, kubeconfig):
        namespace = read_object(self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "namespace", "kube-system", "-o", "json"))
        uid = namespace["metadata"]["uid"]
        require(matches(uid, r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"), "Invalid live cluster UID.")
        return uid

    def candidate_matches(self, root):
        expected = set_aws_revision.patch(self.e.revision, self.e.digests, self.e.validator)["spec"]["source"]
        require(root is not None and root["spec"]["source"]["targetRevision"] == expected["targetRevision"] and
                all(root["spec"]["source"].get("kustomize", {}).get("commonAnnotations", {}).get(key) == value
                    for key, value in expected["kustomize"]["commonAnnotations"].items()),
                "The live root does not select the reviewed immutable candidate.")

    def live_root(self, kubeconfig):
        raw = self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "application", "root-aws",
                         "-n", "argocd", "-o", "json", "--ignore-not-found")
        return read_object(raw) if raw.strip() else None

    def stage_binding(self, stage, before):
        states = self.state_objects()
        evidence = {"states": states}
        if stage not in GITHUB_STAGES:
            values = None
            if states["aws"] is not None:
                values = self.outputs(refreshed=stage not in ("infrastructure", "refresh"),
                                      optional=stage == "infrastructure")
            else:
                require(stage == "infrastructure", "Infrastructure state is missing.")
            if values is not None:
                require(states["aws"] is not None, "Infrastructure outputs have no current state object.")
                cluster = self.cluster_endpoint(values)
                evidence["infrastructure"] = {"outputs_sha256": sha(encode(values)), "publisher": self.publisher,
                    "cluster": {"arn": cluster["arn"], "endpoint": cluster["endpoint"],
                                "created_at": cluster["createdAt"],
                                "ca_sha256": sha(cluster["certificateAuthority"]["data"].encode())}}
            else:
                for root in STATE_KEYS:
                    if states[root] is not None:
                        state = read_object(self.c.tofu(root, "state", "pull"))
                        require(state.get("resources") == [] and state.get("outputs") == {},
                                "Nonempty state has no infrastructure outputs; review recovery separately.")
        if stage == "credentials":
            evidence["credentials"] = self.credential_versions(write_aws_secrets.NAMES)
            evidence["certificate"] = self.certificate_state()
            require(evidence["credentials"] == before, "Credential inventory changed during planning.")
            self.observe_keyrings(evidence["credentials"])
        elif stage == "external-credentials":
            names = [PROVIDERS[EXTERNAL_KINDS[kind]][0] for kind in sorted(self.e.external_kinds())]
            evidence["credentials"] = self.credential_versions(names, allow_pending=True)
            if self.e.retained_identity:
                evidence["retained_identity"] = write_aws_secrets.inspect_container(
                    self.c.aws, "identity-provider-client-secret", account=self.e.account, region=self.e.region,
                    environment=self.e.name, retained_arn=self.e.retained_identity)
        elif stage in (*CLOSED_STAGES, "cluster", "deployment"):
            credentials = self.credential_versions((*write_aws_secrets.NAMES, *self.external_names()))
            require(all(value["current"] for value in credentials.values()), "Required credentials changed or are missing.")
            evidence["credentials"] = credentials
            evidence["certificate"] = self.certificate_state()
            if stage == "cluster-closed" and self.e.certificate.get("legacy_cluster_uid") and not evidence["certificate"]["tags"].get("ActiveGeneration"):
                evidence["legacy_migration"] = self.legacy_migration_evidence(before, evidence["certificate"], allow_live=True)
            if stage == "certificate-registration" and self.legacy_registration_target(before, evidence["certificate"]):
                evidence["legacy_migration"] = self.legacy_migration_evidence(before, evidence["certificate"])
            if stage in ("certificate-issuance", "certificate-first-use", "certificate-ready", "cluster", "deployment"):
                evidence["registration"] = self.certificate_registration(before, ready=stage in ("cluster", "deployment"),
                                                                     confirm_intent=stage != "certificate-ready")
                if stage in ("certificate-issuance", "certificate-first-use", "certificate-ready"):
                    self.check_issuance_source(stage, evidence["registration"])
                if stage == "certificate-issuance":
                    issuer = self.live_certificate_identity(before)
                    if issuer is None:
                        # Issuance can change the private target immediately after apply.
                        evidence["bootstrap_sha256"] = self.certificate_bootstrap("certificate-registration", before)["plan_sha256"]
                    else:
                        require(issuer["secret_name"] == "trove-main-tls-issued", "Unexpected issuance writer.")
                        evidence["issuer"] = issuer
                        if self.e.certificate["source"] == "retained":
                            self.verify_certificate(before)
            self.observe_keyrings(credentials)
            evidence["cluster_uid"] = self.cluster_uid(before)
            live = self.live_root(before)
            evidence["root"] = None if live is None else {
                "uid": live["metadata"]["uid"], "source": root_source(live),
            }
        require(self.state_objects() == states, "Remote state changed while collecting prerequisites.")
        return evidence

    def runtime_verifier_available(self):
        require(RUNTIME_PLAN.is_file() and not RUNTIME_PLAN.is_symlink(),
                "The reviewed AWS runtime plan verifier is unavailable.")
        self.c.run("git", "ls-files", "--error-unmatch", "--", str(RUNTIME_PLAN))

    def runtime_plan(self, raw, stage):
        """Both ordinary setup and refresh use the same runtime lifecycle verifier."""
        self.runtime_verifier_available()
        document = read_object(raw)
        lifecycle = self.e.data["runtime_lifecycle"]
        for name, expected in lifecycle.items():
            change = document["output_changes"][name]
            previous = change.get("before")
            require(document["variables"][name]["value"] is expected and
                    document["planned_values"]["outputs"][name]["value"] is expected and
                    change.get("after") is expected and change.get("after_unknown") is False,
                    "The planned runtime lifecycle differs from the reviewed descriptor.")
            require(previous is expected or (stage == "infrastructure" and previous is None),
                    "Setup or refresh cannot change the previously applied runtime lifecycle flags.")
        policy = self.e.data["recovery_policy"]
        policy_change = document["output_changes"]["recovery_policy"]
        require(document["variables"]["recovery_policy"]["value"] == policy and
                document["planned_values"]["outputs"]["recovery_policy"]["value"] == policy and
                policy_change["after"] == policy and policy_change.get("after_unknown") is False and
                (policy_change["before"] == policy or stage == "infrastructure" and policy_change["before"] is None),
                "Setup or refresh cannot alter the applied recovery policy.")
        require((stage == "refresh") == (not document.get("resource_changes")),
                "The saved AWS plan does not match the selected refresh mode.")
        self.c.run(sys.executable, "-I", "-B", str(RUNTIME_PLAN), "--mode", "setup", stdin=raw)

    def archive_path(self, plan):
        resources = [item for item in plan.get("resource_changes", [])
                     if re.fullmatch(r"aws_lambda_function\.deploy(?:\[0\])?", item["address"])]
        require(len(resources) == 1, "Infrastructure setup must include the reviewed deployment Lambda.")
        change = resources[0]["change"]
        values, unknown = change.get("after"), change.get("after_unknown", {})
        require(isinstance(values, dict) and isinstance(unknown, dict) and
                not unknown.get("source_code_hash") and not unknown.get("filename"),
                "The deployment Lambda archive is unknown.")
        directory = INFRA / "terraform/aws"
        require(text_value(values.get("filename")) and text_value(values.get("source_code_hash")),
                "The deployment Lambda archive identity is missing.")
        filename = (directory / values["filename"]).resolve()
        expected = directory / LAMBDA_ARCHIVE
        require(filename == expected.resolve() and not expected.is_symlink() and not expected.parent.is_symlink(),
                "Unexpected deployment Lambda archive path.")
        return expected, values["source_code_hash"]

    def reviewed_archive(self, plan, record, *, restore=False):
        filename, expected = self.archive_path(plan)
        copy = record / "deploy-function.zip"
        if not restore:
            data = filename.read_bytes()
            require(base64.b64encode(hashlib.sha256(data).digest()).decode() == expected,
                    "Deployment Lambda archive differs from the planned source hash.")
            exclusive_file(copy, data)
        else:
            data = copy.read_bytes()
            require(base64.b64encode(hashlib.sha256(data).digest()).decode() == expected,
                    "Reviewed deployment Lambda archive differs from the planned source hash.")
            with tempfile.NamedTemporaryFile(dir=filename.parent, delete=False) as output:
                output.write(data)
                replacement = Path(output.name)
            os.replace(replacement, filename)
            require(base64.b64encode(hashlib.sha256(filename.read_bytes()).digest()).decode() == expected,
                    "Deployment Lambda archive changed immediately before apply.")
        return sha(data)

    def custody_paths(self, name):
        marker = self.e.ledger() / f"custody-{name}"
        return marker, marker.with_name(marker.name + "-write-started"), marker.with_name(marker.name + "-confirmed")

    def observe_keyrings(self, versions):
        for name in write_aws_secrets.KEYRINGS:
            marker, writing, confirmed = self.custody_paths(name)
            current = versions[name]["current"]
            arn = versions[name]["arn"]
            if self.e.data["credential_mode"] == "adopt":
                require(current, "Retained keyring is missing; restore identity custody.")
                require(self.e.custody_record["keyrings"][name] == {"arn": arn, "version": current},
                        "Existing keyring differs from the independently pinned retained custody.")
                continue
            require(not any(path.is_symlink() for path in (marker, writing, confirmed)), "Unexpected keyring custody marker link.")
            reservation = read_object(marker.read_bytes()) if marker.exists() else None
            token = write_aws_secrets.initialization_token(arn)
            identity = {"arn": arn, "token": token}
            if current:
                require(reservation is not None and reservation.get("phase") == "reserved" and
                        all(reservation.get(key) == value for key, value in identity.items()),
                        "Existing keyring is not from this fresh setup ledger; use independently verified retained custody.")
                require(current == token and versions[name]["versions"] == {token: ["AWSCURRENT"]} and writing.exists(),
                        "A reserved keyring differs from its recorded first write; recover explicitly.")
                write = read_object(writing.read_bytes())
                require(write.get("phase") == "write-started" and all(write.get(key) == value for key, value in identity.items()) and
                        matches(write.get("record_id"), r"[0-9a-f]{32}") and matches(write.get("approval"), r"[0-9a-f]{64}"),
                        "Keyring first-write evidence is inconsistent.")
                attempt = self.e.ledger() / f"attempt-{write['record_id']}-{name}"
                used = self.e.ledger() / f"used-{write['record_id']}"
                require(all(path.is_file() and not path.is_symlink() for path in (attempt, used)) and
                        read_object(attempt.read_bytes()) == dict(write, phase="reserved") and
                        read_object(used.read_bytes()) == {"approval": write["approval"]},
                        "Keyring first write does not match its consumed approval.")
                expected = dict(write, phase="confirmed", current=current)
                if confirmed.exists():
                    require(read_object(confirmed.read_bytes()) == expected, "Keyring confirmation differs from its recorded first write.")
                else:
                    exclusive_file(confirmed, encode(expected))
                continue
            require(not writing.exists() and not confirmed.exists() and not versions[name]["versions"] and
                    (reservation is None or reservation.get("phase") == "reserved" and
                     all(reservation.get(key) == value for key, value in identity.items())),
                    "Retained or previously written keyring is missing; restore identity custody.")
            # A reservation with no write-started evidence is safe to resume under a fresh
            # approval only while this exact container is still genuinely empty.

    def apply_generated_credentials(self, metadata, record, approval, used, before):
        inventory = record / "approved-credentials.json"
        body = inventory.read_bytes()
        approved = read_object(body)
        expected_missing = [name for name in write_aws_secrets.NAMES if before[name]["current"] is None]
        require(sha(body) == metadata["inventory_sha256"] and approved == {
            "versions": before, "generate": expected_missing, "credential_mode": self.e.data["credential_mode"]},
            "The exact approved generated credential inventory changed.")
        require(self.e.data["credential_mode"] == "initialize" or not set(expected_missing).intersection(write_aws_secrets.KEYRINGS),
                "Retained keyrings cannot be generated.")
        def check_approval():
            identifier = metadata["record_id"]
            ledger = self.e.ledger()
            require(metadata["stage"] == "credentials" and metadata["record_path"] == str(record.resolve()) and
                    used == ledger / f"used-{identifier}" and
                    read_object((ledger / f"issued-{identifier}").read_bytes()) ==
                    {"approval": approval, "path": str(record.resolve())} and
                    read_object(used.read_bytes()) == {"approval": approval} and
                    (record / "apply-started").exists() and sha((record / "approval.json").read_bytes()) == approval,
                    "Credential setup requires the consumed, exact environment approval.")
            self.e.binding()
            require(self.state_objects() == metadata["prerequisites"]["states"] and
                    self.certificate_state() == metadata["prerequisites"]["certificate"],
                    "Infrastructure or certificate registration changed during credential setup.")

        def reserve_keyring(name, snapshot, token):
            check_approval()
            self.runtime_check("credentials", self.runtime_path("credentials"))
            self.observe_keyrings(self.credential_versions(write_aws_secrets.KEYRINGS))
            marker, writing, confirmed = self.custody_paths(name)
            require(not writing.exists() and not confirmed.exists(), "The keyring has already reached its first write.")
            identity = {"arn": snapshot["arn"], "token": token}
            attempt = dict(identity, phase="reserved", record_id=metadata["record_id"], approval=approval)
            if not marker.exists():
                exclusive_file(marker, encode(attempt))
            else:
                existing = read_object(marker.read_bytes())
                require(existing.get("phase") == "reserved" and all(existing.get(key) == value for key, value in identity.items()),
                        "The keyring reservation belongs to a different credential container.")
            exclusive_file(self.e.ledger() / f"attempt-{metadata['record_id']}-{name}", encode(attempt))

        def start_keyring_write(name, snapshot, token):
            check_approval()
            marker, writing, confirmed = self.custody_paths(name)
            reserved = read_object(marker.read_bytes())
            require(not confirmed.exists() and reserved["arn"] == snapshot["arn"] and reserved["token"] == token and
                    self.credential_versions((name,))[name] == snapshot, "The reserved keyring changed before its first write.")
            exclusive_file(writing, encode({"phase": "write-started", "arn": snapshot["arn"], "token": token,
                                           "record_id": metadata["record_id"], "approval": approval}))

        check_approval()
        require(self.credential_versions(write_aws_secrets.NAMES) == before, "Approved credential versions changed.")
        for name in write_aws_secrets.NAMES:
            snapshot = before[name]
            if name not in expected_missing:
                require(self.credential_versions((name,))[name] == snapshot, f"{name}: existing credential changed.")
                continue
            check_approval()
            final = write_aws_secrets.initialize_approved(
                self.c.aws, name, snapshot, account=self.e.account, region=self.e.region, environment=self.e.name,
                before_generate=reserve_keyring, before_write=start_keyring_write)
            if name in write_aws_secrets.KEYRINGS:
                _, writing, confirmed = self.custody_paths(name)
                evidence = read_object(writing.read_bytes())
                require(evidence["token"] == final["current"] and evidence["arn"] == final["arn"],
                        "Keyring confirmation differs from its first write.")
                exclusive_file(confirmed, encode(dict(evidence, phase="confirmed", current=final["current"])))
        after = self.credential_versions(write_aws_secrets.NAMES)
        require(all(value["current"] for value in after.values()) and
                all(after[name] == value for name, value in before.items() if value["current"]),
                "Generated credentials are missing or existing values changed.")
        self.observe_keyrings(after)

    def runtime_check(self, stage, kubeconfig=None, *, phase="prepare", first_use_job_uid=None):
        """Run the independently reviewed read-only runtime check and bind concrete live evidence."""
        if phase == "prepare":
            return self.checked_runtime(stage, kubeconfig, phase=phase, first_use_job_uid=first_use_job_uid)
        try:
            return self.checked_runtime(stage, kubeconfig, phase=phase, first_use_job_uid=first_use_job_uid)
        except (Stop, OSError, ValueError, LookupError, TypeError) as error:
            reason = str(error) if isinstance(error, Stop) else INVALID
            raise Stop(reason + ("\n" if "\n" in reason else " ") + f"The change of {stage} is applied; AWS.md, Planning and "
                       "Applying, describes how to complete the stage.") from error

    def checked_runtime(self, stage, kubeconfig, *, phase, first_use_job_uid):
        require(not self.e.data["runtime_lifecycle"]["runtime_access_fenced"],
                "Ordinary setup is blocked by the runtime access fence; independent closed recovery is required.")
        if kubeconfig and stage not in CLUSTER_STAGES and self.e.private_api:
            try:
                self.ready(kubeconfig)
            except Stop:
                approval = sha(encode(dict(self.e.binding(), action="connect-private-api")))
                approve_interactively(f"Open a temporary private Kubernetes API session for {self.e.account} / "
                                      f"{self.e.name} / {self.e.region} / {self.e.data['hostname']}; "
                                      f"identity custody {self.e.data['credential_mode']}.", approval)
                with self.private_api_session() as (path, _):
                    require(path == kubeconfig, "Private Kubernetes API configuration changed.")
                    return self.observe_runtime(stage, kubeconfig, phase=phase, first_use_job_uid=first_use_job_uid)
        return self.observe_runtime(stage, kubeconfig, phase=phase, first_use_job_uid=first_use_job_uid)

    def observe_runtime(self, stage, kubeconfig, *, phase, first_use_job_uid):
        """Observe until the check passes, a refusal is final or the limit is reached.

        After an apply every state that can still settle is observed again. Before one, only a running publisher or base backup is."""
        waits, limit = (Settling, SETTLE_LIMIT) if phase == "verify" else (Running, PUBLISHER_LIMIT)
        start, shown = self.clock.monotonic(), None
        while True:
            try:
                return self.runtime_observation(stage, kubeconfig, phase=phase, first_use_job_uid=first_use_job_uid)
            except waits as error:
                elapsed = self.clock.monotonic() - start
                if elapsed >= limit:
                    raise Stop(f"{stage} did not settle within {limit // 60} minutes. Last reason: {error}") from None
                # The report of a failed sync appears once and stays short while it is the same.
                reason = str(error)
                print(f"Waiting for {stage}, {elapsed:.0f} of {limit} s: {reason.splitlines()[0] if reason == shown else reason}", flush=True)
                shown = reason
                self.clock.sleep(min(SETTLE_INTERVAL, limit - elapsed))

    def observer(self, stage, phase, *args):
        """Run the reviewed observer and return its evidence. Its refusals keep their kind."""
        require(RUNTIME_CHECK.is_file() and not RUNTIME_CHECK.is_symlink(),
                "TLS registration and runtime fencing integration is unavailable; stop before activation.")
        self.c.run("git", "ls-files", "--error-unmatch", "--", str(RUNTIME_CHECK))
        self.e.binding()
        try:
            answer = read_object(self.c.run(sys.executable, str(RUNTIME_CHECK), "--descriptor", str(self.e.path), "--stage", stage,
                                            "--phase", phase, *args, timeout=OBSERVATION_LIMIT))
        except CommandFailed as error:
            kind = {kind.code: kind for kind in (Stop, Settling, Running)}.get(error.returncode, Stop)
            raise kind("\n".join(refusals(error.diagnostic)) or str(error)) from None
        expected = {"schema_version": 2, "account": self.e.account, "environment": self.e.name,
                    "region": self.e.region, "hostname": self.e.data["hostname"], "stage": stage, "phase": phase,
                    "candidate_sha256": self.e.data["candidate_sha256"]}
        require(set(answer) == set(expected) | {"evidence"} and all(answer.get(key) == value and
                type(answer[key]) is type(value) for key, value in expected.items()), "Runtime check identity differs.")
        return answer["evidence"]

    def runtime_observation(self, stage, kubeconfig, *, phase, first_use_job_uid):
        args = []
        submitted = stage == "certificate-first-use" and phase == "verify"
        require(matches(first_use_job_uid, UID) if submitted else first_use_job_uid is None,
                "First-use verification requires the exact submitted Job UID.")
        if submitted:
            require(self.e.certificate.get("first_use_job_uid", first_use_job_uid) == first_use_job_uid,
                    "Submitted first-use Job UID differs from the descriptor pin.")
            args.extend(("--first-use-job-uid", first_use_job_uid))
        if self.resume_intent and phase == "prepare":
            validate_resume_intent(stage, self.resume_intent)
            args.extend(("--resume-intent", self.resume_intent))
        cluster_stage = stage in CLUSTER_STAGES
        if cluster_stage:
            require(kubeconfig is not None, "Cluster stage requires its scoped Kubernetes configuration.")
            args.extend(("--kubeconfig", str(kubeconfig)))
        elif kubeconfig:
            require(kubeconfig == self.e.work / "kubeconfig.json", "Unexpected scoped kubeconfig for runtime observation.")
        evidence = self.observer(stage, phase, *args)
        required = {"states", "runtime_lifecycle", "certificate"}
        if stage in ("credentials", *CLOSED_STAGES, "cluster", "deployment"):
            required.add("custody_evidence_sha256")
        if stage in ("cluster", "deployment"):
            if stage == "deployment" or self.e.activation_record is not None:
                required.add("activation_evidence_sha256")
            if self.e.data["recovery_policy"]["mode"] == "bounded":
                required.add("barman_sha256")
                require(matches(evidence.get("barman_sha256"), r"[0-9a-f]{64}"), "Missing Barman observation digest.")
        if cluster_stage:
            required.update(("cluster_uid", "consumer_gate"))
            if stage != "argocd":
                required.add("root_uid")
        legacy = self.e.certificate.get("legacy_cluster_uid") and (
            stage == "certificate-registration" or stage == "cluster-closed" and
            "ActiveGeneration" not in evidence["certificate"]["tags"])
        if legacy:
            required.add("legacy_migration")
        fields(evidence, required)
        require(evidence["states"] == self.state_objects() and evidence["certificate"] == self.certificate_state(),
                "Runtime check state or certificate evidence changed.")
        if self.resume_intent and phase == "prepare":
            require(evidence["certificate"]["tags"].get("BootstrapIntent") == self.resume_intent,
                    "Runtime observation does not confirm the exact pending bootstrap intent.")
        lifecycle = evidence["runtime_lifecycle"]
        require(lifecycle == self.e.data["runtime_lifecycle"] or lifecycle is None and
                stage == "infrastructure" and phase == "prepare" and kubeconfig is None and evidence["states"]["aws"] is None,
                "Runtime lifecycle evidence differs from reviewed setup.")
        if "custody_evidence_sha256" in required:
            require(evidence["custody_evidence_sha256"] == self.e.evidence("custody")[1], "Identity custody evidence differs.")
        if "activation_evidence_sha256" in required:
            require(evidence["activation_evidence_sha256"] == self.e.evidence("activation")[1] and
                    self.e.activation_record is not None, "Activation evidence differs.")
        if cluster_stage:
            require(evidence["cluster_uid"] == self.cluster_uid(kubeconfig), "Runtime check cluster UID changed.")
            if legacy:
                require(evidence["legacy_migration"] == self.legacy_migration_evidence(
                    kubeconfig, evidence["certificate"], allow_live=stage == "cluster-closed" and phase == "prepare"),
                    "Runtime legacy migration verification differs.")
            if "root_uid" in evidence:
                root = self.live_root(kubeconfig)
                require(evidence["root_uid"] == (root["metadata"]["uid"] if root else None), "Runtime check root UID changed.")
            gates = {"ready"} if stage == "deployment" else {"closed"}
            if stage == "cluster":
                # Without activation evidence the consumers open internally, where the databases are reconciled and verified.
                public = self.e.activation_record is not None
                disposable = self.e.data["recovery_policy"]["mode"] == "disposable"
                gates = ({"ready"} if public else {"internal"}) if phase == "verify" else (
                    {"internal"} | ({"ready"} if public else set()) | ({"closed"} if disposable or not public else set()))
            require(evidence["consumer_gate"] in gates, "The consumer gate is not in the required state. The first cluster stage "
                    "runs without activation evidence and opens no public access; the next one requires the evidence.")
            if stage == "certificate-issuance":
                registration = self.certificate_registration(kubeconfig)
                require(registration == evidence["certificate"], "Certificate registration changed during issuance verification.")
                self.check_issuance_source(stage, registration)
        return evidence

    def checked_tool(self, name):
        path = TOOLS / name
        require(path.is_file() and not path.is_symlink(), f"Reviewed {name} integration is pending.")
        self.c.run("git", "ls-files", "--error-unmatch", "--", str(path))
        return path

    def verified_leaf(self, version, kubeconfig=None, *target):
        """The leaf fingerprint of this current version. With a kubeconfig, the serving Secret and the registration match it too."""
        roots, _ = self.e.evidence("trust_roots")
        tool = self.checked_tool("verify_aws_certificate.py")
        env = self.c.env
        if kubeconfig:
            env = dict(env, KUBECONFIG=str(kubeconfig))
            target = target or ("--publisher-role-id", self.publisher_id())
        else:
            target = ("--stored-only",)
        result = self.c.run(sys.executable, "-B", str(tool), "--environment", self.e.name, "--arn", self.e.certificate["store_arn"],
                            "--version", version, "--hostname", self.e.data["hostname"], "--trust-roots", str(roots), *target,
                            env=env).decode().strip()
        scope = "Matching stored and serving certificates" if kubeconfig else "Stored certificate"
        prefix = f"{scope}, version {version}, leaf SHA-256 "
        leaf = result.removeprefix(prefix)
        require(result.startswith(prefix) and matches(leaf, r"[0-9a-f]{64}"), "Certificate verification differs from approved evidence.")
        return leaf

    def verify_certificate(self, kubeconfig=None, *, legacy=False):
        certificate = self.e.certificate
        require(not legacy or kubeconfig is not None, "Legacy migration requires the pinned serving target.")
        version, leaf = certificate.get("current_version"), certificate.get("leaf_sha256")
        require(version and leaf and self.certificate_state()["current"] == version,
                "Independently verified current certificate version and fingerprint are pending.")
        target = ()
        if legacy:
            uid = certificate.get("legacy_cluster_uid")
            require(uid and uid == self.cluster_uid(kubeconfig) and
                    certificate["legacy_serving_secret_uid"] == self.serving_uid(kubeconfig),
                    "Legacy migration cluster or serving Secret UID differs.")
            target = ("--legacy-migration", "--cluster-uid", uid)
        require(self.verified_leaf(version, kubeconfig, *target) == leaf, "Certificate verification differs from approved evidence.")
        if legacy:
            require(uid == self.cluster_uid(kubeconfig) and certificate["legacy_serving_secret_uid"] == self.serving_uid(kubeconfig),
                    "Legacy migration target changed during verification.")

    def require_no_unfinished_reset(self, advice):
        unfinished = [path.parent.name for path in self.e.work.glob("reset-*/procedure.json") if not read_object(path.read_bytes()).get("finished")]
        require(not unfinished, "A reset is unfinished: " + ", ".join(unfinished) + ". " + advice)

    def record(self, data, path, activation, approval, done):
        """Review a descriptor change with its new activation record, or write both after the approval of exactly this change.

        The earlier record stays, so that an interrupted command leaves the descriptor valid. An existing record is never replaced;
        one with exactly these bytes is what an interrupted command left."""
        e = self.e
        if activation is not None:
            def identical():
                return not path.is_symlink() and path.is_file() and path.read_bytes() == activation
            different = f"{path} exists with another content. Inspect it, and move it away before you repeat the command."
            require(not os.path.lexists(path) or identical(), different)
            data = data | {"activation_evidence": {"path": os.path.relpath(path, e.path.parent), "sha256": sha(activation)}}
            for name in ("path", "sha256"):
                print(f"activation_evidence.{name}: {e.data['activation_evidence'][name]} -> {data['activation_evidence'][name]}")
        descriptor = (json.dumps(data, indent=2, ensure_ascii=False, allow_nan=False) + "\n").encode()
        digest = sha(encode({"before": e.binding(), "descriptor": sha(descriptor)}))
        if approval is None:
            print(f"The descriptor and the activation evidence are unchanged. To write this change, repeat the command with\n  --approve {digest}")
            return
        require(approval == digest, "The approval does not match this change. Repeat the command without --approve to review it.")
        if activation is not None:
            try:
                exclusive_file(path, activation)
            except FileExistsError:
                require(identical(), different)
        replace_file(e.path, descriptor)
        Environment(e.path)
        print(done)

    def record_renewal(self, approval=None):
        """Name the renewed certificate in the descriptor and its activation record. AWS and the cluster stay unchanged."""
        e, old = self.e, self.e.certificate
        self.require_no_unfinished_reset("AWS.md, Renewal During a Reset, describes how to continue.")
        kubeconfig = self.kubeconfig(self.outputs())
        state = self.certificate_state()
        require(state["current"], "The certificate store holds no current version.")
        require(state["tags"].get("ActiveGeneration") == old["generation"], "The registration names another generation than the descriptor.")
        former = e.activation_record["certificate"] if e.activation_record is not None else None
        require(former is None or all(activation_certificate(old, state)[key] == former[key] for key in ("cluster_uid", "serving_secret_uid")),
                "The registration names another cluster or serving Secret than the activation record, so this is not a renewal.")
        settled_history(state["versions"])
        # The verifier compares the registration, both live UIDs, the serving Secret and its annotations with this version.
        leaf = self.verified_leaf(state["current"], kubeconfig)
        require(self.certificate_state() == state, "The certificate store changed during the verification. Repeat the command.")
        certificate = old | {"current_version": state["current"], "leaf_sha256": leaf}
        if certificate == old:
            print("The descriptor names the current certificate. Nothing to record.")
            return
        require(state["current"] != old.get("current_version"),
                "The current version is the pinned one, but its certificate has another fingerprint. A stored version never changes, "
                "so the descriptor or the store is wrong.")
        previous = next((version for version, labels in state["versions"].items() if "AWSPREVIOUS" in labels), None)
        require(previous is not None and previous == old.get("current_version"),
                f"The previous version of the store is {previous or 'missing'}, but the descriptor names {old.get('current_version')}. "
                "Only the renewal that directly follows the pinned version can be recorded.")
        for name in ("current_version", "leaf_sha256"):
            print(f"certificate.{name}: {old.get(name)} -> {certificate[name]}")
        activation, path = None, None
        if e.activation_record is not None:
            activation = encode(e.activation_record | {"certificate": activation_certificate(certificate, state)})
            path = e.evidence("activation")[0].with_name(f"activation-{state['current']}.json")
        self.record(e.data | {"certificate": certificate}, path, activation, approval, "The descriptor names the renewed certificate.")

    def record_deployment(self, candidate, approval=None):
        """Name the candidate that a deployment brought to the site in the descriptor and its activation record. AWS and the cluster stay unchanged."""
        e, old = self.e, self.e.certificate
        self.require_no_unfinished_reset("The reset records its candidate itself.")
        require(e.activation_record is not None, "The descriptor has no activation evidence. A deployment is recorded only after the activation.")
        candidate = candidate.resolve()
        digest = sha(candidate.read_bytes())
        if digest == e.data["candidate_sha256"]:
            print("The descriptor names this candidate. Nothing to record.")
            return
        data = e.data | {"candidate": os.path.relpath(candidate, e.path.parent), "candidate_sha256": digest}
        if old["source"] == "first-use":
            # The evidence of the first publication belongs to the candidate that ran it. The certificate stays registered.
            data["certificate"] = {key: old[key] for key in ("store_arn", "generation", "trust_roots", "current_version", "leaf_sha256")} | {
                "source": "retained"}
        # The complete validation of a descriptor, without the activation record, which is written only after the approval.
        trial = e.path.with_name(f".{e.path.name}.{uuid.uuid4().hex}")
        try:
            exclusive_file(trial, encode({key: value for key, value in data.items() if key != "activation_evidence"}))
            running = Setup(Environment(trial), self.c)
        finally:
            trial.unlink(missing_ok=True)
        running.source()
        root = self.live_root(self.kubeconfig(self.outputs()))
        running.candidate_matches(root)
        # The evidence of a finished deployment that the release workflow requires: the compared and operated source is the candidate,
        # the sync succeeded at its revision, and the root with its children is synced and healthy.
        try:
            deploy_function.confirm(root, set_aws_revision.patch(running.e.revision, running.e.digests, running.e.validator))
        except (deploy_function.Refused, set_aws_revision.Held):
            raise Stop("Argo CD has not synchronized root-aws with this candidate. "
                       "Repeat the command after the deployment has finished.") from None
        activation = encode(e.activation_record | {"candidate_sha256": digest})
        print(f"Revision of the candidate: {e.revision} -> {running.e.revision}")
        for name in ("candidate", "candidate_sha256"):
            print(f"{name}: {e.data[name]} -> {data[name]}")
        if data["certificate"] != old:
            print("certificate.source: first-use -> retained, without " + ", ".join(sorted(old.keys() - data["certificate"].keys())))
            print(f"The completed Job {old['first_use_job']} runs the earlier candidate. Delete it before the next stage.")
        path = e.evidence("activation")[0].with_name(f"activation-{sha(activation)}.json")
        self.record(data, path, activation, approval, "The descriptor names the running candidate.")

    def serving_uid(self, kubeconfig):
        uid = self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "secret", "trove-main-tls-secret",
                         "-n", "trove", "-o", "jsonpath={.metadata.uid}", "--ignore-not-found").decode().strip()
        require(not uid or matches(uid, UID), "Invalid live serving Secret UID.")
        return uid or None

    def legacy_registration_target(self, kubeconfig, state):
        certificate = self.e.certificate
        if certificate["source"] != "retained":
            return None
        intent = state["tags"].get("BootstrapIntent", "")
        pending_legacy = intent.startswith("legacy:")
        registered = "ActiveGeneration" in state["tags"]
        if registered and not pending_legacy and "legacy_cluster_uid" not in certificate:
            return None
        serving = self.serving_uid(kubeconfig)
        if not (serving or pending_legacy or "legacy_cluster_uid" in certificate):
            return None
        # A retained import with a previously absent target may already have seeded it.
        if intent.startswith("retained:") and "legacy_cluster_uid" not in certificate:
            return None
        require(certificate.get("legacy_cluster_uid") == self.cluster_uid(kubeconfig) and
                serving and certificate.get("legacy_serving_secret_uid") == serving and
                (not pending_legacy or intent.split(":")[1] == serving),
                "Legacy registration requires independently pinned live cluster and serving Secret UIDs.")
        return serving

    def live_certificate_identity(self, kubeconfig):
        raw = self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "certificate",
                         "trove-main-tls-cert", "-n", "trove", "-o", "json", "--ignore-not-found")
        if not raw.strip():
            return None
        return self.certificate_identity(read_object(raw))

    @staticmethod
    def certificate_identity(item):
        meta = item["metadata"]
        require(item.get("apiVersion") == "cert-manager.io/v1" and item.get("kind") == "Certificate" and
                meta.get("namespace") == "trove" and meta.get("name") == "trove-main-tls-cert" and
                matches(meta.get("uid"), UID) and not meta.get("deletionTimestamp"),
                "Unexpected live Certificate identity.")
        return {"uid": meta["uid"], "spec_sha256": sha(encode(item["spec"])), "secret_name": item["spec"]["secretName"]}

    def legacy_pair_identity(self, kubeconfig, state):
        serving = self.legacy_registration_target(kubeconfig, state)
        require(serving, "Legacy migration requires the independently pinned serving target.")
        cert = self.e.certificate
        require(state["arn"] == cert["store_arn"] and state["current"] == cert["current_version"],
                "Legacy migration retained certificate version changed.")
        return {"account": self.e.account, "environment": self.e.name, "region": self.e.region,
                "hostname": self.e.data["hostname"], "cluster_uid": cert["legacy_cluster_uid"],
                "serving_secret_uid": serving, "arn": state["arn"], "version": state["current"],
                "leaf_sha256": cert["leaf_sha256"], "generation": cert["generation"],
                "trust_roots_sha256": self.e.evidence("trust_roots")[1]}

    def verify_legacy_before_disarm(self, kubeconfig, state):
        pair = self.legacy_pair_identity(kubeconfig, state)
        identity = self.live_certificate_identity(kubeconfig)
        require(identity and identity["secret_name"] == "trove-main-tls-secret" and
                not state["tags"].get("ActiveGeneration") and not state["tags"].get("BootstrapIntent"),
                "Pre-disarm verification requires the live unregistered legacy Certificate.")
        self.verify_certificate(kubeconfig, legacy=True)
        require(self.live_certificate_identity(kubeconfig) == identity and self.certificate_state() == state and
                self.legacy_pair_identity(kubeconfig, state) == pair,
                "Legacy Certificate or target changed during verification.")
        return {"pair": pair, "certificate": identity}

    def legacy_receipt_path(self):
        cert = self.e.certificate
        ledger = GLOBAL_ROOT / f"{self.e.account}-{self.e.name}"
        return ledger / f"legacy-disarm-{cert['legacy_cluster_uid']}-{cert['legacy_serving_secret_uid']}"

    def validate_legacy_receipt(self, raw, pair):
        metadata = read_object(raw)
        record_id, approval = metadata.get("record_id"), sha(raw)
        require(matches(record_id, r"[0-9a-f]{32}") and metadata.get("stage") == "cluster-closed",
                "Legacy disarm receipt has no exact closed-stage approval.")
        ledger = self.legacy_receipt_path().parent
        issued, used = ledger / f"issued-{record_id}", ledger / f"used-{record_id}"
        require(not issued.is_symlink() and not used.is_symlink() and issued.is_file() and used.is_file() and
                read_object(issued.read_bytes()) == {"approval": approval, "path": metadata["record_path"]} and
                read_object(used.read_bytes()) == {"approval": approval},
                "Legacy disarm receipt differs from its consumed approval.")
        proof = metadata["prerequisites"].get("legacy_migration")
        require(isinstance(proof, dict) and proof.get("pair") == pair and
                metadata["runtime_evidence"].get("legacy_migration") == proof and
                all(metadata.get(key) == pair[key] for key in ("account", "environment", "region")),
                "Legacy disarm receipt differs from the verified environment or retained pair.")
        for evidence in (metadata["prerequisites"], metadata["runtime_evidence"]):
            store = evidence["certificate"]
            require(evidence["cluster_uid"] == pair["cluster_uid"] and store["arn"] == pair["arn"] and
                    store["current"] == pair["version"] and not store["tags"].get("ActiveGeneration") and
                    not store["tags"].get("BootstrapIntent"), "Legacy disarm approval did not verify the unregistered pair.")
        identity = proof.get("certificate")
        require(isinstance(identity, dict) and matches(identity.get("uid"), UID) and
                matches(identity.get("spec_sha256"), r"[0-9a-f]{64}") and
                identity.get("secret_name") == "trove-main-tls-secret", "Legacy disarm receipt has no verified Certificate identity.")
        return {"receipt_sha256": approval}

    def legacy_migration_evidence(self, kubeconfig, state, *, allow_live=False):
        if allow_live and self.live_certificate_identity(kubeconfig) is not None:
            return self.verify_legacy_before_disarm(kubeconfig, state)
        require(self.live_certificate_identity(kubeconfig) is None, "Legacy Certificate writer must be disarmed.")
        path = self.legacy_receipt_path()
        require(not path.is_symlink() and path.is_file(), "Missing verified legacy disarm receipt.")
        receipt = self.validate_legacy_receipt(path.read_bytes(), self.legacy_pair_identity(kubeconfig, state))
        if allow_live:
            plan = self.certificate_bootstrap("certificate-registration", kubeconfig, legacy_receipt=receipt)
            receipt["bootstrap_sha256"] = plan["plan_sha256"]
        return receipt

    def persist_legacy_receipt(self, record, metadata, approval, kubeconfig):
        proof = metadata["prerequisites"].get("legacy_migration", {})
        if "certificate" not in proof:
            return
        raw = (record / "approval.json").read_bytes()
        require(sha(raw) == approval and read_object(raw) == metadata and
                self.verify_legacy_before_disarm(kubeconfig, self.certificate_state()) == proof,
                "Legacy verification changed before disarm.")
        self.validate_legacy_receipt(raw, proof["pair"])
        path = self.legacy_receipt_path()
        if path.exists():
            # An identical pre-disarm retry retains the original consumed approval.
            require(not path.is_symlink(), "Unexpected legacy disarm receipt link.")
            previous = path.read_bytes()
            self.validate_legacy_receipt(previous, proof["pair"])
            require(read_object(previous)["prerequisites"]["legacy_migration"] == proof,
                    "Existing legacy disarm receipt differs from the freshly verified Certificate.")
        else:
            exclusive_file(path, raw)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)

    def certificate_registration(self, kubeconfig, *, ready=False, confirm_intent=True):
        state = self.certificate_state()
        uid = self.cluster_uid(kubeconfig)
        serving_uid = self.serving_uid(kubeconfig)
        generation = self.e.certificate["generation"]
        bootstrap = state["tags"].get("ServingBootstrap")
        expected = {"ActiveGeneration": generation, "ClusterUID": uid, "ServingSecretUID": serving_uid}
        if confirm_intent or ready:
            expected["BootstrapIntent"] = f"registered:{generation}:{uid}:{serving_uid}:{bootstrap}"
        require(matches(serving_uid, r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}") and
                all(state["tags"].get(key) == value for key, value in expected.items()) and
                bootstrap in (("ready",) if ready else ("empty", "ready")),
                "The independent generation, both live UIDs and confirmed bootstrap intent must match.")
        if ready and self.e.activation_record is not None:
            self.e.evidence("activation")
            pin = self.e.activation_record["certificate"]
            require(pin["cluster_uid"] == uid and pin["serving_secret_uid"] == serving_uid and
                    pin["version"] == state["current"], "Live registration differs from the reviewed activation record.")
        return state

    def check_issuance_source(self, stage, state):
        certificate = self.e.certificate
        bootstrap = state["tags"]["ServingBootstrap"]
        if stage == "certificate-ready":
            require(certificate["source"] == "first-use" and certificate.get("current_version") and
                    state["current"] == certificate["current_version"] and bootstrap in ("empty", "ready"),
                    "First-use readiness requires the exact published certificate and original registration.")
        elif certificate["source"] == "first-use":
            require(bootstrap == "empty" and not certificate.get("current_version") and not state["versions"] and
                    state["current"] is None, "First-use issuance requires the confirmed empty registration and empty history.")
        else:
            require(stage == "certificate-issuance" and bootstrap == "ready" and
                    state["current"] == certificate["current_version"],
                    "Retained issuance requires the confirmed ready registration and exact retained version.")

    def bootstrap_arguments(self, stage, kubeconfig):
        certificate = self.e.certificate
        validate_resume_intent(stage, self.resume_intent)
        state = self.certificate_state()
        intent = state["tags"].get("BootstrapIntent")
        pending = intent if intent and not intent.startswith("registered:") else None
        require(pending == self.resume_intent, "Pin the exact pending bootstrap intent after independent lock reconciliation.")
        if pending:
            require((stage == "certificate-ready" and pending.startswith("ready:")) or
                    (stage == "certificate-registration" and pending.startswith("empty:") and certificate["source"] == "first-use") or
                    (stage == "certificate-registration" and pending.startswith(("legacy:", "retained:")) and certificate["source"] == "retained"),
                    "Pending bootstrap intent differs from its original certificate source or stage.")
        args = ["--environment", self.e.name, "--account", self.e.account, "--region", self.e.region,
                "--hostname", self.e.data["hostname"], "--arn", certificate["store_arn"],
                "--publisher-role-id", self.publisher_id(),
                "--generation", certificate["generation"], "--cluster-uid", self.cluster_uid(kubeconfig),
                "--kubeconfig", str(kubeconfig)]
        if self.resume_intent:
            args.extend(("--resume-intent", self.resume_intent))
        if stage == "certificate-registration" and certificate["source"] == "first-use":
            require(state["current"] is None and not state["versions"], "First-use registration requires empty certificate history.")
            args.append("--first-use")
        else:
            version, leaf = certificate.get("current_version"), certificate.get("leaf_sha256")
            require(version and leaf and state["current"] == version,
                    "Independently recorded current certificate version and fingerprint are pending or changed.")
            roots, _ = self.e.evidence("trust_roots")
            args.extend(("--version", version, "--fingerprint", leaf, "--trust-roots", str(roots)))
            if stage == "certificate-ready":
                require(certificate["source"] == "first-use" and certificate.get("first_use_job_uid"),
                        "First-use readiness requires the independently recorded completed Job UID.")
                platform, platform_sha = self.e.evidence("server_platform_record")
                args.extend(("--first-use-job", certificate["first_use_job"], "--first-use-job-uid", certificate["first_use_job_uid"],
                             "--server-image", f"{set_aws_revision.CANDIDATE['server'][1]}@{self.e.digests['server']}",
                             "--candidate", str(self.e.candidate_path), "--candidate-sha256", self.e.data["candidate_sha256"],
                             "--server-platform", "linux/amd64", "--server-platform-record", str(platform),
                             "--server-platform-record-sha256", platform_sha))
                if "server_runtime_manifest" in self.e.evidence_files:
                    manifest, _ = self.e.evidence("server_runtime_manifest")
                    args.extend(("--server-runtime-manifest", str(manifest)))
            elif "retained_authorization" in self.e.evidence_files:
                authorization, digest = self.e.evidence("retained_authorization")
                args.extend(("--retained-authorization", str(authorization), "--retained-authorization-sha256", digest))
        return args

    def certificate_bootstrap(self, stage, kubeconfig, approval=None, *, legacy_receipt=None):
        tool = self.checked_tool("bootstrap_aws_certificate.py")
        state = self.certificate_state()
        legacy_serving = self.legacy_registration_target(kubeconfig, state) if stage == "certificate-registration" else None
        receipt = self.legacy_migration_evidence(kubeconfig, state) if legacy_serving else None
        if approval or legacy_receipt is not None:
            require(receipt == legacy_receipt, "Legacy disarm receipt differs from the approved bootstrap.")
        args = self.bootstrap_arguments(stage, kubeconfig)
        require(self.certificate_state() == state, "Certificate state changed during bootstrap preparation.")
        cluster_uid = args[args.index("--cluster-uid") + 1]
        if legacy_serving:
            require(cluster_uid == self.e.certificate["legacy_cluster_uid"], "Legacy cluster changed before bootstrap.")
        if approval:
            args.extend(("--approve", approval))
        result = read_object(self.c.run(sys.executable, "-B", str(tool), "apply" if approval else "plan", *args))
        require(matches(result.get("plan_sha256"), r"[0-9a-f]{64}") and
                result.get("account") == self.e.account and result.get("environment") == self.e.name and
                result.get("region") == self.e.region and result.get("hostname") == self.e.data["hostname"] and
                result.get("arn") == self.e.certificate["store_arn"] and result.get("generation") == self.e.certificate["generation"] and
                result.get("publisher_role_id") == self.publisher_id() and
                result.get("publisher_role_arn") == self.publisher["arn"] and
                result.get("cluster_uid") == cluster_uid and
                result.get("version") == (None if "--first-use" in args else self.e.certificate["current_version"]) and
                result.get("fingerprint") == (None if "--first-use" in args else self.e.certificate["leaf_sha256"]),
                "Certificate bootstrap evidence differs from the descriptor.")
        if legacy_serving:
            require((result.get("trove-main-tls-secret") or {}).get("uid") == legacy_serving and
                    self.serving_uid(kubeconfig) == legacy_serving, "Bootstrap legacy serving target differs from the independent pin.")
            require(self.legacy_migration_evidence(kubeconfig, self.certificate_state()) == receipt,
                    "Legacy disarm receipt changed during bootstrap.")
        if (result.get("intent_pending") or "").startswith("legacy:"):
            require(legacy_serving and result["intent_pending"].split(":")[1] == legacy_serving,
                    "Bootstrap discovered a legacy target without independently verified pins.")
        if self.resume_intent and not approval:
            require(result.get("intent") == result.get("intent_pending") == self.resume_intent,
                    "Bootstrap plan did not reconcile the exact pending intent.")
        if approval:
            require(result["plan_sha256"] == approval, "Certificate bootstrap approval differs.")
        return result

    def require_registered(self, stage, kubeconfig):
        registered = self.certificate_registration(kubeconfig)
        expected = "empty" if stage == "certificate-registration" and self.e.certificate["source"] == "first-use" else "ready"
        require(registered["tags"]["ServingBootstrap"] == expected,
                "The independent bootstrap transition is incomplete; reconcile before activation.")

    def pause_path(self, kubeconfig):
        """What the registration found before it paused the controllers of this cluster. The file exists while they are paused."""
        return self.e.work / f"registration-pause-{self.cluster_uid(kubeconfig)}.json"

    def controllers(self, kubeconfig):
        """The state that the pause changes, and what keeps the controllers from being stopped or from running."""
        import bootstrap_aws_certificate as bootstrap
        import check_aws_environment_runtime as observer

        def items(path):
            found = read_object(self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "--raw", path))["items"]
            return {item["metadata"]["name"]: item for item in found}

        apps = items("/apis/argoproj.io/v1alpha1/namespaces/argocd/applications")
        missing = [name for name in bootstrap.PAUSED_APPLICATIONS if name not in apps]
        require(not missing, "Missing Applications: " + ", ".join(missing))
        state = {"automated": {name: (apps[name]["spec"].get("syncPolicy") or {}).get("automated")
                               for name in bootstrap.PAUSED_APPLICATIONS}, "replicas": {}}
        syncing = [f"The Application {name} still synchronizes." for name in bootstrap.PAUSED_APPLICATIONS if apps[name].get("operation") or
                   (apps[name].get("status", {}).get("operationState") or {}).get("phase") in ("Running", "Terminating")]
        running, unavailable = [f"Automated sync of {name} is not held." for name, policy in state["automated"].items()
                                if policy is None or policy.get("enabled") is not False], []
        for name in ("root-aws", "infrastructure"):
            status = apps[name].get("status", {})
            if status.get("sync", {}).get("status") != "Synced":
                causes = [observer.redacted(f"{c['type']}: {c.get('message')}") for c in status.get("conditions") or []]
                running.append(" ".join((f"The Application {name} is {status.get('sync', {}).get('status')}, not Synced.", *causes)))
        for namespace, (controllers, webhook, account) in bootstrap.LEGACY_OPERATORS.items():
            deployments = items(f"/apis/apps/v1/namespaces/{namespace}/deployments")
            require(deployments.keys() == {*controllers, webhook}, f"Expected exactly the Deployments {', '.join((*controllers, webhook))} "
                    f"in {namespace}, found {', '.join(sorted(deployments)) or 'none'}.")
            for name, item in deployments.items():
                wanted, status = item["spec"].get("replicas", 1), item.get("status", {})
                if name != webhook:
                    state["replicas"][f"{namespace}/{name}"] = wanted
                    if wanted:
                        running.append(f"The controller {name} is set to {wanted} replicas.")
                    if status.get("replicas"):
                        running.append(f"The controller {name} still has {status['replicas']} replicas.")
                if status.get("observedGeneration") != item["metadata"].get("generation") or status.get("availableReplicas", 0) < max(wanted, 1):
                    causes = [observer.redacted(c.get("message") or c["type"]) for c in status.get("conditions") or [] if c["status"] == "False"]
                    unavailable.append(" ".join((f"The Deployment {name} has {status.get('availableReplicas', 0)} available replicas.", *causes)))
                    if name == webhook:
                        running.append(" ".join((f"The admission webhook {name} must run and is not available.", *causes)))
            for name, pod in items(f"/api/v1/namespaces/{namespace}/pods").items():
                if pod.get("status", {}).get("phase") not in ("Succeeded", "Failed") and pod["spec"].get("serviceAccountName") != account:
                    since = pod["metadata"].get("deletionTimestamp")
                    running.append(f"The pod {name} still exists{f', terminating since {since}' if since else ''}.")
        return state, {"syncing": syncing, "running": syncing + running, "unavailable": unavailable}

    def pausable_controllers(self, kubeconfig):
        """The state to which the pause returns. One that is already paused would be taken for the ordinary one."""
        state, _ = self.controllers(kubeconfig)
        off = [name for name, policy in state["automated"].items() if policy is None or policy.get("enabled") is False]
        require(not off, f"Automated sync is off for {', '.join(off)}, as during a reset or a restore. Turn it on before the registration.")
        stopped = [name for name, replicas in state["replicas"].items() if not replicas]
        require(not stopped, f"These controllers are already stopped: {', '.join(stopped)}. Start them before the registration.")
        return state

    def wait_for_controllers(self, blockers, failure):
        start = self.clock.monotonic()
        while True:
            try:
                reasons = blockers()
            except Settling as error:
                reasons = [str(error)]
            if not reasons:
                return
            elapsed = self.clock.monotonic() - start
            require(elapsed < PAUSE_LIMIT, f"{failure} within {PAUSE_LIMIT // 60} minutes. {' '.join(reasons)}")
            print(f"Waiting for the controllers, {elapsed:.0f} of {PAUSE_LIMIT} s: {reasons[0]}", flush=True)
            self.clock.sleep(SETTLE_INTERVAL)

    def hold_sync(self, kubeconfig, name, enabled):
        # The object `automated` stays: without it a child differs from Git, and the root is no longer Synced.
        self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "patch", "application", name, "--namespace", "argocd", "--type", "merge",
                   f"--field-manager={set_aws_revision.FIELD_MANAGER}",
                   "--patch", json.dumps({"spec": {"syncPolicy": {"automated": {"enabled": enabled}}}}))

    def scale_controller(self, kubeconfig, controller, replicas):
        namespace, name = controller.split("/")
        self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "scale", "deployment", name, "--namespace", namespace, f"--replicas={replicas}")

    @contextmanager
    def paused_controllers(self, kubeconfig, before):
        """Stop what writes certificates and Secrets, and start it again however the registration ends."""
        import bootstrap_aws_certificate as bootstrap
        path = self.pause_path(kubeconfig)
        require(self.pausable_controllers(kubeconfig) == before,
                "The controllers or their automated sync changed after the last check. Nothing was paused or registered; plan again.")
        exclusive_file(path, encode(before))
        try:
            print("Holding automated sync and stopping the controllers of cert-manager and External Secrets.", flush=True)
            for name in bootstrap.PAUSED_APPLICATIONS:
                self.hold_sync(kubeconfig, name, False)
            # A sync that is still running would start the controllers again, or fail without them.
            self.wait_for_controllers(lambda: self.controllers(kubeconfig)[1]["syncing"], "The running syncs did not end")
            for name in before["replicas"]:
                self.scale_controller(kubeconfig, name, 0)
            self.wait_for_controllers(lambda: self.controllers(kubeconfig)[1]["running"], "The controllers did not stop")
            yield
        except BaseException as error:
            try:
                self.resume_controllers(kubeconfig, path)
            except (Stop, OSError, ValueError, LookupError, TypeError) as failed:
                raise Stop("\n".join(str(item) if isinstance(item, Stop) else INVALID for item in (error, failed))) from error
            raise
        self.resume_controllers(kubeconfig, path, interrupted=False)

    def resume_controllers(self, kubeconfig, path=None, interrupted=True):
        """End the pause, also one that an interrupted call left open."""
        path = path or self.pause_path(kubeconfig)
        if not path.exists():
            return
        before, written, confirmed, start = read_object(path.read_bytes()), {}, False, self.clock.monotonic()

        def write(name, command, value):
            command(kubeconfig, name, value)
            written[name] = written.get(name, 0) + 1

        def remaining():
            nonlocal confirmed
            # A write of an interrupted pause can arrive as long as its request can live.
            early = interrupted and self.clock.monotonic() - start <= REQUEST_TIMEOUT
            state, blockers = self.controllers(kubeconfig)
            changed = [name for name, value in state["automated"].items() if value not in (
                           before["automated"][name], before["automated"][name] | {"enabled": False})] + \
                      [name for name, value in state["replicas"].items() if value not in (before["replicas"][name], 0)]
            stopped = [name for name, value in state["replicas"].items() if value != before["replicas"][name]]
            held = [name for name in reversed(state["automated"]) if state["automated"][name] != before["automated"][name]]
            # A write of the pause can still arrive after its command was interrupted, but only once.
            changed += [name for name in stopped + held if name not in changed and written.get(name, 0) > 1]
            require(not changed, f"Something else changed {', '.join(changed)} during the pause of the certificate registration, so the "
                    "restore stopped. Restore the former state, or delete its file if the present state is intended.")
            for name in stopped:
                write(name, self.scale_controller, before["replicas"][name])
            # The root comes last, so that it shows a pause that is still open.
            for name in held:
                write(name, self.hold_sync, before["automated"][name].get("enabled"))
            reasons = [f"{name} is not as before the pause." for name in stopped + held] or blockers["unavailable"]
            confirmed, again = not reasons, early or not confirmed
            return reasons or (["The former state is checked once more."] if again else [])

        try:
            self.wait_for_controllers(remaining, "The controllers did not run again")
        except Stop as error:
            raise Stop(f"{error}\nThe pause of the certificate registration is still open. Correct the cause and repeat the command. "
                       f"{path} holds the former state.") from error
        path.unlink()
        print("The controllers run again, and automated sync is as before.", flush=True)

    def require_no_open_pause(self, kubeconfig):
        # Without any record no cluster is asked. The record of a removed cluster says nothing about its successor.
        require(kubeconfig is None or not any(self.e.work.glob("registration-pause-*.json")) or not self.pause_path(kubeconfig).exists(),
                "An interrupted certificate-registration left the controllers of cert-manager and External Secrets paused. "
                "Plan certificate-registration, which starts them again.")

    def require_approved_site(self, metadata, kubeconfig):
        """The site is still where the registration was approved, so that a repeated approval starts nothing of a later stage."""
        import check_aws_environment_runtime as observer
        marker = observer.resource(read_object(self.c.tofu("aws-cluster", "state", "pull")), "terraform_data", "certificate_activation", 0)
        require(marker is not None, "The closed root Application is not applied. Nothing was started.")
        applied = marker["input"]
        require(applied["generation"] is None and applied["ready"] is False,
                f"The site is already in the stage {'cluster' if applied['ready'] else 'certificate-issuance'}, after the approved registration. "
                "Nothing was started. Continue with that stage.")
        approved, root = metadata["prerequisites"], self.live_root(kubeconfig)
        require(root is not None and self.state_objects() == approved["states"] and self.cluster_uid(kubeconfig) == approved["cluster_uid"] and
                {"uid": root["metadata"]["uid"], "source": root_source(root)} == approved["root"],
                "The state, cluster or root Application changed since the approval. The certificate issuance is still closed. Nothing was "
                "started; plan certificate-registration again.")
        self.require_applied_root(root)

    def require_released_lock(self):
        """The helper confirms the registration before it releases its lock."""
        import bootstrap_aws_certificate as bootstrap
        found = self.c.aws("s3api", "list-object-versions", "--bucket", self.e.bucket, "--prefix", bootstrap.LOCK_KEY,
                           "--expected-bucket-owner", self.e.account)
        require(not any(item["Key"] == bootstrap.LOCK_KEY and item["IsLatest"] for item in found.get("Versions", [])),
                "The registration is confirmed and the controllers run again, but the registration lock remains. Remove it as AWS.md, "
                "Registration Lock, describes, and repeat this apply command.")

    def finish_registration(self, stage, record, metadata):
        """Complete a registration of this approval that was interrupted after it was confirmed. Without that, only end its pause."""
        kubeconfig = self.kubeconfig(self.outputs())
        self.require_approved_site(metadata, kubeconfig)
        self.resume_controllers(kubeconfig)
        intent = self.certificate_state()["tags"].get("BootstrapIntent")
        require(intent and intent.startswith("registered:"), "The interrupted registration was not confirmed. The controllers are not paused. "
                "Reconcile the registration lock and plan the stage again" + (f" with --resume-intent {intent}." if intent else "."))
        self.require_registered(stage, kubeconfig)
        self.require_released_lock()
        self.restart_given_up_syncs(kubeconfig)
        self.runtime_check(stage, kubeconfig, phase="verify")
        (record / "apply-completed").touch(exist_ok=False)
        print(f"Completed {stage}. Plan the next stage with fresh outputs.")

    def publisher_inventory(self, kubeconfig):
        def inventory(path, version, kind):
            response = read_object(self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "--raw", path))
            metadata = response.get("metadata", {})
            require(response.get("apiVersion") == version and response.get("kind") == kind and
                    isinstance(response.get("items"), list) and isinstance(metadata, dict) and not metadata.get("continue") and
                    metadata.get("remainingItemCount") in (None, 0) and
                    all(item["metadata"].get("namespace") == "trove" for item in response["items"]),
                    "A complete typed trove JobList and PodList is required.")
            return response

        def publisher(spec):
            return spec.get("serviceAccountName") == "trove-certificate-publisher" or any(
                container.get("name") == "publish-certificate" or
                "publish-certificate" in (container.get("command") or []) + (container.get("args") or [])
                for kind in ("containers", "initContainers", "ephemeralContainers") for container in (spec.get(kind) or []))

        jobs = inventory("/apis/batch/v1/namespaces/trove/jobs", "batch/v1", "JobList")
        pods = inventory("/api/v1/namespaces/trove/pods", "v1", "PodList")
        require(not any(publisher(job["spec"]["template"]["spec"]) or any(
                    ref.get("kind") == "CronJob" and ref.get("name") == "trove-certificate-publisher"
                    for ref in (job["metadata"].get("ownerReferences") or [])) for job in jobs["items"]) and
                not any(publisher(pod["spec"]) for pod in pods["items"]),
                "Reconcile all existing certificate publication attempts before first use.")
        return jobs, pods

    def publisher_account(self, kubeconfig):
        name = "trove-certificate-publisher"
        account = read_object(self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "serviceaccount",
                                         name, "-n", "trove", "-o", "json"))
        metadata = account.get("metadata", {})
        require(self.publisher and account.get("apiVersion") == "v1" and account.get("kind") == "ServiceAccount" and
                metadata.get("namespace") == "trove" and metadata.get("name") == name and not metadata.get("deletionTimestamp") and
                matches(metadata.get("uid"), UID) and matches(metadata.get("resourceVersion"), r"[0-9]+") and
                metadata.get("annotations", {}).get("eks.amazonaws.com/role-arn") == self.publisher["arn"],
                "Missing or stale publisher ServiceAccount identity, version or role.")
        return account

    def first_use_manifest(self, kubeconfig, record):
        name = self.e.certificate["first_use_job"]
        require(self.e.certificate["source"] == "first-use" and self.certificate_state()["current"] is None,
                "First-use Job requires a fresh, empty certificate store.")
        require("first_use_job_uid" not in self.e.certificate,
                "A first-use Job identity is already recorded; reconcile it before any new submission.")
        existing = self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "job", name, "-n", "trove", "-o", "json",
                              "--ignore-not-found")
        require(not existing.strip(), "First-use Job already exists; verify it and resume at certificate-ready.")
        cron = read_object(self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "cronjob",
                                     "trove-certificate-publisher", "-n", "trove", "-o", "json"))
        scheduled = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]
        expected_env = {"TROVE_ENVIRONMENT": self.e.name, "TROVE_TLS_HOSTNAME": self.e.data["hostname"],
                        "TROVE_TLS_SECRET_ARN": self.e.certificate["store_arn"],
                        "TROVE_TLS_ACTIVE_GENERATION": self.e.certificate["generation"], "AWS_REGION": self.e.region}
        containers = scheduled.get("containers", [])
        require(len(containers) == 1 and scheduled.get("restartPolicy") == "Never" and
                containers[0].get("restartPolicy") is None and containers[0].get("restartPolicyRules") is None,
                "The staged publisher has an unexpected restart policy.")
        require(not scheduled.get("initContainers") and not containers[0].get("envFrom") and
                len(containers[0].get("env", [])) == len(expected_env) and
                all(set(entry) == {"name", "value"} for entry in containers[0]["env"]) and
                {entry["name"]: entry["value"] for entry in containers[0]["env"]} == expected_env,
                "The staged publisher has unexpected environment inputs.")
        self.check_issuance_source("certificate-first-use", self.certificate_registration(kubeconfig))
        self.cluster_endpoint(self.outputs())
        self.check_active_policy()
        account = self.publisher_account(kubeconfig)
        jobs, pods = self.publisher_inventory(kubeconfig)
        tool = self.checked_tool("prepare_certificate_first_use.py")
        # Raw namespace inventory can include unrelated workload configuration.
        # Pass it privately to the reviewed helper, never to the review record or stdout.
        with tempfile.TemporaryDirectory(prefix="publisher-inventory-", dir=record) as directory:
            snapshot, jobs_path, pods_path = (Path(directory) / name for name in ("cronjob.json", "jobs.json", "pods.json"))
            account_path = Path(directory) / "service-account.json"
            for path, content in ((snapshot, cron), (jobs_path, jobs), (pods_path, pods), (account_path, account)):
                exclusive_file(path, encode(content))
            manifest = read_object(self.c.run(sys.executable, "-B", str(tool), "--cronjob", str(snapshot),
                                             "--service-account", str(account_path), "--publisher-role-arn", self.publisher["arn"],
                                             "--jobs", str(jobs_path), "--pods", str(pods_path),
                                             "--candidate", str(self.e.candidate_path), "--generation", self.e.certificate["generation"],
                                             "--environment", self.e.name, "--hostname", self.e.data["hostname"],
                                             "--arn", self.e.certificate["store_arn"], "--region", self.e.region, "--name", name))
        pod = manifest["spec"]["template"]["spec"]
        containers = pod.get("containers", [])
        require(manifest["kind"] == "Job" and manifest["metadata"]["name"] == name and
                manifest["metadata"]["namespace"] == "trove" and pod["serviceAccountName"] == "trove-certificate-publisher" and
                pod.get("restartPolicy") == "Never" and len(containers) == 1 and
                containers[0].get("restartPolicy") is None and containers[0].get("restartPolicyRules") is None and
                containers[0]["image"] == f"{set_aws_revision.CANDIDATE['server'][1]}@{self.e.digests['server']}" and
                containers[0]["command"] == ["./TroveServer", "publish-certificate"] and containers[0]["args"] == ["--first-use"],
                "First-use manifest differs from the authorized publisher Job.")
        require(all([entry.get("value") for entry in containers[0]["env"] if entry.get("name") == key] == [value]
                    for key, value in expected_env.items()), "First-use publisher environment differs from reviewed registration.")
        return manifest, sha(encode(account))

    def prerequisites(self, stage):
        self.runtime_evidence = None
        require(not self.e.data["runtime_lifecycle"]["runtime_access_fenced"],
                "Ordinary setup is blocked by the runtime access fence; independent closed recovery is required.")
        validate_resume_intent(stage, self.resume_intent)
        if stage in GITHUB_STAGES:
            require(bool(self.e.github_protection) == (stage == "github-initial-setup"),
                    "Select github-initial-setup with explicit approved protection, or github without protection changes.")
            self.runtime_evidence = self.runtime_check(stage, self.runtime_path(stage))
            return None
        if stage == "infrastructure":
            self.certificate_source()
            self.runtime_evidence = self.runtime_check(stage, self.runtime_path(stage))
            return None
        values = self.outputs(refreshed=stage != "refresh")
        if stage == "refresh":
            self.runtime_evidence = self.runtime_check(stage, self.runtime_path(stage))
            return None
        if stage == "external-credentials":
            require(self.e.external_kinds(), "No external credential sources are configured.")
            self.runtime_evidence = self.runtime_check(stage, self.runtime_path(stage))
            return None
        if stage == "credentials":
            # The legacy writer may create an empty certificate container. Registration belongs
            # to the integration, so require it to exist before calling the writer.
            self.runtime_evidence = self.runtime_check(stage, self.runtime_path(stage))
            self.certificate_source()
            versions = self.credential_versions(write_aws_secrets.NAMES)
            self.observe_keyrings(versions)
            return versions
        kubeconfig = self.kubeconfig(values)
        if stage == "certificate-registration":
            self.resume_controllers(kubeconfig)
        else:
            self.require_no_open_pause(kubeconfig)
        if stage in CLUSTER_STAGES:
            self.runtime_evidence = self.runtime_check(stage, kubeconfig)
            if stage == "cluster" and self.runtime_evidence["consumer_gate"] == "closed":
                self.e.require_known_databases()
        self.stage_requirements(stage, kubeconfig)
        return kubeconfig

    def stage_requirements(self, stage, kubeconfig):
        """The candidate, registration and credentials that a stage of the cluster needs."""
        if stage in (*CLOSED_STAGES, "cluster", "deployment"):
            if stage not in ("cluster-closed", "candidate-staging"):
                self.candidate_matches(self.live_root(kubeconfig))
            if stage in ("certificate-issuance", "certificate-first-use", "certificate-ready"):
                registration = self.certificate_registration(kubeconfig, confirm_intent=stage != "certificate-ready")
                self.check_issuance_source(stage, registration)
            if stage in ("cluster", "deployment"):
                self.certificate_registration(kubeconfig, ready=True)
                self.verify_certificate(kubeconfig)
            require(self.e.external_kinds() == self.e.configured_external,
                    "Select a reviewed credential source for every configured external provider.")
            if self.e.configured_external:
                require(self.c.external_credentials(apply=False), "External credentials need verified synchronization.")
            names = list(write_aws_secrets.NAMES) + [name for provider, (name, _) in PROVIDERS.items()
                                                    if self.e.data["site"].get(provider) is not None]
            require(all(value["current"] for value in self.credential_versions(names).values()),
                    "Required credentials are missing; complete provider sync.")

    def opens(self, stage):
        return stage == "cluster" and self.e.activation_record is not None

    def setup_check(self, stage):
        # The helpers' default mode reports only names, missing settings and match status.
        # Preserve that report so a different initialization or protection change needs a new approval.
        with redirect_stdout(io.StringIO()) as output:
            if stage == "external-credentials":
                configured = self.c.external_credentials(apply=False)
            else:
                configured = self.c.github(apply=False, create=stage == "github-initial-setup")
        return {"configured": configured, "details": output.getvalue()}

    def plan(self, stage, record):
        before = self.prerequisites(stage)
        require(not (record / "approval.json").exists(), "Use a new plan record.")
        binding = self.stage_binding(stage, before)
        metadata = dict(self.e.binding(), stage=stage, record_id=uuid.uuid4().hex, record_path=str(record.resolve()),
                        prerequisites=binding, runtime_evidence=self.runtime_evidence, oidc_registration=self.e.oidc_registration(),
                        resume_intent=self.resume_intent)
        if stage in ROOTS:
            root = ROOTS[stage]
            variables = record / "site.tfvars.json"
            variables.write_bytes(encode(self.e.variables(root, stage)))
            plan = record / "saved.tfplan"
            options = (["-refresh-only"] if stage == "refresh" else
                       ["-target=helm_release.argocd", f"-target={INITIAL_REVISION}"] if stage == "argocd" else [])
            arguments = ("plan", "-input=false", "-lock-timeout=60s", "-no-color",
                         f"-var-file={variables}", f"-out={plan}", *options)
            self.runtime_verifier_available()
            self.c.verified_tofu(root, "plan", plan, *arguments, open_public_access=self.opens(stage))
            receipt = plan.with_suffix(".tfplan.trove-receipt").read_bytes()
            metadata["receipt_sha256"] = sha(receipt)
            raw = self.c.tofu(root, "show", "-json", str(plan))
            document = read_object(raw)
            live = self.live_root(before) if stage in ("cluster-closed", "certificate-issuance", "cluster") else None
            certificate_inputs = {key: self.e.variables(root, stage)[key]
                                  for key in ("certificate_generation", "certificate_candidate", "certificate_serving_ready",
                                              "public_access")} if root == "aws-cluster" else None
            metadata["changes"] = safe_plan(document, stage, revision=self.e.revision, live_root=live,
                                          certificate_inputs=certificate_inputs)
            if stage == "argocd":
                metadata["initial_revision"] = initial_revision_change(document, stage, self.e.revision, None)
            if root == "aws":
                self.runtime_plan(raw, stage)
            else:
                metadata["site_values"] = site_value_changes(document)
                metadata["root_changes"] = root_changes(document)
            if stage == "infrastructure":
                metadata["archive_sha256"] = self.reviewed_archive(document, record)
            metadata["plan_sha256"] = sha(plan.read_bytes())
            require(read_object(receipt)["plan_sha256"] == metadata["plan_sha256"], "Verifier receipt identifies another plan.")
            review = self.c.tofu(root, "show", "-no-color", str(plan))
        elif stage == "candidate-staging":
            root = self.live_root(before)
            require(root is not None, "Stage the closed root before selecting the bootstrap candidate.")
            review = encode({"root_uid": root["metadata"]["uid"],
                             "patch": set_aws_revision.patch(self.e.revision, self.e.digests, self.e.validator)})
        elif stage in CERTIFICATE_BOOTSTRAP_STAGES:
            prepared = self.certificate_bootstrap(stage, before)
            metadata["bootstrap_approval"] = prepared["plan_sha256"]
            if stage == "certificate-registration" and prepared["actions"]:
                metadata["controller_pause"] = self.pausable_controllers(before)
                prepared = {**prepared, "controller_pause": {**metadata["controller_pause"], "action":
                    "Hold automated sync of these Applications and stop these controllers for the registration, then restore the "
                    "values shown here, also after a failure. The admission webhooks keep running."}}
            review = encode(prepared)
        elif stage == "certificate-first-use":
            manifest, metadata["service_account_sha256"] = self.first_use_manifest(before, record)
            review = encode(manifest)
            exclusive_file(record / "first-use-job.json", review)
        elif stage == "external-credentials":
            metadata["check"] = self.setup_check(stage)
            review = encode({"check": metadata["check"], "sources": self.e.data["external_credentials"],
                             "action": "Initialize empty or verified staged credentials from the selected sources."})
        elif stage in GITHUB_STAGES:
            metadata["check"] = self.setup_check(stage)
            review = encode({"repository": self.e.data["github_repository"], "environment": self.e.name,
                             "check": metadata["check"], "role_secret": {"AWS_DEPLOY_ROLE_ARN":
                                 f"arn:aws:iam::{self.e.account}:role/{self.e.cluster}-github-deploy"},
                             "variables": {"AWS_REGION": self.e.region, "TROVE_HOSTNAME": self.e.data["hostname"]},
                             "protection": self.e.github_protection if stage == "github-initial-setup" else None,
                             "action": "Create protected environment or add missing approved refs; reconcile role secret and "
                                       "site variables." if stage == "github-initial-setup" else
                                       "Reconcile the role secret and site variables in this GitHub environment."})
        elif stage == "credentials":
            inventory = {"versions": before, "generate": [name for name, value in before.items() if not value["current"]],
                         "credential_mode": self.e.data["credential_mode"]}
            (record / "approved-credentials.json").write_bytes(encode(inventory))
            metadata["versions"] = before
            metadata["inventory_sha256"] = sha(encode(inventory))
            review = encode({"keep": [name for name, value in before.items() if value["current"]],
                             "generate": inventory["generate"]})
        else:
            root = json.loads(self.c.run("kubectl", "--kubeconfig", str(before), "get", "application", "root-aws",
                                         "-n", "argocd", "-o", "json"))
            review = encode({"current_revision": root["spec"]["source"]["targetRevision"],
                             "candidate_patch": set_aws_revision.patch(self.e.revision, self.e.digests, self.e.validator),
                             "action": "Deployment requires the separately reviewed fenced deployment procedure."})
        require(self.stage_binding(stage, before) == binding and
                self.runtime_check(stage, self.runtime_path(stage, before)) == metadata["runtime_evidence"],
                "Prerequisites or runtime evidence changed during planning; plan again.")
        (record / "review.txt").write_bytes(review)
        metadata["review_sha256"] = sha(review)
        manifest = encode(metadata)
        exclusive_file(record / "approval.json", manifest)
        if stage != "deployment":
            exclusive_file(self.e.ledger() / f"issued-{metadata['record_id']}", encode({
                "approval": sha(manifest), "path": metadata["record_path"],
            }))
        print(f"Review {record / 'review.txt'}")
        print(f"Site: {self.e.account} / {self.e.name} / {self.e.region} / {self.e.data['hostname']}; "
              f"identity custody: {self.e.data['credential_mode']}; certificate: {self.e.certificate['source']}")
        if stage == "infrastructure":
            print("Institutional OIDC registration:", json.dumps(self.e.oidc_registration(), sort_keys=True))
        if "controller_pause" in metadata:
            print("The apply holds automated sync of", ", ".join(metadata["controller_pause"]["automated"]), "and stops",
                  ", ".join(metadata["controller_pause"]["replicas"]), "for the registration, then restores both.")
        print(f"Estimate: USD {self.e.data['cost']['daily_usd']}/day, {self.e.data['cost']['monthly_usd']}/month; "
              f"budget USD {self.e.data['cost']['monthly_budget_usd']}/month. {self.e.data['cost']['basis']}")
        if stage != "deployment":
            print(f"Apply approval: {sha(manifest)}")
        return metadata

    def approval(self, stage, record, approval):
        require(stage != "deployment", "Deployment is planning-only; use the reviewed fenced deployment procedure.")
        manifest = (record / "approval.json").read_bytes()
        require(sha(manifest) == approval, "Approval does not match the recorded plan.")
        metadata = read_object(manifest)
        identifier = metadata.get("record_id")
        require(matches(identifier, r"[0-9a-f]{32}") and metadata.get("record_path") == str(record.resolve()),
                "Approval record identity or location changed.")
        ledger = self.e.ledger()
        issued = ledger / f"issued-{identifier}"
        used = ledger / f"used-{identifier}"
        require(issued.is_file() and read_object(issued.read_bytes()) == {"approval": approval, "path": str(record.resolve())},
                "Approval was not issued for this exact record.")
        require(all(metadata.get(key) == value for key, value in dict(self.e.binding(), stage=stage).items()),
                "The approved descriptor, candidate, configuration or stage changed; plan again.")
        require(metadata.get("resume_intent") == self.resume_intent, "The approved bootstrap resume intent changed; plan again.")
        require(sha((record / "review.txt").read_bytes()) == metadata["review_sha256"], "Review changed since planning.")
        if used.exists() or (record / "apply-started").exists():
            applied = self.applied_path(metadata)
            # The approval of a resumable stage also finishes an apply that ended before everything was applied.
            consumed = applied if applied.exists() or stage not in RESUMABLE else used
            require(used.is_file() and consumed.is_file() and not (record / "apply-completed").exists() and
                    read_object(consumed.read_bytes())["approval"] == approval, "This approval was already used; plan again.")
        return metadata, used

    def applied_path(self, metadata):
        return self.e.ledger() / f"applied-{metadata['record_id']}"

    def applied_state(self, kubeconfig):
        """What identifies the applied change: nothing of it may differ when the stage is completed later."""
        root = self.live_root(kubeconfig)
        return {"states": self.state_objects(), "cluster_uid": self.cluster_uid(kubeconfig),
                "credentials": self.credential_versions((*write_aws_secrets.NAMES, *self.external_names())),
                "root": None if root is None else {"uid": root["metadata"]["uid"], "spec_sha256": sha(encode(normalize_source(root["spec"])))}}

    def record_applied(self, metadata, approval, kubeconfig):
        """Allow the same approval to complete the stage. Without this record the stage needs another plan."""
        try:
            exclusive_file(self.applied_path(metadata), encode({"approval": approval, "state": self.applied_state(kubeconfig)}))
        except (Stop, OSError, ValueError, LookupError, TypeError) as error:
            print("The applied state could not be recorded. If the stage does not settle, " +
                  ("repeat this apply command" if metadata["stage"] in RESUMABLE else "plan it again") +
                  f": {error if isinstance(error, Stop) else INVALID}", flush=True)
            return
        print("The change is applied. If the stage does not settle, correct the cause and repeat this apply command to complete it.", flush=True)

    def require_applied_root(self, root):
        """The live root is the applied one."""
        import check_aws_environment_runtime as observer
        saved = observer.resource(read_object(self.c.tofu("aws-cluster", "state", "pull")), "kubernetes_manifest", "root")
        require(root is not None and saved is not None, "The root Application is not applied.")
        return observer.require_applied_root(self, root, saved)

    def rendered_specs(self, root):
        """The spec of each Application that the root renders. Argo CD adds the patches and annotations of the root to its overlay."""
        try:
            import yaml
        except ImportError:
            raise Stop("The Python environment has no PyYAML, which a restart of a failed sync needs.") from None
        source = root["spec"]["source"]
        with tempfile.TemporaryDirectory() as directory:
            archive = self.c.run("git", "archive", "--format=tar", f"{source['targetRevision']}:TroveInfrastructure/argocd-apps")
            with tarfile.open(fileobj=io.BytesIO(archive)) as files:
                files.extractall(directory, filter="data")
            overlay = Path(directory) / Path(source["path"]).name
            configuration = yaml.safe_load((overlay / "kustomization.yaml").read_text())
            configuration["patches"] = [*configuration.get("patches", []), *source["kustomize"]["patches"]]
            configuration["commonAnnotations"] = {**configuration.get("commonAnnotations", {}), **source["kustomize"].get("commonAnnotations", {})}
            (overlay / "kustomization.yaml").write_bytes(encode(configuration))
            rendered = yaml.safe_load_all(self.c.run("kubectl", "kustomize", str(overlay)))
            return {item["metadata"]["name"]: unpaused_spec(item["spec"]) for item in rendered if item and item["kind"] == "Application"}

    def restart_given_up_syncs(self, kubeconfig):
        """Sync each Application again whose sync Argo CD gave up, if its spec is the one that the applied root names."""
        kubectl = ("kubectl", "--kubeconfig", str(kubeconfig))
        for _ in range(3):
            found = read_object(self.c.run(*kubectl, "get", "--raw", "/apis/argoproj.io/v1alpha1/namespaces/argocd/applications"))
            apps = {app["metadata"]["name"]: app for app in found["items"]}
            failed = given_up_syncs(apps)
            if not failed:
                return
            root = apps.get("root-aws")
            self.require_applied_root(root)
            for name in apps.keys() & {"root-aws", *failed}:
                automated = (apps[name]["spec"].get("syncPolicy") or {}).get("automated")
                require(automated is not None and automated.get("enabled") is not False,
                        f"Automated sync of {name} is off, as during a reset or a restore. No sync was started.")
            # The spec also holds the destination, the project and the policy of the sync.
            expected, changed = self.rendered_specs(root) | {"root-aws": unpaused_spec(root["spec"])}, []
            for name, app in failed.items():
                spec, rendered = unpaused_spec(app["spec"]), expected.get(name, {})
                if differing := sorted(key for key in spec.keys() | rendered.keys() if spec.get(key) != rendered.get(key)):
                    changed.append(f"{name} ({', '.join(differing)})")
            require(not changed, "The live spec differs from the one that the applied root Application names: " + ", ".join(changed) +
                    ". No sync was started. Correct the Application first.")
            for name, app in failed.items():
                spec = app["spec"]
                body = set_aws_revision.restart({**app, "spec": {"source": None, **spec}})
                if spec.get("sources"):
                    del body["operation"]["sync"]["source"]
                    body["operation"]["sync"].update(sources=spec["sources"], revisions=[source["targetRevision"] for source in spec["sources"]])
                try:
                    self.c.run(*kubectl, "patch", "application", name, "--namespace", "argocd", "--type", "merge",
                               f"--field-manager={set_aws_revision.FIELD_MANAGER}", "--patch", json.dumps(body))
                except Conflict:
                    # The Application changed after it was read. Read it again. Any other failure can have taken effect.
                    continue
                print(f"Started the sync of the Application {name} again.", flush=True)
        raise Stop("A sync that Argo CD gave up could not be started again.")

    def complete(self, stage, record, metadata):
        """Finish the observation of a change that this approval already applied. OpenTofu does not run again."""
        kubeconfig = self.kubeconfig(self.outputs())
        state = self.applied_state(kubeconfig)
        approved = metadata["prerequisites"]
        require(encode(state) == encode(read_object(self.applied_path(metadata).read_bytes())["state"]) and
                all(encode(state[key]) == encode(approved[key]) for key in ("cluster_uid", "credentials") if key in approved),
                "The state, cluster, credentials or root Application changed after the apply; plan again.")
        if self.opens(stage):
            self.require_reviewed_databases(kubeconfig, metadata["runtime_evidence"])
        print(f"The change of {stage} is already applied. Completing the stage without another change.", flush=True)
        self.restart_given_up_syncs(kubeconfig)
        self.runtime_check(stage, kubeconfig, phase="verify")
        (record / "apply-completed").touch(exist_ok=False)
        print(f"Completed {stage}. Plan the next stage with fresh outputs.")

    def require_reviewed_databases(self, kubeconfig, approved):
        """The live databases are those of the activation record. With bounded recovery, the observer's inspection of both
        archives passes again and finds the archive identity of the approval."""
        proof, _ = self.e.evidence("data_authority_proof")
        found = read_object(self.c.run("kubectl", "--kubeconfig", str(kubeconfig), "get", "--raw",
                                       "/apis/postgresql.cnpg.io/v1/namespaces/trove/clusters"))
        meta = found.get("metadata") or {}
        require(found.get("kind") == "ClusterList" and not meta.get("continue") and not meta.get("remainingItemCount"),
                "Expected a complete ClusterList.")
        try:
            archive_generation.require_data_authority(
                read_object(proof.read_bytes()), {key: self.e.data[key] for key in archive_generation.SITE},
                self.e.data["site"].get("archive_generation"), self.e.activation_record["data_authority"]["mode"],
                {cluster["metadata"]["name"]: cluster for cluster in found["items"]})
        except ValueError as error:
            raise Stop(str(error)) from None
        if self.e.data["recovery_policy"]["mode"] == "bounded":
            try:
                evidence = self.observer("cluster", "archive", "--kubeconfig", str(kubeconfig))
            except Running as error:
                raise Running(f"{error} Repeat the command once it has ended.") from None
            require(set(evidence) == {"barman_sha256"} and evidence["barman_sha256"] == approved["barman_sha256"],
                    "The archive configuration or identity changed since the approval; plan again.")

    def resume(self, stage, record, metadata):
        """Finish an apply of this approval that ended before OpenTofu had applied everything.

        The state can then name site values that the root does not have. A new plan of the stage refuses that, because the
        live root contradicts the state. The approval still covers what is left of its own changes.
        """
        last = self.e.last_cluster_apply
        require(last.is_file() and read_object(last.read_bytes())["record_id"] == metadata["record_id"],
                "This approval is not the last recorded apply of the cluster; plan again.")
        kubeconfig = self.kubeconfig(self.outputs())
        self.stage_requirements(stage, kubeconfig)
        binding, approved = self.stage_binding(stage, kubeconfig), metadata["prerequisites"]
        live = self.live_root(kubeconfig)
        variables = self.e.variables("aws-cluster", stage)
        require(encode(binding["states"]["aws"]) == encode(approved["states"]["aws"]) and
                all(encode(binding.get(key)) == encode(approved.get(key)) for key in (
                    "infrastructure", "credentials", "certificate", "registration", "cluster_uid")) and
                live["metadata"]["uid"] == metadata["runtime_evidence"].get("root_uid", live["metadata"]["uid"]) and
                (record / "site.tfvars.json").read_bytes() == encode(variables),
                "The infrastructure, cluster, credentials or certificate changed since the approval; plan again.")
        print(f"The apply of {stage} was interrupted. Planning what is left of the approved changes.", flush=True)
        self.runtime_verifier_available()
        plan = record / "resumed.tfplan"
        self.c.verified_tofu("aws-cluster", "plan", plan, "plan", "-input=false", "-lock-timeout=60s", "-no-color",
                             f"-var-file={record / 'site.tfvars.json'}", f"-out={plan}", open_public_access=self.opens(stage))
        document = read_object(self.c.tofu("aws-cluster", "show", "-json", str(plan)))
        changes = safe_plan(document, stage, revision=self.e.revision, live_root=live, certificate_inputs={
            key: variables[key] for key in ("certificate_generation", "certificate_candidate", "certificate_serving_ready", "public_access")})
        # safe_plan compares the drift of the root with the live Application.
        known = metadata["changes"] + [{"section": "resource_drift", "address": "kubernetes_manifest.root", "actions": ["update"]}]
        require(all(change in known for change in changes) and
                all(metadata["site_values"].get(name) == values for name, values in site_value_changes(document).items()) and
                set(root_changes(document)) <= set(metadata["root_changes"]),
                "What is left differs from the approved changes; plan again.")
        if self.opens(stage):
            # Right before the change, because a backup can fail, or the WAL archiving stop, while the plan runs.
            self.require_reviewed_databases(kubeconfig, metadata["runtime_evidence"])
        if all(change["address"] == ACTIVATION_REFRESH or change["actions"] == ["read"] for change in changes):
            # Only the record of the apply is missing. The refresh stores a time in every apply and changes nothing else.
            self.require_applied_root(live)
            print("Everything approved is applied. Completing the stage without another change.", flush=True)
        else:
            self.e.begin_cluster_apply(document, metadata["record_id"])
            self.c.verified_tofu("aws-cluster", "apply", plan, receipt_sha256=sha(plan.with_suffix(".tfplan.trove-receipt").read_bytes()),
                                 open_public_access=self.opens(stage))
        self.record_applied(metadata, sha((record / "approval.json").read_bytes()), kubeconfig)
        self.restart_given_up_syncs(kubeconfig)
        self.runtime_check(stage, kubeconfig, phase="verify")
        (record / "apply-completed").touch(exist_ok=False)
        print(f"Completed {stage}. Plan the next stage with fresh outputs.")

    def apply(self, stage, record, approval):
        metadata, used = self.approval(stage, record, approval)
        if used.exists():
            if stage == "certificate-registration":
                self.finish_registration(stage, record, metadata)
                return
            self.require_no_open_pause(self.kubeconfig(self.outputs()))
            (self.complete if self.applied_path(metadata).exists() else self.resume)(stage, record, metadata)
            return
        before = self.prerequisites(stage)
        require(self.stage_binding(stage, before) == metadata["prerequisites"],
                "State, cluster identity or credential versions changed; plan again.")
        require(self.runtime_evidence == metadata["runtime_evidence"], "Runtime evidence changed; plan again.")
        if stage in ROOTS:
            root = ROOTS[stage]
            plan = record / "saved.tfplan"
            self.runtime_verifier_available()
            require(sha(plan.read_bytes()) == metadata["plan_sha256"], "Saved plan changed since approval.")
            require(sha(plan.with_suffix(".tfplan.trove-receipt").read_bytes()) == metadata["receipt_sha256"],
                    "Verifier receipt changed since approval.")
            raw = self.c.tofu(root, "show", "-json", str(plan))
            document = read_object(raw)
            live = self.live_root(before) if stage in ("cluster-closed", "certificate-issuance", "cluster") else None
            certificate_inputs = {key: self.e.variables(root, stage)[key]
                                  for key in ("certificate_generation", "certificate_candidate", "certificate_serving_ready",
                                              "public_access")} if root == "aws-cluster" else None
            require(safe_plan(document, stage, revision=self.e.revision, live_root=live, certificate_inputs=certificate_inputs) == metadata["changes"],
                    "Saved plan actions changed.")
            if root == "aws":
                self.runtime_plan(raw, stage)
            if stage == "infrastructure":
                archive = record / "deploy-function.zip"
                require(sha(archive.read_bytes()) == metadata["archive_sha256"], "Reviewed archive changed.")
        elif stage == "candidate-staging":
            root = self.live_root(before)
            require(root is not None and encode({"root_uid": root["metadata"]["uid"],
                    "patch": set_aws_revision.patch(self.e.revision, self.e.digests, self.e.validator)}) ==
                    (record / "review.txt").read_bytes(), "Closed candidate staging review changed.")
        elif stage in CERTIFICATE_BOOTSTRAP_STAGES:
            require(self.certificate_bootstrap(stage, before)["plan_sha256"] == metadata["bootstrap_approval"],
                    "Certificate bootstrap evidence changed; plan again.")
            require("controller_pause" not in metadata or self.pausable_controllers(before) == metadata["controller_pause"],
                    "The controllers or their automated sync changed; plan again.")
        elif stage == "certificate-first-use":
            require((record / "first-use-job.json").read_bytes() == (record / "review.txt").read_bytes(),
                    "First-use Job manifest changed; plan again.")
        elif stage == "credentials":
            require(before == metadata["versions"], "Credential versions changed; plan again.")
            inventory = record / "approved-credentials.json"
            require(sha(inventory.read_bytes()) == metadata["inventory_sha256"], "Approved credential inventory changed.")
        else:
            require(self.setup_check(stage) == metadata["check"], "Setup check changed; plan again.")
        cost = metadata["cost"]
        print(f"Approved site: {self.e.account} / {self.e.name} / {self.e.region} / {self.e.data['hostname']}; "
              f"identity custody: {self.e.data['credential_mode']}; certificate: {self.e.certificate['source']}")
        print(f"Approved estimate: USD {cost['daily_usd']}/day, {cost['monthly_usd']}/month; "
              f"budget USD {cost['monthly_budget_usd']}/month. {cost['basis']}")
        # Consume the approval before mutation, including when a later command fails.
        self.e.binding()
        require(self.stage_binding(stage, before) == metadata["prerequisites"] and
                self.runtime_check(stage, self.runtime_path(stage, before)) == metadata["runtime_evidence"],
                "Prerequisites or runtime evidence changed before apply.")
        exclusive_file(used, encode({"approval": approval}))
        (record / "apply-started").touch(exist_ok=False)
        if stage in ROOTS:
            require(sha(plan.read_bytes()) == metadata["plan_sha256"], "Saved plan changed immediately before apply.")
            if stage == "cluster-closed":
                self.persist_legacy_receipt(record, metadata, approval, before)
            if stage == "infrastructure":
                require(self.reviewed_archive(document, record, restore=True) == metadata["archive_sha256"],
                        "Reviewed archive changed immediately before apply.")
            if root == "aws-cluster":
                self.e.begin_cluster_apply(document, metadata["record_id"])
            self.c.verified_tofu(root, "apply", plan, receipt_sha256=metadata["receipt_sha256"], open_public_access=self.opens(stage))
            if stage in ("infrastructure", "refresh"):
                self.outputs(refreshed=stage == "refresh")
            elif stage in ("argocd", "cluster-closed", "certificate-issuance", "cluster"):
                if stage == "argocd":
                    state = read_object(self.c.tofu("aws-cluster", "show", "-json"))
                    resources = state["values"]["root_module"]["resources"]
                    revisions = [item["values"] for item in resources if item["address"] == INITIAL_REVISION]
                    require(len(revisions) == 1 and revisions[0].get("input") == revisions[0].get("output") ==
                            metadata["initial_revision"], "The initial revision was not persisted by the bootstrap.")
                self.record_applied(metadata, approval, before)
                self.runtime_check(stage, before, phase="verify")
        elif stage == "candidate-staging":
            arguments = ["--revision", self.e.revision]
            for name in set_aws_revision.DIGESTS:
                arguments.extend((f"--{name}-digest", self.e.digests[name]))
            arguments.extend(("--fhir-validator-identity", self.e.validator))
            self.c.run(sys.executable, "-B", str(TOOLS / "set_aws_revision.py"), *arguments,
                       env=dict(self.c.env, KUBECONFIG=str(before)))
            self.candidate_matches(self.live_root(before))
            self.record_applied(metadata, approval, before)
            self.runtime_check(stage, before, phase="verify")
        elif stage in CERTIFICATE_BOOTSTRAP_STAGES:
            pause = metadata.get("controller_pause")
            with self.paused_controllers(before, pause) if pause else nullcontext():
                self.certificate_bootstrap(stage, before, metadata["bootstrap_approval"],
                                           legacy_receipt=metadata["prerequisites"].get("legacy_migration"))
            self.require_registered(stage, before)
            self.runtime_check(stage, before, phase="verify")
        elif stage == "certificate-first-use":
            manifest, account_sha = self.first_use_manifest(before, record)
            require(account_sha == metadata["service_account_sha256"], "Publisher ServiceAccount changed since review.")
            require(encode(manifest) == (record / "first-use-job.json").read_bytes() == (record / "review.txt").read_bytes(),
                    "Fresh publication inventory or Job manifest changed; plan again.")
            result = read_object(self.c.run("kubectl", "--kubeconfig", str(before), "create",
                                           "-f", str(record / "first-use-job.json"), "-o", "json"))
            require(result["metadata"]["name"] == self.e.certificate["first_use_job"] and
                    result["metadata"]["namespace"] == "trove" and matches(result["metadata"].get("uid"), UID),
                    "The submitted first-use Job identity was not confirmed.")
            exclusive_file(record / "first-use-job-identity.json", encode({"name": result["metadata"]["name"],
                                                                          "uid": result["metadata"]["uid"]}))
            self.runtime_check(stage, before, phase="verify", first_use_job_uid=result["metadata"]["uid"])
        elif stage == "external-credentials":
            require(self.c.external_credentials(apply=True) and self.c.external_credentials(apply=False),
                    "External credentials could not be reconciled.")
        elif stage in GITHUB_STAGES:
            require(self.c.github(apply=True, create=stage == "github-initial-setup"), "GitHub settings could not be reconciled.")
        else:
            self.apply_generated_credentials(metadata, record, approval, used, before)
            self.runtime_check(stage, self.runtime_path(stage), phase="verify")
        if stage in ("infrastructure", "refresh", "external-credentials", *GITHUB_STAGES):
            self.runtime_check(stage, self.runtime_path(stage), phase="verify")
        (record / "apply-completed").touch(exist_ok=False)
        print(f"Applied {stage}. Plan the next stage with fresh outputs.")


def invoke_stage(environment, *arguments):
    command = [sys.executable, str(Path(__file__).resolve()), str(environment.path), *map(str, arguments)]
    process, interrupted = subprocess.Popen(command), False
    while True:
        try:
            status = process.wait()
            break
        except KeyboardInterrupt:
            # Ctrl-C reaches the stage as well. It still starts paused controllers again, for which it needs the tunnel.
            interrupted = True
            print("Waiting until the stage has ended.", flush=True)
    if interrupted:
        raise KeyboardInterrupt
    require(status == 0, f"{arguments[0]} stage stopped.")


def require_terminal(environment, action):
    """Outside dev a person enters the approval of a deletion or an opening. The check is for a terminal, not for who types."""
    require(environment == "dev" or sys.stdin.isatty(), f"Outside dev, enter the approval of {action} at a terminal.")


def approve_interactively(message, approval):
    print(message, flush=True)
    print(f"Approval SHA-256: {approval}", flush=True)
    require(input("Type the exact approval SHA-256 to proceed: ").strip() == approval,
            "Approval declined; setup stopped.")


@contextmanager
def run_tunnel(environment):
    if not environment.private_api:
        yield
        return
    approval = sha(encode(dict(environment.binding(), action="connect-private-api")))
    approve_interactively(f"Open a temporary private Kubernetes API session for {environment.account} / "
                          f"{environment.name} / {environment.region} / {environment.data['hostname']}; "
                          f"identity custody {environment.data['credential_mode']}.", approval)
    private_directory(environment.work)
    ready = environment.work / f"tunnel-{uuid.uuid4().hex}.json"
    command = [sys.executable, str(Path(__file__).resolve()), str(environment.path), "connect", "--ready-file", str(ready)]
    process = subprocess.Popen(command, start_new_session=True)
    try:
        deadline = time.monotonic() + 90
        while not ready.is_file():
            require(process.poll() is None and time.monotonic() < deadline, "Private API connection did not become ready.")
            time.sleep(1)
        evidence = read_object(ready.read_bytes())
        require(process.poll() is None and evidence == {"kubeconfig": str(environment.work / "kubeconfig.json"),
                             "account": environment.account, "environment": environment.name},
                "Private API readiness evidence does not match this environment.")
        yield
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGINT)
        try:
            status = process.wait(timeout=65)
        except subprocess.TimeoutExpired:
            raise Stop("The private API session did not confirm termination; inspect Session Manager.") from None
        require(status == 0, "Private API session cleanup was not confirmed.")


def interactive_run(environment, from_stage=None, resume_intent=None):
    require(sys.stdin.isatty(), "Interactive setup needs a terminal.")
    require(not environment.data["runtime_lifecycle"]["runtime_access_fenced"],
            "Ordinary setup is blocked by the runtime access fence; independent closed recovery is required.")
    validate_resume_intent(from_stage, resume_intent)
    private_directory(environment.work)

    def stage(name, apply=True):
        record = environment.work / f"{name}-{uuid.uuid4().hex}"
        resume = ("--resume-intent", resume_intent) if resume_intent and name == from_stage else ()
        invoke_stage(environment, "plan", name, "--record", record, *resume)
        if apply:
            approval = sha((record / "approval.json").read_bytes())
            approve_interactively(f"Review {record / 'review.txt'} and the estimate before applying {name}.", approval)
            invoke_stage(environment, "apply", name, "--record", record, "--approve", approval, *resume)

    early = ["infrastructure"]
    later = ["refresh", "credentials"]
    if environment.external_kinds():
        later.append("external-credentials")
    later.extend(("argocd", "cluster-closed", "candidate-staging", "certificate-registration", "certificate-issuance"))
    if environment.certificate["source"] == "first-use":
        later.extend(("certificate-first-use", "certificate-ready"))
    later.extend(("cluster", "github-initial-setup" if environment.github_protection else "github", "deployment"))
    stages = early + later
    require(from_stage is None or from_stage in stages, "The requested resume stage is not configured.")
    pending = stages[stages.index(from_stage):] if from_stage else stages
    print("Institutional OIDC registration:", json.dumps(environment.oidc_registration(), sort_keys=True))
    for name in early:
        if name in pending:
            stage(name)
    if any(name in pending for name in later):
        with run_tunnel(environment):
            for name in later:
                if name in pending:
                    stage(name, apply=name != "deployment")
                    if name == "cluster" and environment.activation_record is None:
                        print("The consumers run without public access. Reconcile and verify the databases, add the activation "
                              "evidence, then use run --from-stage cluster.")
                        return
    print("Setup stages completed. The candidate deployment plan is ready for the separate promotion procedure.")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("descriptor", type=Path)
    parser.add_argument("action", choices=("plan", "apply", "connect", "run", "oidc", "record-renewal", "record-deployment"))
    parser.add_argument("stage", nargs="?", choices=STAGES)
    parser.add_argument("--record", type=Path)
    parser.add_argument("--approve")
    parser.add_argument("--candidate", type=Path, help="Published candidate.json of the deployment to record.")
    parser.add_argument("--ready-file", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--from-stage", choices=STAGES, help="Resume interactive setup at this stage.")
    parser.add_argument("--resume-intent", help="Exact pending certificate bootstrap intent after independent lock reconciliation.")
    parser.add_argument("--operator-session", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if args.from_stage and args.action != "run":
        parser.error("--from-stage is only for interactive run")
    if args.resume_intent is not None:
        if args.action not in ("plan", "apply", "run"):
            parser.error("--resume-intent is only for certificate bootstrap plan, apply or run --from-stage")
        validate_resume_intent(args.from_stage if args.action == "run" else args.stage, args.resume_intent)
    if (args.candidate is None) == (args.action == "record-deployment"):
        parser.error("record-deployment requires --candidate, and no other action takes it")
    if args.action == "apply":
        if not (args.stage and args.record and matches(args.approve, r"[0-9a-f]{64}")) or args.ready_file:
            parser.error("apply requires a stage, --record and the exact --approve hash")
        require(args.stage != "deployment", "Deployment is planning-only.")
    elif args.action == "plan":
        if not args.stage or args.approve or args.ready_file:
            parser.error("plan requires a stage and may specify a new record")
    elif args.stage or args.record or (args.approve and args.action not in ("record-renewal", "record-deployment")) or (args.ready_file and args.action != "connect"):
        parser.error("connect, run, record-renewal and record-deployment take no stage, and only the last two take an approval")
    os.umask(0o077)
    environment = Environment(args.descriptor)
    if args.action == "oidc":
        print(json.dumps(environment.oidc_registration(), indent=2))
        return 0
    require(not environment.data["runtime_lifecycle"]["runtime_access_fenced"],
            "Ordinary setup is blocked by the runtime access fence; independent closed recovery is required.")
    if args.action == "apply" and args.stage == "cluster" and environment.activation_record is not None:
        require_terminal(environment.name, "public access")
    if args.action == "run":
        require(not args.operator_session, "Run refreshes the provisioning role for each stage.")
        interactive_run(environment, args.from_stage, args.resume_intent)
        return 0
    if not args.operator_session:
        arguments = list(sys.argv[1:] if argv is None else argv)
        command = [str(OPERATOR), sys.executable, str(Path(__file__).resolve()), *arguments, "--operator-session"]
        # Replace the launcher so Ctrl-C reaches the session owner directly.
        os.execve(str(OPERATOR), command, dict(os.environ, TROVE_ENVIRONMENT=environment.name))
    commands = Commands(environment)
    setup = Setup(environment, commands, args.resume_intent)
    private_directory(environment.work)
    ledger = environment.ledger()
    checkout_lock = GLOBAL_ROOT / f"checkout-{sha(str(REPO.resolve()).encode())}.lock"
    with lock_file(ledger / "operator.lock"), lock_file(checkout_lock):
        setup.source()
        setup.preflight()
        if args.action in ("connect", "record-renewal", "record-deployment"):
            setup.initialize()
            if args.action == "record-renewal":
                setup.record_renewal(args.approve)
            elif args.action == "record-deployment":
                setup.record_deployment(args.candidate, args.approve)
        else:
            if args.action == "apply":
                record = args.record.resolve()
                require(record.parent == environment.work and record.is_dir(), "Use a record from this operator directory.")
                private_directory(record)
                setup.approval(args.stage, record, args.approve)
            elif args.record:
                record = args.record.resolve()
                require(record.parent == environment.work and not record.exists(), "Use a new record in this operator directory.")
                record.mkdir(mode=0o700)
            else:
                record = Path(tempfile.mkdtemp(prefix=f"{args.stage}-", dir=environment.work))
            if args.stage not in GITHUB_STAGES or setup.state_objects()["aws"] is not None:
                setup.initialize()
            if args.action == "plan":
                setup.plan(args.stage, record)
            else:
                setup.apply(args.stage, record, args.approve)
    if args.action == "connect":
        if args.ready_file:
            require(args.ready_file.resolve().parent == environment.work and not args.ready_file.exists(),
                    "The readiness record must be new and local to this environment.")
        # A tunnel is independent of the stage lock and owns the sole local port until cleanup.
        with lock_file(GLOBAL_ROOT / "private-api-8443.lock"):
            setup.connect(args.ready_file)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Stop, OSError, ValueError, KeyError, TypeError, argparse.ArgumentTypeError, EOFError) as error:
        sys.exit(str(error) if isinstance(error, Stop) else INVALID)
    except KeyboardInterrupt:
        sys.exit("Operator stopped setup.")
