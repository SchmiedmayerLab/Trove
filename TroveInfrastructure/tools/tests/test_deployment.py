# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check the rendered deployment contract, not just individual YAML fragments."""

import contextlib
import copy
import datetime
import hashlib
import io
import json
from ipaddress import ip_network
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
import urllib.error
import urllib.parse

from lupa import lua51
import yaml

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import archive_generation  # noqa: E402
import bootstrap_aws_certificate  # noqa: E402
import recover_aws_environment  # noqa: E402
import run_aws_procedure  # noqa: E402
import set_aws_revision  # noqa: E402
import setup_aws_environment  # noqa: E402


ROOT = Path(__file__).resolve().parents[2]
OWNER = "trove-postgres-credentials"
RUNTIME = "trove-postgres-runtime-credentials"
CLEANUP = "trove-postgres-cleanup-credentials"
EXTENSION_IMAGE = (r"^ghcr\.io/schmiedmayerlab/trove-timescaledb-oss:2\.32\.3-18-sha-[0-9a-f]{40}-\d+-\d+"
                   r"@sha256:[0-9a-f]{64}$")


# Stands in for the AWS CLI of the artifact copy job. The backup bucket keeps every version of an object, and any
# command or option other than the ones below, such as a deletion, fails.
BACKUP_AWS = """\
#!{python}
import json, os, sys
path, arguments = os.environ["STORE"], sys.argv[1:]
store = json.load(open(path))
if arguments == ["secretsmanager", "describe-secret", "--secret-id", "source-identity-keyring", "--query",
                 "{{Name: Name, VersionIdsToStages: VersionIdsToStages}}", "--output", "json"]:
    print(json.dumps({{"Name": "source-identity-keyring", "VersionIdsToStages": store["keyring"]}}))
elif arguments[:2] == ["s3", "cp"] and arguments[4:] == ["--only-show-errors"]:
    key = arguments[3].removeprefix("s3://backups/")
    store["backups"].setdefault(key, []).append(open(arguments[2]).read())
elif arguments == ["s3", "sync", "s3://artifacts", "s3://backups/artifacts", "--copy-props", "metadata-directive",
                   "--no-progress", "--only-show-errors"]:
    if store["sync_fails"]:
        sys.exit(1)
    for key, content in store["artifacts"].items():
        versions = store["backups"].setdefault("artifacts/" + key, [])
        if versions[-1:] != [content]:
            versions.append(content)
else:
    sys.exit("Unexpected command: " + " ".join(arguments))
json.dump(store, open(path, "w"))
"""


def named(documents, kind, name):
    matches = [item for item in documents if item["kind"] == kind and item["metadata"]["name"] == name]
    if len(matches) != 1:
        raise AssertionError(f"Expected exactly one {kind}/{name}, found {len(matches)}")
    return matches[0]


def render(path):
    standalone = os.environ.get("TROVE_TEST_KUSTOMIZE")
    command = [standalone, "build"] if standalone else ["kubectl", "kustomize"]
    result = subprocess.run(
        [*command, str(path)], capture_output=True, text=True, check=True, timeout=30,
    )
    return list(yaml.safe_load_all(result.stdout))


def undigested_images(value):
    """Return every image reference in rendered documents that does not name a digest."""
    if isinstance(value, list):
        return [reference for item in value for reference in undigested_images(item)]
    if not isinstance(value, dict):
        return []
    found = []
    for key, item in value.items():
        if key in ("image", "imageName", "reference") and isinstance(item, str):
            if re.search(r"@sha256:[0-9a-f]{64}$", item) is None:
                found.append(item)
        else:
            found.extend(undigested_images(item))
    return found


def copy_tree(directory):
    copy = Path(directory) / "TroveInfrastructure"
    shutil.copytree(ROOT, copy, ignore=shutil.ignore_patterns(".terraform", "*.tfstate*"))
    return copy


def render_source(tree, source):
    """Render an Application source in a copied tree the way Argo CD's kustomize support does.

    Argo CD runs `kustomize edit add annotation` for commonAnnotations, which fails on a
    key the kustomization already has unless forceCommonAnnotations adds `--force`,
    `kustomize edit set image` for images, and appends patches.
    """
    path = tree / Path(source["path"]).relative_to("TroveInfrastructure")
    options = source.get("kustomize", {})
    kustomization = yaml.safe_load((path / "kustomization.yaml").read_text())
    if "commonAnnotations" in options:
        existing = kustomization.setdefault("commonAnnotations", {})
        if set(existing) & set(options["commonAnnotations"]) and not options.get("forceCommonAnnotations"):
            raise ValueError("annotation already in kustomization file; Argo CD needs forceCommonAnnotations")
        existing.update(options["commonAnnotations"])
    for image in options.get("images", []):
        name, digest = image.split("@")
        entries = [entry for entry in kustomization.get("images", []) if entry["name"] != name]
        kustomization["images"] = entries + [{"name": name, "digest": digest}]
    kustomization["patches"] = kustomization.get("patches", []) + options.get("patches", [])
    if options.get("components"):
        kustomization["components"] = kustomization.get("components", []) + options["components"]
    (path / "kustomization.yaml").write_text(yaml.safe_dump(kustomization))
    return render(path)

# Test site values in the form terraform/aws-cluster/site.tf passes them to the template.
SITE_VALUES = {
    "infrastructure_overlay": "aws-dev",
    "recovery_mode": "bounded",
    "archive_generation": "20000000-0000-4000-8000-000000000002",
    "trove_db_recovery_source": "",
    "keycloak_db_recovery_source": "",
    "apps_overlay": "aws-dev",
    "public_access": "true",
    "certificate_publisher_suspended": "false",
    "hostname": "test.trove.example.net",
    "region": "eu-central-1",
    "cluster_name": "trove-test",
    "vpc_id": "vpc-0a1b2c3d4e5f60718",
    "hosted_zone_id": "Z0123456789EXAMPLE",
    "server_role_arn": "arn:aws:iam::111122223333:role/trove-test-server",
    "secret_reader_role_arn": "arn:aws:iam::111122223333:role/trove-test-secret-reader",
    "certificate_environment": "test",
    "certificate_secret_arn": "arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf",
    "certificate_publisher_role_arn": "arn:aws:iam::111122223333:role/trove-test-certificate-publisher",
    "certificate_generation": "disabled",
    "cert_manager_role_arn": "arn:aws:iam::111122223333:role/trove-test-cert-manager",
    "load_balancer_controller_role_arn": "arn:aws:iam::111122223333:role/trove-test-load-balancer-controller",
    "artifact_bucket": "trove-test-artifacts-20260101",
    "backup_bucket": "trove-test-backups-20260101",
    "trove_db_backup_role_arn": "arn:aws:iam::111122223333:role/trove-test-trove-db-backup",
    "keycloak_db_backup_role_arn": "arn:aws:iam::111122223333:role/trove-test-keycloak-db-backup",
    "artifact_backup_role_arn": "arn:aws:iam::111122223333:role/trove-test-artifact-backup",
    "artifact_cleanup_role_arn": "arn:aws:iam::111122223333:role/trove-test-artifact-cleanup",
    "backup_alert_role_arn": "arn:aws:iam::111122223333:role/trove-test-backup-alert",
    "backup_alert_topic_arn": "arn:aws:sns:eu-central-1:111122223333:trove-test-spend-reports",
    "load_balancer_subnets": "subnet-0aaaaaaaaaaaaaaaa,subnet-0bbbbbbbbbbbbbbbb",
    "load_balancer_allocations": "eipalloc-0aaaaaaaaaaaaaaaa,eipalloc-0bbbbbbbbbbbbbbbb",
    "default_tags": json.dumps({"Environment": "test", "Project": "Trove"}),
    "load_balancer_peers": json.dumps([{"ipBlock": {"cidr": f"{address}/32"}} for address in ("16.0.0.10", "16.0.0.11")]),
    "storage_endpoint_peers": json.dumps([{"ipBlock": {"cidr": f"10.20.32.{host}/32"}} for host in (20, 21, 22, 23)]),
    "sts_peers": json.dumps([{"ipBlock": {"cidr": f"10.20.{subnet}.21/32"}} for subnet in (32, 64)]),
    "secrets_manager_peers": json.dumps([{"ipBlock": {"cidr": f"10.20.{subnet}.30/32"}} for subnet in (32, 64)]),
    "keyring_secret": "source-identity-keyring",
    "infrastructure_components": "[]",
    "identity_provider_settings": "{}",
    "identity_claim": json.dumps(""),
    "team_invitation_domains": json.dumps(""),
    "initial_teams": json.dumps(""),
    "initial_teams_digest": hashlib.sha256(b"").hexdigest(),
    "apps_components": "[]",
    "inference_provider_settings": "{}",
    "database_operator_role_arn": "arn:aws:iam::111122223333:role/trove-test-database-operator",
    "inference_routes_digest": hashlib.sha256(b"").hexdigest(),
    "inference_provider_peers": json.dumps([{"ipBlock": {"cidr": "0.0.0.0/0", "except": [
        "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]}}]),
    "inference_provider_port": "443",
    "directory_settings": "{}",
    "directory_settings_digest": hashlib.sha256(b"{}").hexdigest(),
    "directory_port": "636",
}
# What terraform/modules/identity-provider renders for its test values; its tests compare the two.
# The Pod spec fields of the artifact copy. Others, such as a scheduler, node, topology, runtime class or priority, need review.
COPY_POD_FIELDS = {"serviceAccountName", "restartPolicy", "enableServiceLinks", "securityContext", "volumes", "containers"}
# The fields of the copy container. Others, such as environment sources, probes or ports, need review.
COPY_CONTAINER_FIELDS = {"name", "image", "command", "env", "securityContext", "resources", "volumeMounts"}
# The copy runs as nobody and reads the web identity token as that group.
COPY_POD_SECURITY = {"runAsNonRoot": True, "runAsUser": 65534, "runAsGroup": 65534, "fsGroup": 65534,
                     "seccompProfile": {"type": "RuntimeDefault"}}
COPY_SECURITY = {"readOnlyRootFilesystem": True, "allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}
COPY_RESOURCES = {"requests": {"cpu": "50m", "memory": "128Mi"}, "limits": {"cpu": "500m", "memory": "512Mi"}}
IDENTITY_PROVIDER_SETTINGS = json.loads((ROOT / "terraform/modules/identity-provider/tests/identity-provider-settings.json").read_text())
IDENTITY_PROVIDER_SITE_VALUES = {
    **SITE_VALUES,
    "infrastructure_components": json.dumps(["../components/identity-provider"]),
    "identity_provider_settings": json.dumps(IDENTITY_PROVIDER_SETTINGS),
    "identity_claim": json.dumps("preferred_username"),
    "team_invitation_domains": json.dumps("example.edu"),
}
# What terraform/modules/directory renders for a directory with StartTLS on port 3389.
DIRECTORY_SETTINGS = {
    "DIRECTORY_URL": "ldap://directory.example.edu:3389", "DIRECTORY_BIND_DN": "cn=trove,ou=applications,dc=example,dc=edu",
    "DIRECTORY_BIND_PASSWORD_FILE": "/run/secrets/directory/password", "DIRECTORY_SEARCH_BASE": "ou=people,dc=example,dc=edu",
    "DIRECTORY_IDENTITY_ATTRIBUTE": "uid", "DIRECTORY_NAME_ATTRIBUTE": "displayName", "DIRECTORY_EMAIL_ATTRIBUTE": "mail",
    "DIRECTORY_OBJECT_CLASS": "person", "DIRECTORY_RESULT_FIELDS": "name",
}
DIRECTORY_SITE_VALUES = {
    **SITE_VALUES,
    "infrastructure_components": json.dumps(["../components/directory"]),
    "directory_settings": json.dumps(DIRECTORY_SETTINGS),
    "directory_settings_digest": hashlib.sha256(json.dumps(DIRECTORY_SETTINGS).encode()).hexdigest(),
    "directory_port": "3389",
}
# Committed placeholders of the AWS overlays; none may survive the site values and a deployment.
PLACEHOLDERS = ("trove.example.org", "000000000000", "-REPLACE", "REPLACE_", "replace-me", "us-west-2", "192.0.2.", "198.51.100.",
                "203.0.113.", "DEPLOYMENT_REVISION", "sha256:" + "0" * 64, "console.troveplatform.org", "34.182.76.103")
SITE_TEMPLATE = ROOT / "terraform/aws-cluster/site-patches.yaml.tftpl"


def site_patches(values):
    """Render the site template's nested conditions, innermost first, and its plain interpolations."""
    condition = re.compile(r'^%\{ if ([a-z_]+) (==|!=) "([a-z]*)" }\n((?:(?!%\{).*\n)*)%\{ endif }\n', re.MULTILINE)
    template, count = SITE_TEMPLATE.read_text(), 1
    while count:
        template, count = condition.subn(
            lambda match: match[4] if (values[match[1]] == match[3]) == (match[2] == "==") else "", template)
    if "%{" in template:
        raise AssertionError("Unexpected site template conditions")
    return yaml.safe_load(re.sub(r"\$\{([a-z_]+)\}", lambda match: values[match.group(1)], template))


def render_site(values, annotations):
    """Render the AWS root with site values and annotations, then each child that has a path."""
    root = yaml.safe_load((ROOT / "argocd-apps/aws/root-app.yaml").read_text())
    source = {**root["spec"]["source"], "targetRevision": annotations["troveplatform.org/revision"],
              "kustomize": {"patches": site_patches(values), "commonAnnotations": annotations,
                            "forceCommonAnnotations": True}}
    with tempfile.TemporaryDirectory() as directory:
        tree = copy_tree(directory)
        root_documents = render_source(tree, source)
        applications = applications_of(root_documents)
        children = {application["metadata"]["name"]: render_source(tree, application["spec"]["source"])
                    for application in applications if "path" in application["spec"].get("source", {})}
    return root_documents, applications, children


def deployment_annotations(revision="0123456789abcdef0123456789abcdef01234567"):
    annotations = {"troveplatform.org/revision": revision, "troveplatform.org/fhir-validator-identity": f"sha256:{'c' * 64}"}
    annotations.update({f"troveplatform.org/{name}-digest": f"sha256:{'a' * 64}"
                        for name in ("server", "web", "fhir-validator", "document-extractor")})
    return annotations


VARIABLE = re.compile(r"\$\(env:([A-Z_]+)(:-([^)]*))?\)")


def substituted(text, environment):
    """Substitute a realm file the way keycloak-config-cli does for JSON: as text, before parsing, recursively."""
    def lookup(match):
        name, default = match.group(1), match.group(3)
        if name not in environment and default is None:
            raise KeyError(f"{name} is undefined")
        return VARIABLE.sub(lookup, environment.get(name, default))

    return json.loads(VARIABLE.sub(lookup, text))


def realm_import(documents):
    """Return the participant and researcher realms that the rendered keycloak-config-cli Job imports, and its environment."""
    job = named(documents, "Job", "keycloak-config-cli")
    container, = job["spec"]["template"]["spec"]["containers"]
    environment = {}
    for source in container.get("envFrom", []):
        environment.update(named(documents, "ConfigMap", source["configMapRef"]["name"])["data"])
    for entry in container["env"]:
        reference = entry.get("valueFrom", {}).get("secretKeyRef")
        environment[entry["name"]] = f"secret {reference['name']}/{reference['key']}" if reference else entry["value"]
    files = named(documents, "ConfigMap", "keycloak-realm-config")["data"]
    assert sorted(files) == ["participant-realm.json", "researcher-realm.json"], files
    return (substituted(files["participant-realm.json"], environment), substituted(files["researcher-realm.json"], environment),
            environment)


def merged(base, override):
    if not isinstance(base, dict) or not isinstance(override, dict):
        return override
    return {**base, **{key: merged(base.get(key), value) for key, value in override.items()}}


def applications_of(documents):
    return [document for document in documents if document["kind"] == "Application"]


def selects(selector, labels):
    """Return whether a Kubernetes label selector selects a pod with these labels."""
    if not all(labels.get(key) == value for key, value in selector.get("matchLabels", {}).items()):
        return False
    for expression in selector.get("matchExpressions", []):
        key, operator, values = expression["key"], expression["operator"], expression.get("values", [])
        if not {"In": key in labels and labels[key] in values, "NotIn": labels.get(key) not in values,
                "Exists": key in labels, "DoesNotExist": key not in labels}[operator]:
            return False
    return True


def secrets(container):
    return {entry["valueFrom"]["secretKeyRef"]["name"] for entry in container.get("env", [])
            if "secretKeyRef" in entry.get("valueFrom", {})}


class DeploymentContractTests(unittest.TestCase):
    def test_infrastructure_uses_server_side_diff_without_ignoring_desired_fields(self):
        application = yaml.safe_load((ROOT / "argocd-apps/base/infrastructure.yaml").read_text())
        self.assertEqual(application["metadata"]["annotations"]["argocd.argoproj.io/compare-options"],
                         "ServerSideDiff=true")
        self.assertNotIn("ignoreDifferences", application["spec"])

    def test_development_ingress_ports_match_the_network_policy(self):
        values = yaml.safe_load((ROOT / "argocd-apps/dev/traefik-values.yaml").read_text())
        ingress = named(self.rendered["infrastructure", "dev"], "NetworkPolicy", "allow-external-to-traefik")
        ports = {port["port"] for rule in ingress["spec"]["ingress"] for port in rule["ports"]}
        self.assertEqual(ports, {values["ports"]["web"]["port"], values["ports"]["websecure"]["port"]})
        self.assertEqual(values["ports"]["web"]["nodePort"], 30080)
        self.assertEqual(values["ports"]["websecure"]["nodePort"], 30443)

    def test_researcher_realms_hold_no_team_groups_or_researcher_role(self):
        # Trove stores teams, memberships and study grants; the realms authenticate and grant no team access.
        environment = {"WEB_URL": "https://example.org", "SERVER_CLIENT_SECRET": "x"}
        for path in (ROOT / "docker/keycloak/researcher-realm.json", ROOT / "infrastructure/dev/realm/researcher-realm.json",
                     ROOT / "infrastructure/base/keycloak/realm/researcher-realm.json"):
            with self.subTest(path=path):
                realm = substituted(path.read_text(), environment)
                self.assertEqual([group["name"] for group in realm.get("groups", [])], [] if "docker" in str(path) else ["ArgoCDAdmins"])
                self.assertNotIn("trove-researcher", {role["name"] for role in realm.get("roles", {}).get("realm", [])})
                for user in realm.get("users", []):
                    self.assertNotIn("trove-researcher", user.get("realmRoles", []))
                    self.assertFalse([group for group in user.get("groups", []) if group != "/ArgoCDAdmins"])
                scopes = {scope["name"]: scope for scope in realm["clientScopes"]}
                for client in realm["clients"]:
                    if client["clientId"] != "argocd":
                        self.assertNotIn("groups", client.get("defaultClientScopes", []), client["clientId"])
                    if not client["clientId"].startswith("trove-"):
                        continue
                    # The server decodes sub, email and roles from every researcher token.
                    mappers = client.get("protocolMappers", []) + [
                        mapper for name in client.get("defaultClientScopes", []) if name in scopes
                        for mapper in scopes[name].get("protocolMappers", [])]
                    kinds = {mapper["protocolMapper"] for mapper in mappers}
                    claims = {mapper.get("config", {}).get("claim.name") for mapper in mappers}
                    self.assertIn("oidc-sub-mapper", kinds, client["clientId"])
                    self.assertLessEqual({"email", "roles"}, claims, client["clientId"])

    def test_researcher_tokens_carry_what_team_invitations_read(self):
        # Invitations match the username claim or a verified email address and record the names; the researcher realm
        # sends no verification mail, and only an administrator changes a username.
        environment = {"WEB_URL": "https://example.org", "SERVER_CLIENT_SECRET": "x"}
        expected = {("oidc-usermodel-attribute-mapper", "email", "email"),
                    ("oidc-usermodel-property-mapper", "emailVerified", "email_verified"),
                    ("oidc-usermodel-attribute-mapper", "username", "preferred_username"),
                    ("oidc-usermodel-attribute-mapper", "firstName", "given_name"),
                    ("oidc-usermodel-attribute-mapper", "lastName", "family_name"),
                    ("oidc-full-name-mapper", None, None)}
        for path in (ROOT / "docker/keycloak/researcher-realm.json", ROOT / "infrastructure/dev/realm/researcher-realm.json",
                     ROOT / "infrastructure/base/keycloak/realm/researcher-realm.json"):
            with self.subTest(path=path):
                realm = substituted(path.read_text(), environment)
                self.assertIs(realm["verifyEmail"], False)
                # The disabled built-in action also skips a verification step that an account already has stored.
                verify_email, = [action for action in realm["requiredActions"] if action["alias"] == "VERIFY_EMAIL"]
                self.assertEqual(verify_email, {"alias": "VERIFY_EMAIL", "name": "Verify Email", "providerId": "VERIFY_EMAIL",
                                                "enabled": False, "defaultAction": False, "priority": 50})
                self.assertIs(realm["editUsernameAllowed"], False)
                identity = next(scope for scope in realm["clientScopes"] if scope["name"] == "trove-identity")
                mappers = {(item["protocolMapper"], item["config"].get("user.attribute"), item["config"].get("claim.name"))
                           for item in identity["protocolMappers"]}
                self.assertLessEqual(expected, mappers)
                for item in identity["protocolMappers"]:
                    self.assertEqual({key: item["config"].get(key) for key in ("id.token.claim", "access.token.claim")},
                                     {"id.token.claim": "true", "access.token.claim": "true"}, item["name"])
                for client in realm["clients"]:
                    if client["clientId"].startswith("trove-"):
                        self.assertIn("trove-identity", client["defaultClientScopes"], client["clientId"])
                profile, = realm["components"]["org.keycloak.userprofile.UserProfileProvider"]
                attributes = {item["name"]: item for item in json.loads(profile["config"]["kc.user.profile.config"][0])["attributes"]}
                self.assertEqual(attributes["username"]["permissions"]["edit"], ["admin"])
                # Local accounts have verified addresses in one domain, example.com.
                for user in realm.get("users", []):
                    if not user.get("serviceAccountClientId"):
                        self.assertTrue(user["email"].endswith("@example.com") and user["emailVerified"], user["username"])

    def test_local_stacks_list_the_domain_of_their_accounts_for_invitations(self):
        compose = yaml.safe_load((ROOT / "docker/docker-compose.yml").read_text())
        self.assertEqual(compose["services"]["server"]["environment"]["TEAM_INVITATION_DOMAINS"], "${TEAM_INVITATION_DOMAINS}")
        self.assertEqual(compose["services"]["server"]["environment"]["INITIAL_TEAMS"], "${INITIAL_TEAMS:-}")
        self.assertIn("TEAM_INVITATION_DOMAINS=example.com\n", (ROOT / "docker/.env.example").read_text())
        server = named(self.rendered["apps", "dev"], "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(server["TEAM_INVITATION_DOMAINS"], "example.com")
        self.assertNotIn("KEYCLOAK_IDENTITY_CLAIM", server)
        self.assertIn("TEAM_INVITATION_DOMAINS=example.com \\\n", (ROOT.parent / "TroveiOS/scripts/start-ui-test-stack.sh").read_text())

    def test_participants_and_researchers_sign_in_to_separate_realms(self):
        environment = {"WEB_URL": "https://example.org", "SERVER_CLIENT_SECRET": "x"}
        researcher_clients = {"trove-web", "trove-cli", "trove-draft-editor", "trove-server", "argocd", "admin-cli"}
        for directory, participant_path, researcher_path in (
                ("base", "infrastructure/base/keycloak/realm/participant-realm.json",
                 "infrastructure/base/keycloak/realm/researcher-realm.json"),
                ("dev", "infrastructure/dev/realm/participant-realm.json", "infrastructure/dev/realm/researcher-realm.json"),
                ("docker", "docker/keycloak/participant-realm.json", "docker/keycloak/researcher-realm.json")):
            with self.subTest(directory=directory):
                participant = substituted((ROOT / participant_path).read_text(), environment)
                researcher = substituted((ROOT / researcher_path).read_text(), environment)
                # The Compose stack's password-grant client exists in both realms for its scripts.
                development = {"trove-dev-cli"} if directory == "docker" else set()
                self.assertEqual((participant["realm"], researcher["realm"]), ("trove", "trove-researchers"))
                # Participants register and reset their passwords in their own realm, which has no other population.
                self.assertTrue(participant["registrationAllowed"])
                self.assertTrue(participant["resetPasswordAllowed"])
                self.assertEqual({client["clientId"] for client in participant["clients"]}, {"trove-app"} | development)
                self.assertEqual({role["name"] for role in participant["roles"]["realm"]}, {"default-roles-trove", "trove-participant"})
                self.assertNotIn("groups", participant)
                self.assertFalse(participant.get("identityProviders"))
                self.assertFalse(participant.get("authenticationFlows"))
                self.assertFalse([user for user in participant.get("users", [])
                                  if set(user.get("realmRoles", [])) - {"trove-participant"} or user.get("groups")])
                # Researchers neither register nor reset passwords; accounts come from an operator or the identity provider.
                self.assertFalse(researcher["registrationAllowed"])
                self.assertFalse(researcher["resetPasswordAllowed"])
                self.assertEqual({client["clientId"] for client in researcher["clients"]}, researcher_clients | development)
                roles = {role["name"] for role in researcher.get("roles", {}).get("realm", [])}
                self.assertNotIn("trove-participant", roles)
                self.assertNotIn("trove-researcher", roles)
                self.assertFalse([user for user in researcher.get("users", []) if "trove-participant" in user.get("realmRoles", [])])
                # Keycloak's command line client issues no token for a password in the researcher realm.
                admin_cli, = [client for client in researcher["clients"] if client["clientId"] == "admin-cli"]
                self.assertIs(admin_cli["directAccessGrantsEnabled"], False)
                # The provider or an operator owns the email address of a researcher account; its holder cannot change it.
                profile, = researcher["components"]["org.keycloak.userprofile.UserProfileProvider"]
                attributes = {item["name"]: item for item in json.loads(profile["config"]["kc.user.profile.config"][0])["attributes"]}
                self.assertEqual(attributes["email"]["permissions"]["edit"], ["admin"])
                # The default role gives no account the offline_access role, so no client of the realm, also none that
                # Keycloak creates itself, issues an offline token.
                self.assertEqual(researcher["defaultRole"]["name"], "default-roles-trove-researchers")
                self.assertNotIn("offline_access", json.dumps(researcher["defaultRole"]))
                default_role, = [role for role in researcher["roles"]["realm"] if role["name"] == researcher["defaultRole"]["name"]]
                self.assertEqual(default_role["composites"], researcher["defaultRole"]["composites"])
                # No researcher client can request an offline token, which would outlive the realm's session limit.
                self.assertFalse([client["clientId"] for client in researcher["clients"]
                                  if "offline_access" in client.get("defaultClientScopes", []) + client.get("optionalClientScopes", [])])
                for realm in (participant, researcher):
                    self.assertFalse([client for client in realm["clients"] if "authenticationFlowBindingOverrides" in client])
                    api = next(scope for scope in realm["clientScopes"] if scope["name"] == "trove-api")
                    self.assertNotIn("oidc-usersessionmodel-note-mapper", {mapper["protocolMapper"] for mapper in api["protocolMappers"]})

    def test_keycloak_mounts_the_theme_that_every_realm_names(self):
        theme = ROOT / "infrastructure/base/keycloak/theme"
        files = sorted(str(path.relative_to(theme)) for path in theme.rglob("*") if path.is_file())
        for environment in ("dev", "prod", "aws"):
            with self.subTest(environment=environment):
                documents = self.rendered["infrastructure", environment]
                keycloak = named(documents, "Deployment", "keycloak")["spec"]["template"]["spec"]
                container, = keycloak["containers"]
                mount, = [item for item in container["volumeMounts"] if item["mountPath"] == "/opt/keycloak/themes/trove"]
                self.assertIs(mount["readOnly"], True)
                volume = next(item for item in keycloak["volumes"] if item["name"] == mount["name"])["configMap"]
                # A changed theme renames the ConfigMap and so starts new pods; Keycloak caches themes until it restarts.
                self.assertRegex(volume["name"], r"^keycloak-theme-[a-z0-9]{10}$")
                data = named(documents, "ConfigMap", volume["name"])["data"]
                self.assertEqual(sorted(item["path"] for item in volume["items"]), files)
                self.assertEqual(sorted(data), sorted(item["key"] for item in volume["items"]))
                for item in volume["items"]:
                    self.assertEqual(item["key"], item["path"].replace("/", "_"))
                    self.assertEqual(data[item["key"]], (theme / item["path"]).read_text())
                # Kubernetes refuses a ConfigMap over 1 MiB; the theme stays far below it.
                self.assertLess(sum(len(value.encode()) for value in data.values()), 256 * 1024)
        compose = yaml.safe_load((ROOT / "docker/docker-compose.yml").read_text())
        self.assertIn("../infrastructure/base/keycloak/theme:/opt/keycloak/themes/trove:ro", compose["services"]["keycloak"]["volumes"])
        environment = {"WEB_URL": "https://example.org", "SERVER_CLIENT_SECRET": "x"}
        for path in sorted((ROOT / "docker/keycloak").glob("*-realm.json")) + sorted((ROOT / "infrastructure").glob("*/realm/*-realm.json")) \
                + sorted((ROOT / "infrastructure/base/keycloak/realm").glob("*-realm.json")):
            with self.subTest(path=str(path.relative_to(ROOT))):
                realm = substituted(path.read_text(), environment)
                # The account console stays Keycloak's own.
                self.assertEqual({key: realm.get(key) for key in ("displayName", "loginTheme", "emailTheme", "accountTheme")},
                                 {"displayName": "Trove", "loginTheme": "trove", "emailTheme": "trove", "accountTheme": None})

    def test_server_dashboard_and_argo_cd_name_the_realm_of_their_population(self):
        researcher = json.loads((ROOT / "docker/keycloak/researcher-realm.json").read_text())["realm"]
        participant = json.loads((ROOT / "docker/keycloak/participant-realm.json").read_text())["realm"]
        for environment in ("dev", "prod", "aws"):
            with self.subTest(environment=environment):
                apps = self.rendered["apps", environment]
                server = named(apps, "ConfigMap", "trove-server-config")["data"]
                self.assertEqual((server["KEYCLOAK_RESEARCHER_REALM"], server["KEYCLOAK_PARTICIPANT_REALM"]), (researcher, participant))
                self.assertTrue(server["KEYCLOAK_RESEARCHER_ISSUER"].endswith(f"/realms/{researcher}"))
                self.assertTrue(server["KEYCLOAK_PARTICIPANT_ISSUER"].endswith(f"/realms/{participant}"))
                self.assertFalse({"KEYCLOAK_REALM", "KEYCLOAK_ISSUER"} & set(server))
                # The dashboard signs researchers in.
                self.assertEqual(named(apps, "ConfigMap", "trove-web-config")["data"]["VITE_KEYCLOAK_REALM"], researcher)
        for environment in ("dev", "prod"):
            with self.subTest(argo_cd=environment):
                values = yaml.safe_load((ROOT / f"bootstrap/helm-values/{environment}.yaml").read_text())
                oidc = yaml.safe_load(values["configs"]["cm"]["oidc.config"])
                self.assertTrue(oidc["issuer"].endswith(f"/realms/{researcher}"))

    def test_each_serving_overlay_names_the_platform_administrator_role(self):
        for site in ("dev", "prod", "gke", "aws"):
            with self.subTest(site=site):
                apps = render(ROOT / "apps" / site) if site == "gke" else self.rendered["apps", site]
                server = named(apps, "ConfigMap", "trove-server-config")["data"]
                self.assertEqual(server["KEYCLOAK_PLATFORM_ADMIN_ROLE"], "trove-platform-admin")
        self.assertNotIn("INFERENCE_PLATFORM_ADMIN_ROLE", json.dumps(self.rendered["apps", "aws"]))
        compose = yaml.safe_load((ROOT / "docker/docker-compose.yml").read_text())
        self.assertEqual(compose["services"]["server"]["environment"]["KEYCLOAK_PLATFORM_ADMIN_ROLE"], "${KEYCLOAK_PLATFORM_ADMIN_ROLE}")
        self.assertIn("KEYCLOAK_PLATFORM_ADMIN_ROLE=trove-platform-admin\n", (ROOT / "docker/.env.example").read_text())

    def test_local_realms_seed_one_platform_administrator(self):
        # Only admin@example.com administers the platform; the team administrator and the researcher do not.
        environment = {"WEB_URL": "https://example.org", "SERVER_CLIENT_SECRET": "x"}
        for path in (ROOT / "docker/keycloak/researcher-realm.json", ROOT / "infrastructure/dev/realm/researcher-realm.json"):
            with self.subTest(path=path):
                realm = substituted(path.read_text(), environment)
                self.assertIn("trove-platform-admin", {role["name"] for role in realm["roles"]["realm"]})
                holders = {user["username"] for user in realm["users"] if "trove-platform-admin" in user.get("realmRoles", [])}
                self.assertEqual(holders, {"admin@example.com"})
                accounts = {user["username"]: user for user in realm["users"]}
                self.assertLessEqual({"admin@example.com", "leland@example.com", "jane@example.com"}, set(accounts))
                # The platform administrator signs in with a local password like the other seeded accounts.
                self.assertEqual(accounts["admin@example.com"]["credentials"], accounts["leland@example.com"]["credentials"])

    def test_only_the_server_client_can_obtain_admin_api_tokens(self):
        # Since 26.8.2, Keycloak rejects Admin REST API tokens without the kc-admin-api scope.
        environment = {"WEB_URL": "https://example.org", "SERVER_CLIENT_SECRET": "x"}
        for path in (ROOT / "docker/keycloak/participant-realm.json", ROOT / "docker/keycloak/researcher-realm.json",
                     ROOT / "infrastructure/base/keycloak/realm/participant-realm.json",
                     ROOT / "infrastructure/base/keycloak/realm/researcher-realm.json",
                     ROOT / "infrastructure/dev/realm/participant-realm.json",
                     ROOT / "infrastructure/dev/realm/researcher-realm.json"):
            with self.subTest(path=path):
                realm = substituted(path.read_text(), environment)
                admin_clients = {client["clientId"] for client in realm["clients"]
                                 if "kc-admin-api" in client.get("defaultClientScopes", [])
                                 + client.get("optionalClientScopes", [])}
                accounts = [user for user in realm.get("users", []) if user.get("serviceAccountClientId")]
                if realm["realm"] == "trove":
                    # The server reads no participant account.
                    self.assertEqual((admin_clients, accounts), (set(), []))
                    continue
                self.assertEqual(admin_clients, {"trove-server"})
                account, = accounts
                self.assertEqual(account["serviceAccountClientId"], "trove-server")
                self.assertEqual(account["clientRoles"], {"realm-management": ["view-users"]})
                self.assertNotIn("realmRoles", account)

    def test_local_cluster_uses_the_verified_extension_compatible_node(self):
        configuration = yaml.safe_load((ROOT / "tools/kind-config.yaml").read_text())
        self.assertEqual(configuration["nodes"][0]["image"],
                         "kindest/node:v1.35.8@sha256:07b2536e30b803ed61d1677a79df6115f798ce64c80f9e22f6ed45afd09323c0")
        self.assertFalse(configuration.get("networking", {}).get("disableDefaultCNI", False))
        self.assertEqual(configuration["networking"]["serviceSubnet"], "10.96.0.0/12")
        self.assertEqual(configuration["networking"]["apiServerAddress"], "127.0.0.1")
        self.assertEqual(configuration["nodes"][0]["extraPortMappings"], [
            {"containerPort": 30080, "hostPort": 80, "listenAddress": "127.0.0.1", "protocol": "TCP"},
            {"containerPort": 30443, "hostPort": 443, "listenAddress": "127.0.0.1", "protocol": "TCP"},
        ])

    def test_development_api_egress_replaces_production_addresses_without_opening_other_destinations(self):
        for name in ("allow-cnpg-to-k8s-api", "allow-traefik-egress"):
            with self.subTest(policy=name):
                development = named(self.rendered["infrastructure", "dev"], "NetworkPolicy", name)
                production = named(self.rendered["infrastructure", "prod"], "NetworkPolicy", name)
                cidrs = lambda policy: {peer["ipBlock"]["cidr"] for rule in policy["spec"]["egress"]
                                        for peer in rule["to"] if "ipBlock" in peer}
                self.assertEqual(cidrs(development), {"10.96.0.1/32", "192.0.2.1/32"})
                self.assertEqual(cidrs(production), {"10.8.0.1/32", "172.16.0.0/28"})
                api_rules = [rule for rule in development["spec"]["egress"]
                             if rule["ports"] == [{"protocol": "TCP", "port": 6443}]]
                self.assertEqual(api_rules, [{"to": [{"ipBlock": {"cidr": "192.0.2.1/32"}}],
                                             "ports": [{"protocol": "TCP", "port": 6443}]}])

    def test_aws_admits_the_kubernetes_api_by_its_service(self):
        documents = self.rendered["infrastructure", "aws"]
        policy = named(documents, "NetworkPolicy", "allow-kubernetes-api-egress")
        self.assertEqual(policy["metadata"]["namespace"], "trove")
        # One egress rule for one Service, without an address, a port or a second destination.
        self.assertEqual(policy["spec"], {
            "tier": "default",
            "selector": "has(cnpg.io/cluster) || app.kubernetes.io/name == 'traefik' || app == 'trove-backup-alert'",
            "types": ["Egress"],
            "egress": [{"action": "Allow", "destination": {"services": {"name": "kubernetes", "namespace": "default"}}}],
        })
        # Calico reads the policy only from the API group that its operator uses.
        operator = named(self.rendered["argocd-apps", "aws"], "Application", "calico")["spec"]["source"]["helm"]["valuesObject"]
        self.assertEqual(operator["tigeraOperator"]["env"], [{"name": "CALICO_API_GROUP", "value": policy["apiVersion"]}])
        self.assertEqual(policy["apiVersion"], "crd.projectcalico.org/v1")
        self.assertIs(operator["apiServer"]["enabled"], False)
        # No Kubernetes NetworkPolicy keeps an address of the API, for these pods or others.
        self.assertNotIn(("networking.k8s.io/v1", "allow-cnpg-to-k8s-api"),
                         {(item["apiVersion"], item["metadata"]["name"]) for item in documents if item["kind"] == "NetworkPolicy"})
        traefik = named(documents, "NetworkPolicy", "allow-traefik-egress")["spec"]["egress"]
        self.assertEqual([(peer, rule["ports"]) for rule in traefik for peer in rule["to"]], [
            ({"podSelector": {"matchExpressions": [{"key": "app", "operator": "In", "values": ["trove-server", "trove-web"]}]}},
             [{"protocol": "TCP", "port": 8080}]),
            ({"podSelector": {"matchLabels": {"app": "keycloak"}}}, [{"protocol": "TCP", "port": 8443}])])
        for environment in ("aws", "dev", "prod"):
            groups = {(item["apiVersion"], item["metadata"]["name"]) for item in self.rendered["infrastructure", environment]
                      if item["kind"] == "NetworkPolicy" and item["apiVersion"] != "networking.k8s.io/v1"}
            self.assertEqual(groups, {(policy["apiVersion"], policy["metadata"]["name"])} if environment == "aws" else set())

    def test_local_and_ci_object_stores_bound_collection_slots_and_disable_telemetry(self):
        storage = named(self.rendered["infrastructure", "dev"], "StatefulSet", "seaweedfs")
        arguments = storage["spec"]["template"]["spec"]["containers"][0]["args"]
        compose = yaml.safe_load((ROOT / "docker/docker-compose.yml").read_text())
        for flag in ("-volume.max=32", "-master.telemetry=false"):
            self.assertIn(flag, arguments)
            self.assertIn(flag, compose["services"]["seaweedfs"]["command"].split())
            self.assertIn(flag, (ROOT / "validator/verify_process_restart.py").read_text())
            self.assertIn(flag, (ROOT.parent / ".github/workflows/swift-package.yml").read_text())

    @classmethod
    def setUpClass(cls):
        cls.rendered = {
            (layer, environment): render(ROOT / layer / environment)
            for layer in ("apps", "infrastructure", "argocd-apps")
            for environment in ("dev", "prod", "aws")
        }

    def test_argo_serving_overlays_isolate_site_storage(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory)
            shutil.copytree(ROOT / "apps", source / "apps")
            shutil.copytree(ROOT / "database-operator", source / "database-operator")
            gke = source / "apps/gke/storage.yaml"
            gke.write_text(gke.read_text().replace("https://s3.example.invalid", "https://objects.gke.example.test")
                           .replace("trove-artifacts-replace-me", "gke-artifacts-fixture")
                           .replace("trove-artifact-storage", "gke-storage-fixture"))
            aws = source / "apps/aws/kustomization.yaml"
            aws.write_text(aws.read_text().replace("trove-artifacts-replace-me", "eks-artifacts-fixture")
                           .replace("000000000000:role/trove-server-s3", "123456789012:role/fixture-server"))

            def serving(environment):
                argo = self.rendered["argocd-apps", environment]
                path = named(argo, "Application", "apps")["spec"]["source"]["path"]
                self.assertEqual(path, "TroveInfrastructure/apps/" + {"prod": "gke", "aws": "closed"}[environment])
                # The AWS site only selects its serving overlay after certificate readiness.
                serving_path = "TroveInfrastructure/apps/aws" if environment == "aws" else path
                return render(source / Path(serving_path).relative_to("TroveInfrastructure"))

            gke_apps, eks_apps = serving("prod"), serving("aws")

        for apps, expected in (
            (gke_apps, {"S3_AUTH_MODE": "static", "S3_ENDPOINT": "https://objects.gke.example.test",
                        "S3_BUCKET": "gke-artifacts-fixture", "S3_REGION": "us-west-1"}),
            (eks_apps, {"S3_AUTH_MODE": "aws-web-identity", "S3_BUCKET": "eks-artifacts-fixture",
                        "S3_REGION": "us-west-2"}),
            (self.rendered["apps", "prod"], {}),
        ):
            with self.subTest(expected=expected):
                config = named(apps, "ConfigMap", "trove-server-config")["data"]
                self.assertEqual({key: value for key, value in config.items() if key.startswith("S3_")}, expected)
                pod = named(apps, "Deployment", "trove-server")["spec"]["template"]["spec"]
                container = next(c for c in pod["containers"] if c["name"] == "trove-server-container")
                refs = [entry for entry in container["env"] if entry["name"].startswith("S3_")]
                if expected.get("S3_AUTH_MODE") == "static":
                    self.assertCountEqual(refs, [
                        {"name": variable, "valueFrom": {"secretKeyRef": {"name": "gke-storage-fixture", "key": key}}}
                        for variable, key in (("S3_ACCESS_KEY", "access-key"), ("S3_SECRET_KEY", "secret-key"))
                    ])
                    self.assertNotIn("eks.amazonaws.com/role-arn", json.dumps(apps))
                else:
                    self.assertEqual(refs, [])
                    self.assertNotIn("gke-storage-fixture", json.dumps(apps))

        account = named(eks_apps, "ServiceAccount", "trove-server")
        self.assertEqual(account["metadata"]["annotations"]["eks.amazonaws.com/role-arn"],
                         "arn:aws:iam::123456789012:role/fixture-server")

    def test_aws_external_secrets_grants_token_creation_only_for_reader(self):
        application = named(self.rendered["argocd-apps", "aws"], "Application", "external-secrets-operator")
        source = application["spec"]["source"]
        values = source["helm"]["valuesObject"]
        self.assertIs(values["rbac"]["serviceAccountTokenCreate"], False)
        namespace = application["spec"]["destination"]["namespace"]
        controller = {"kind": "ServiceAccount", "namespace": namespace, "name": values["serviceAccount"]["name"]}
        reader = named(self.rendered["infrastructure", "aws"], "ClusterSecretStore", "secret-store")["spec"][
            "provider"]["aws"]["auth"]["jwt"]["serviceAccountRef"]
        self.assertEqual(reader, {"name": "external-secrets-sa", "namespace": "external-secrets"})
        self.assertEqual(controller, {"kind": "ServiceAccount", **reader})
        aws = self.rendered["infrastructure", "aws"]
        role = named(aws, "Role", "external-secrets-token")
        binding = named(aws, "RoleBinding", "external-secrets-token")
        self.assertEqual(binding["subjects"], [controller])
        self.assertEqual(binding["metadata"]["namespace"], role["metadata"]["namespace"])
        self.assertEqual(role["metadata"]["namespace"], reader["namespace"])
        self.assertEqual(binding["roleRef"], {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role",
                                              "name": role["metadata"]["name"]})
        self.assertEqual(role["rules"], [{"apiGroups": [""], "resources": ["serviceaccounts/token"],
                                          "resourceNames": [reader["name"]], "verbs": ["create"]}])
        wave = "argocd.argoproj.io/sync-wave"
        store = named(aws, "ClusterSecretStore", "secret-store")
        for resource, expected in ((role, "-3"), (binding, "-3"), (store, "-3")):
            self.assertEqual(resource["metadata"]["annotations"][wave], expected)
        external_secrets = [item for item in aws if item["kind"] == "ExternalSecret"]
        self.assertTrue(external_secrets)
        for secret in external_secrets:
            self.assertEqual(secret["metadata"]["annotations"][wave], "-1")
        for environment in ("dev", "prod"):
            app = named(self.rendered["argocd-apps", environment], "Application", "external-secrets-operator")
            self.assertNotIn("rbac", app["spec"]["source"]["helm"]["valuesObject"])

    @unittest.skipUnless(os.environ.get("TROVE_TEST_EXTERNAL_SECRETS_CHART"),
                         "set TROVE_TEST_EXTERNAL_SECRETS_CHART to the local pinned chart archive")
    def test_pinned_external_secrets_chart_removes_broad_token_grant(self):
        chart = os.environ["TROVE_TEST_EXTERNAL_SECRETS_CHART"]
        app = named(self.rendered["argocd-apps", "aws"], "Application", "external-secrets-operator")
        source = app["spec"]["source"]
        metadata = subprocess.run(["helm", "show", "chart", chart], capture_output=True, text=True,
                                  check=True, timeout=30)
        self.assertEqual(yaml.safe_load(metadata.stdout)["version"], source["targetRevision"])
        values = source["helm"]["valuesObject"]
        release = app["metadata"]["name"]
        namespace = app["spec"]["destination"]["namespace"]

        def chart_resources(values):
            result = subprocess.run(["helm", "template", release, chart, "--namespace", namespace, "-f", "-"],
                                    input=yaml.safe_dump(values), capture_output=True, text=True,
                                    check=True, timeout=30)
            return [doc for doc in yaml.safe_load_all(result.stdout) if doc]

        def token_roles(resources):
            return [doc for doc in resources if doc["kind"] in ("Role", "ClusterRole") and any(
                set(rule["apiGroups"]) & {"", "*"} and set(rule["verbs"]) & {"create", "*"}
                and set(rule["resources"]) & {"serviceaccounts/token", "*/token", "*"}
                for rule in doc["rules"] if "resources" in rule
            )]

        helm = chart_resources(values)
        deployment = named(helm, "Deployment", release)
        account_name = deployment["spec"]["template"]["spec"]["serviceAccountName"]
        controller = named(helm, "ServiceAccount", account_name)["metadata"]
        controller_namespace = controller.get("namespace", namespace)
        self.assertEqual(deployment["metadata"].get("namespace", namespace), controller_namespace)
        self.assertEqual(controller["annotations"]["eks.amazonaws.com/role-arn"],
                         values["serviceAccount"]["annotations"]["eks.amazonaws.com/role-arn"])
        aws = self.rendered["infrastructure", "aws"]
        store = named(aws, "ClusterSecretStore", "secret-store")
        reader = store["spec"]["provider"]["aws"]["auth"]["jwt"]["serviceAccountRef"]
        self.assertEqual(reader, {"name": account_name, "namespace": controller_namespace})
        self.assertFalse(any(item["kind"] == "ServiceAccount" and item["metadata"]["name"] == account_name
                             for item in aws))
        # No role can authorize a different account name or namespace.
        grants = token_roles(helm + aws)
        self.assertEqual(grants, [named(aws, "Role", "external-secrets-token")])
        binding = named(aws, "RoleBinding", "external-secrets-token")
        self.assertEqual(binding["subjects"], [{"kind": "ServiceAccount", **reader}])
        allowed = {(binding["metadata"]["namespace"], name) for name in grants[0]["rules"][0]["resourceNames"]}
        for namespace, account, expected in (
            ("external-secrets", "external-secrets-sa", True),
            ("external-secrets", "default", False),
            ("trove", "external-secrets-sa", False),
            ("trove", "trove-server", False),
        ):
            with self.subTest(namespace=namespace, account=account):
                self.assertEqual((namespace, account) in allowed, expected)
        # The default chart render is the negative control for the permission check.
        default = chart_resources({key: value for key, value in values.items() if key != "rbac"})
        self.assertTrue(any(role["kind"] == "ClusterRole" for role in token_roles(default)))

    def test_aws_storage_uses_distinct_workload_identities(self):
        apps = self.rendered["apps", "aws"]
        infrastructure = self.rendered["infrastructure", "aws"]
        config = named(apps, "ConfigMap", "trove-server-config")["data"]
        self.assertEqual({key for key in config if key.startswith("S3_")}, {"S3_AUTH_MODE", "S3_REGION", "S3_BUCKET"})
        self.assertEqual(config["S3_AUTH_MODE"], "aws-web-identity")

        deployment = named(apps, "Deployment", "trove-server")["spec"]["template"]["spec"]
        job = named(apps, "Job", "trove-database-operator")["spec"]["template"]["spec"]
        self.assertEqual(deployment["serviceAccountName"], "trove-server")
        self.assertNotEqual(job["serviceAccountName"], deployment["serviceAccountName"])
        self.assertEqual(job["initContainers"][0]["image"], deployment["containers"][0]["image"])
        self.assertIn("@sha256:", deployment["containers"][0]["image"])

        store = named(infrastructure, "ClusterSecretStore", "secret-store")["spec"]
        self.assertEqual(store["conditions"], [{"namespaces": ["trove"]}])
        self.assertEqual(set(store["provider"]), {"aws"})
        aws = store["provider"]["aws"]
        self.assertEqual(aws["service"], "SecretsManager")
        self.assertEqual(aws["region"], config["S3_REGION"])
        reader = aws["auth"]["jwt"]["serviceAccountRef"]
        server_account = named(apps, "ServiceAccount", deployment["serviceAccountName"])["metadata"]
        operator = named(self.rendered["argocd-apps", "aws"], "Application", "external-secrets-operator")
        reader_account = operator["spec"]["source"]["helm"]["valuesObject"]["serviceAccount"]
        self.assertEqual(reader_account["name"], reader["name"])
        self.assertEqual(operator["spec"]["destination"]["namespace"], reader["namespace"])
        annotation = "eks.amazonaws.com/role-arn"
        self.assertNotEqual(server_account["annotations"][annotation], reader_account["annotations"][annotation])
        subject = f"system:serviceaccount:{reader['namespace']}:{reader['name']}"
        procedure = (ROOT / "AWS.md").read_text()
        self.assertIn(f"| `{subject}` | `secretsmanager:GetSecretValue`", procedure)
        self.assertIn(f"--as={subject}\n", procedure)

    def test_study_canonicals_use_the_site_origin_in_each_serving_overlay(self):
        for site in ("dev", "prod", "gke", "aws"):
            with self.subTest(site=site):
                apps = render(ROOT / "apps" / site) if site == "gke" else self.rendered["apps", site]
                server = named(apps, "ConfigMap", "trove-server-config")["data"]
                web = named(apps, "ConfigMap", "trove-web-config")["data"]
                self.assertEqual(server["TROVE_STUDY_CANONICAL_BASE"], web["VITE_API_BASE_PATH"] + "/fhir")

    def test_gke_iam_names_cover_every_external_secret(self):
        expected = {
            "server-db-credentials": {OWNER},
            "server-runtime-db-credentials": {RUNTIME},
            "server-cleanup-db-credentials": {CLEANUP},
            "keycloak-db-credentials": {"keycloak-db-secret", "keycloak-postgres-credentials"},
            "keycloak-admin-credentials": {"keycloak-admin-secret"},
            "server-credentials": {"trove-server-secret"},
            "source-identity-keyring": {"trove-source-identity-keyring"},
        }
        provider_names = set(re.findall(r'^    "([a-z-]+)",$', (ROOT / "terraform/gke/secrets.tf").read_text(),
                                        re.MULTILINE))
        # The identity-provider and directory components, which an overlay adds, read their credentials, and the
        # inference-provider component of the apps reads the inference keyring.
        self.assertEqual(provider_names, set(expected) | {"identity-provider-credentials", "inference-keyring", "directory-credentials"})
        references = {}
        for document in self.rendered["infrastructure", "prod"]:
            if document["kind"] == "ExternalSecret":
                self.assertEqual(document["metadata"]["namespace"], "trove")
                self.assertEqual(document["spec"]["secretStoreRef"], {"name": "secret-store", "kind": "ClusterSecretStore"})
                for entry in document["spec"]["data"]:
                    references.setdefault(entry["remoteRef"]["key"], set()).add(document["metadata"]["name"])
        self.assertEqual(references, expected)

    def test_aws_keeps_production_tls_and_scopes_network_egress(self):
        apps = self.rendered["apps", "aws"]
        infrastructure = self.rendered["infrastructure", "aws"]
        transport = named(infrastructure, "ServersTransport", "platform-https")["spec"]
        host = transport["serverName"]
        self.assertFalse(transport["insecureSkipVerify"])
        config = named(apps, "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(config["KEYCLOAK_URL"], f"https://{host}/auth")
        for ingress in ("trove-ingress", "auth-ingress"):
            for route in named(infrastructure, "IngressRoute", ingress)["spec"]["routes"]:
                self.assertIn(f"Host(`{host}`)", route["match"])
                self.assertEqual(route["services"][0]["serversTransport"], "platform-https")
        for cluster in ("trove-db", "keycloak-db"):
            self.assertEqual(named(infrastructure, "Cluster", cluster)["spec"]["storage"]["storageClass"], "trove-ebs")

        storage = named(infrastructure, "NetworkPolicy", "allow-server-to-aws-storage")["spec"]
        self.assertEqual(storage["podSelector"], {"matchExpressions": [
            {"key": "app", "operator": "In", "values": ["trove-server", "trove-artifact-cleanup"]}]})
        self.assertEqual(storage["egress"][0]["ports"], [{"port": 443, "protocol": "TCP"}])
        for peer in storage["egress"][0]["to"]:
            self.assertEqual(ip_network(peer["ipBlock"]["cidr"]).prefixlen, 32)

    def test_aws_overlays_reference_images_only_by_digest(self):
        # The deployment sets the published candidate digests; a tag would let the registry choose the image.
        for layer in ("apps", "infrastructure"):
            with self.subTest(layer=layer):
                self.assertEqual(undigested_images(self.rendered[layer, "aws"]), [])
        pinned = set(re.findall(r"ghcr\.io/schmiedmayerlab/(trove-[a-z-]+)@sha256:", json.dumps(self.rendered["apps", "aws"])))
        self.assertEqual({"trove-server", "trove-web", "trove-fhir-validator", "trove-authoring-worker"}, pinned)
        pod = {"spec": {"containers": [{"image": "ghcr.io/schmiedmayerlab/trove-server:main"}],
                        "initContainers": [{"image": "busybox@sha256:" + "0" * 64}]}}
        self.assertEqual(undigested_images([pod, {"imageName": "postgres:18"}, {"reference": "registry/name"}]),
                         ["ghcr.io/schmiedmayerlab/trove-server:main", "postgres:18", "registry/name"])

    def test_staging_and_production_sites_reference_images_only_by_digest(self):
        for environment, hostname in (("staging", "staging.trove.example.net"), ("production", "trove.example.net")):
            values = {name: value.replace("trove-test", f"trove-{environment}") for name, value in SITE_VALUES.items()}
            values.update(infrastructure_overlay="aws", apps_overlay="aws", hostname=hostname, cluster_name=f"trove-{environment}",
                          certificate_environment=environment,
                          default_tags=json.dumps({"Environment": environment, "Project": "Trove"}))
            annotations = deployment_annotations()
            root, _, children = render_site(values, annotations)
            with self.subTest(environment=environment):
                self.assertEqual(set(children), {"infrastructure", "apps"})
                for documents in (root, *children.values()):
                    self.assertEqual(undigested_images(documents), [])
                self.assertEqual(named(children["apps"], "ConfigMap", "trove-server-config")["data"]["KEYCLOAK_URL"],
                                 f"https://{hostname}/auth")
                rendered = json.dumps(children)
                for name, repository in set_aws_revision.CANDIDATE.items():
                    self.assertIn(f"{repository[1]}@{annotations[f'troveplatform.org/{name}-digest']}", rendered)
        # An overlay that selects an image by tag is found in the same rendering.
        with tempfile.TemporaryDirectory() as directory:
            overlay = copy_tree(directory) / "apps/aws"
            kustomization = yaml.safe_load((overlay / "kustomization.yaml").read_text())
            kustomization["images"] = [{"name": image["name"], "newTag": "main"} for image in kustomization["images"]]
            (overlay / "kustomization.yaml").write_text(yaml.safe_dump(kustomization))
            self.assertEqual(set(undigested_images(render(overlay))),
                             {f"{repository}:main" for _, repository in set_aws_revision.CANDIDATE.values()})

    def test_aws_validator_and_extractor_keep_the_compose_restrictions(self):
        apps, infrastructure = self.rendered["apps", "aws"], self.rendered["infrastructure", "aws"]
        compose = {**yaml.safe_load((ROOT / "validator/compose.yaml").read_text())["services"],
                   **yaml.safe_load((ROOT / "authoring/compose.yaml").read_text())["services"]}

        def restricted(container, service):
            context = container["securityContext"]
            self.assertEqual(f"{context['runAsUser']}:{context['runAsGroup']}", compose[service]["user"])
            self.assertIs(context["readOnlyRootFilesystem"], True)
            self.assertIs(context["allowPrivilegeEscalation"], False)
            self.assertEqual(context["capabilities"], {"drop": ["ALL"]})
            limits = container["resources"]["limits"]
            self.assertEqual(limits["cpu"], str(compose[service]["cpus"]))
            self.assertEqual(limits["memory"], compose[service]["mem_limit"].replace("g", "Gi").replace("m", "Mi"))
            self.assertNotIn("env", container)
            self.assertNotIn("envFrom", container)
            tmpfs, = compose[service]["tmpfs"]
            size = re.search(r"size=(\d+[gm])", tmpfs).group(1).replace("g", "Gi").replace("m", "Mi")
            return {mount["mountPath"]: mount["name"] for mount in container["volumeMounts"]}, size

        # The validator runs in its own pod, without credentials, names or a service account token.
        validator = named(apps, "Deployment", "trove-fhir-validator")["spec"]["template"]["spec"]
        self.assertIs(validator["automountServiceAccountToken"], False)
        self.assertEqual(validator["securityContext"]["seccompProfile"], {"type": "RuntimeDefault"})
        self.assertEqual((validator["dnsPolicy"], validator["dnsConfig"]), ("None", {"nameservers": ["127.0.0.1"]}))
        worker, proxy = validator["containers"]
        mounts, size = restricted(worker, "fhir-validator")
        volumes = {volume["name"]: volume for volume in validator["volumes"]}
        self.assertEqual(volumes[mounts["/tmp"]]["emptyDir"], {"medium": "Memory", "sizeLimit": size})
        self.assertEqual(validator["terminationGracePeriodSeconds"], int(compose["fhir-validator"]["stop_grace_period"][:-1]))
        # The command sets the Compose ulimits and then runs the image's entrypoint.
        script = worker["command"][2]
        limits = compose["fhir-validator"]["ulimits"]
        self.assertIn(f"resource.RLIMIT_FSIZE, ({limits['fsize']}, {limits['fsize']})", script)
        self.assertIn(f"resource.RLIMIT_NOFILE, ({limits['nofile']}, {limits['nofile']})", script)
        entrypoint = json.loads(re.search(r"^ENTRYPOINT (.+)$", (ROOT / "validator/Dockerfile").read_text(), re.MULTILINE).group(1))
        self.assertTrue(script.endswith(f'os.execvp("{entrypoint[0]}", {json.dumps(entrypoint)})'))
        self.assertEqual(worker["command"][:2], ["python3", "-c"])
        self.assertEqual(proxy["securityContext"]["capabilities"], {"drop": ["ALL"]})
        self.assertIs(proxy["securityContext"]["readOnlyRootFilesystem"], True)
        self.assertIn("--target=127.0.0.1:8080", proxy["args"])

        # The server reaches it over TLS through its Service, trusting the internal CA.
        config = named(apps, "ConfigMap", "trove-server-config")["data"]
        url = re.fullmatch(r"https://([a-z-]+)\.([a-z-]+)\.svc:(\d+)/validate", config["FHIR_VALIDATOR_URL"])
        service = named(apps, "Service", url.group(1))
        self.assertEqual(service["metadata"]["namespace"], url.group(2))
        self.assertEqual(service["spec"]["selector"], {"app": "trove-fhir-validator"})
        port, = service["spec"]["ports"]
        self.assertEqual((port["port"], port["targetPort"]), (int(url.group(3)), int(url.group(3))))
        self.assertIn(f"--listen=0.0.0.0:{url.group(3)}", proxy["args"])
        certificate = named(infrastructure, "Certificate", "trove-fhir-validator-tls")["spec"]
        self.assertEqual(certificate["dnsNames"], [f"{url.group(1)}.{url.group(2)}.svc"])
        self.assertEqual(volumes["serving-identity"]["secret"]["secretName"], certificate["secretName"])
        authority = named(infrastructure, "Certificate", "trove-internal-ca")["spec"]
        self.assertEqual(named(infrastructure, "Issuer", certificate["issuerRef"]["name"])["spec"],
                         {"ca": {"secretName": authority["secretName"]}})

        pod = named(apps, "Deployment", "trove-server")["spec"]["template"]
        server, extractor = pod["spec"]["containers"]
        bundle, = pod["spec"]["initContainers"]
        server_mounts = {mount["mountPath"]: mount for mount in server["volumeMounts"]}
        self.assertTrue(config["TLS_CA_FILE"].startswith(server_mounts["/run/secrets/trust"]["mountPath"] + "/"))
        sources = {volume["name"]: volume for volume in pod["spec"]["volumes"]}
        self.assertEqual(sources["internal-ca"]["secret"], {"secretName": authority["secretName"],
                                                            "items": [{"key": "ca.crt", "path": "ca.crt"}]})
        self.assertEqual(sources["database-ca"]["secret"]["items"], [{"key": "ca.crt", "path": "ca.crt"}])
        self.assertEqual({mount["name"] for mount in bundle["volumeMounts"]}, {"database-ca", "internal-ca", "trust-bundle"})

        # The extractor shares only its socket with the server and receives no web identity.
        mounts, size = restricted(extractor, "authoring-worker")
        self.assertEqual(extractor["securityContext"]["seccompProfile"], {"type": "RuntimeDefault"})
        self.assertEqual(sources[mounts["/tmp"]]["emptyDir"], {"medium": "Memory", "sizeLimit": size})
        socket = re.search(r'static let socket = "(.+)/worker\.sock"', (ROOT.parent / "TroveServer/Sources/TroveServer/"
                           "Modules/Authoring/AuthoringExtractor.swift").read_text()).group(1)
        self.assertEqual(set(mounts), {socket, "/tmp"})
        self.assertEqual(server_mounts[socket]["name"], mounts[socket])
        self.assertIs(server_mounts[socket]["readOnly"], True)
        self.assertEqual(set(pod["metadata"]["annotations"]["eks.amazonaws.com/skip-containers"].split(",")),
                         {extractor["name"], bundle["name"]})

        # Only the server reaches the validator, and the validator reaches nothing, not even DNS.
        isolation = named(infrastructure, "NetworkPolicy", "isolate-fhir-validator")["spec"]
        self.assertEqual(isolation["podSelector"], {"matchLabels": {"app": "trove-fhir-validator"}})
        self.assertEqual(isolation["policyTypes"], ["Ingress", "Egress"])
        self.assertEqual(isolation["ingress"], [{"from": [{"podSelector": {"matchLabels": {"app": "trove-server"}}}],
                                                 "ports": [{"protocol": "TCP", "port": port["targetPort"]}]}])
        self.assertEqual(isolation["egress"], [])
        for policy in infrastructure:
            if policy["kind"] == "NetworkPolicy" and "Egress" in policy["spec"].get("policyTypes", []):
                with self.subTest(policy=policy["metadata"]["name"]):
                    selector = policy["spec"]["podSelector"]
                    selects = selector.get("matchLabels", {}).get("app") == "trove-fhir-validator" or selector == {} or any(
                        item["key"] == "app" and item["operator"] == "NotIn" and "trove-fhir-validator" not in item["values"]
                        for item in selector.get("matchExpressions", []))
                    if selects:
                        self.assertEqual(policy["spec"].get("egress", []), [])

    def test_aws_backs_up_both_databases_and_the_artifacts_to_the_backup_bucket(self):
        infrastructure = self.rendered["infrastructure", "aws"]
        applications = applications_of(self.rendered["argocd-apps", "aws"])
        identities = (ROOT / "terraform/aws/identities.tf").read_text()
        store = named(infrastructure, "ObjectStore", "trove-backup")
        configuration = store["spec"]["configuration"]
        self.assertRegex(configuration["destinationPath"], r"^s3://[a-z0-9-]+/databases$")
        self.assertEqual(configuration["s3Credentials"], {"inheritFromIAMRole": True})
        self.assertNotIn("retentionPolicy", store["spec"])
        policy = named(infrastructure, "NetworkPolicy", "allow-backup-to-aws-storage")["spec"]
        self.assertEqual(policy["policyTypes"], ["Egress"])
        self.assertEqual(policy["egress"][0]["ports"], [{"port": 443, "protocol": "TCP"}])
        backup_label = policy["podSelector"]["matchLabels"]
        self.assert_backup_schedules(infrastructure)
        roles = set()
        for cluster in ("trove-db", "keycloak-db"):
            with self.subTest(cluster=cluster):
                spec = named(infrastructure, "Cluster", cluster)["spec"]
                # The minimal images lack the Barman Cloud tools of the built-in object store backup.
                self.assertIn("-minimal-", spec["imageName"])
                self.assertNotIn("backup", spec)
                self.assertEqual(spec["plugins"], [{"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True,
                                                    "parameters": {"barmanObjectName": store["metadata"]["name"]}}])
                self.assertEqual(spec["inheritedMetadata"]["labels"], backup_label)
                roles.add(spec["serviceAccountTemplate"]["metadata"]["annotations"]["eks.amazonaws.com/role-arn"])
                # CloudNativePG names the service account after the cluster, which the role trusts.
                self.assertIn(f'service_account = "trove:{cluster}"', identities)
        self.assertEqual(len(roles), 2)

        # The plugin runs next to the operator, after cert-manager and before the clusters.
        plugin = named(applications, "Application", "barman-cloud-plugin")
        operator = named(applications, "Application", "cnpg-operator")
        self.assertEqual(plugin["spec"]["source"]["repoURL"], operator["spec"]["source"]["repoURL"])
        self.assertEqual(plugin["spec"]["destination"]["namespace"], operator["spec"]["destination"]["namespace"])
        for image in plugin["spec"]["source"]["helm"]["valuesObject"].values():
            self.assertRegex(image["tag"], r"^v0\.16\.0@sha256:[0-9a-f]{64}$")
        waves = {item["metadata"]["name"]: int(item["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"])
                 for item in applications}
        self.assertLess(max(waves["cert-manager"], waves["cnpg-operator"]), waves["barman-cloud-plugin"])
        self.assertLess(waves["barman-cloud-plugin"], waves["infrastructure"])
        self.assertLess(waves["infrastructure"], waves["apps"])

        # The artifact copy only adds objects, with its own role.
        job = named(infrastructure, "CronJob", "trove-artifact-backup")["spec"]
        self.assertEqual(job["concurrencyPolicy"], "Forbid")
        pod = job["jobTemplate"]["spec"]["template"]
        account = named(infrastructure, "ServiceAccount", pod["spec"]["serviceAccountName"])
        self.assertIn(f'service_account = "trove:{account["metadata"]["name"]}"', identities)
        self.assertNotIn(account["metadata"]["annotations"]["eks.amazonaws.com/role-arn"], roles)
        self.assertIs(account["automountServiceAccountToken"], False)
        self.assertEqual({key: pod["metadata"]["labels"][key] for key in backup_label}, backup_label)
        copy, = pod["spec"]["containers"]
        self.assertTrue(copy["image"].startswith("public.ecr.aws/aws-cli/aws-cli:"))
        script = copy["command"][2]
        self.assertEqual(copy["command"][:2], ["/bin/sh", "-c"])
        # Both steps run, and the job fails if either does.
        self.assertTrue(script.startswith("set -u\nstatus=0\n"))
        self.assertEqual(len(re.findall(r"\|\|\s+status=1\n", script)), 2)
        self.assertTrue(script.endswith('exit "$status"\n'))
        self.assertIn('aws s3 sync "s3://$ARTIFACT_BUCKET" "s3://$BACKUP_BUCKET/artifacts"', script)
        self.assertNotIn("--delete", script)
        # The keyring's version IDs and staging labels are recorded, never its value.
        self.assertIn('aws secretsmanager describe-secret --secret-id "$KEYRING_SECRET"', script)
        self.assertNotIn("get-secret-value", script)
        self.assertIn('"s3://$BACKUP_BUCKET/keyring-versions/', script)
        secrets = named(infrastructure, "NetworkPolicy", "allow-artifact-backup-to-secrets-manager")["spec"]
        self.assertEqual(secrets["podSelector"], {"matchLabels": {"app": pod["metadata"]["labels"]["app"]}})
        identities_policy = identities[identities.index("artifact-backup = jsonencode"):]
        self.assertIn('aws_secretsmanager_secret.deployment["source-identity-keyring"].arn', identities_policy)
        self.assertIs(copy["securityContext"]["readOnlyRootFilesystem"], True)
        self.assertEqual(copy["securityContext"]["capabilities"], {"drop": ["ALL"]})
        # Only backup pods carry the label.
        for document in infrastructure + self.rendered["apps", "aws"]:
            if document["kind"] in ("Deployment", "StatefulSet", "Job"):
                self.assertNotIn("troveplatform.org/backup", document["spec"]["template"]["metadata"].get("labels", {}))

    def assert_backup_schedules(self, infrastructure):
        """Both databases take a base backup when they are created and every day, and the artifacts are copied every day."""
        schedules = {item["spec"]["cluster"]["name"]: item["spec"] for item in infrastructure if item["kind"] == "ScheduledBackup"}
        # CloudNativePG schedules start with the seconds.
        self.assertEqual(schedules, {cluster: {
            "schedule": schedule, "immediate": True, "backupOwnerReference": "self", "cluster": {"name": cluster},
            "method": "plugin", "pluginConfiguration": {"name": "barman-cloud.cloudnative-pg.io"},
        } for cluster, schedule in (("trove-db", "0 0 3 * * *"), ("keycloak-db", "0 15 3 * * *"))})
        job = named(infrastructure, "CronJob", "trove-artifact-backup")["spec"]
        self.assertEqual((job["schedule"], job["timeZone"]), ("0 4 * * *", "Etc/UTC"))
        # Without a starting deadline, the controller starts a missed run late. A deadline of zero would skip every missed run.
        self.assertNotIn("startingDeadlineSeconds", job)
        self.assertFalse(job.get("suspend", False) or job["jobTemplate"]["spec"].get("suspend", False))
        # Each Job starts one copy, as Kubernetes defaults both fields.
        self.assertTrue(all(type(value) is int and value == 1 for value in (
            job["jobTemplate"]["spec"].get("parallelism", 1), job["jobTemplate"]["spec"].get("completions", 1))))
        # Kubernetes' own Job controller runs the Jobs. Trove installs no other, so a Job that names one would never start.
        self.assertEqual(job["jobTemplate"]["spec"].get("managedBy", "kubernetes.io/job-controller"), "kubernetes.io/job-controller")
        # The Pod sets no field that chooses its scheduler, node, topology, runtime class or priority. Any such field can
        # name something that no node or installed controller provides, and the Pod would never start.
        pod = job["jobTemplate"]["spec"]["template"]["spec"]
        self.assertLessEqual(set(pod), COPY_POD_FIELDS)
        # The Job retries a failed copy in a new Pod, so its Pod never restarts, and a run has the reviewed hour.
        self.assertEqual((pod.get("restartPolicy"), job["jobTemplate"]["spec"].get("activeDeadlineSeconds")), ("Never", 3600))
        # The container inherits the Pod's settings. A root UID under runAsNonRoot, for example, keeps it from starting.
        self.assertEqual(pod.get("securityContext"), COPY_POD_SECURITY)
        # Only the reviewed CPU and memory. A resource that no node provides, such as a device, would keep the Pod pending.
        self.assertEqual([container.get("resources") for container in pod["containers"]], [COPY_RESOURCES])
        # Literal environment values only: a Secret or ConfigMap that does not exist would keep the container from starting.
        for container in pod["containers"]:
            self.assertEqual(set(container), COPY_CONTAINER_FIELDS)
            self.assertTrue(all(set(entry) == {"name", "value"} for entry in container["env"]), container["env"])
            self.assertEqual(container["securityContext"], COPY_SECURITY)
        # Its only volume is a bounded scratch directory on the node. A claim or another source can name nothing that exists.
        self.assertEqual(pod["volumes"], [{"name": "tmp", "emptyDir": {"sizeLimit": "64Mi"}}])
        self.assertEqual([container.get("volumeMounts") for container in pod["containers"]], [[{"name": "tmp", "mountPath": "/tmp"}]])

    def test_aws_backup_schedule_check_refuses_a_job_that_would_not_start(self):
        infrastructure = self.rendered["infrastructure", "aws"]
        rendered = named(infrastructure, "CronJob", "trove-artifact-backup")["spec"]["jobTemplate"]["spec"]
        self.assertNotIn("managedBy", rendered)
        self.assertEqual(set(rendered["template"]["spec"]), COPY_POD_FIELDS)
        for change, accepted in (({"managedBy": "kubernetes.io/job-controller"}, True),
                                 ({"managedBy": "example.org/uninstalled-controller"}, False),
                                 ({"parallelism": 0}, False), ({"completions": 0}, False),
                                 ({"template": {"schedulerName": "example.org/uninstalled-scheduler"}}, False),
                                 ({"template": {"schedulingGates": [{"name": "example.org/approval"}]}}, False),
                                 ({"template": {"nodeName": "nonexistent-backup-node"}}, False),
                                 ({"template": {"nodeSelector": {"example.org/backup": "true"}}}, False),
                                 ({"template": {"affinity": {"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {
                                     "nodeSelectorTerms": [{"matchExpressions": [
                                         {"key": "example.org/backup", "operator": "Exists"}]}]}}}}}, False),
                                 ({"template": {"topologySpreadConstraints": [{
                                     "maxSkew": 1, "topologyKey": "example.org/nonexistent-backup-zone",
                                     "whenUnsatisfiable": "DoNotSchedule",
                                     "labelSelector": {"matchLabels": {"app": "trove-artifact-backup"}}}]}}, False),
                                 ({"template": {"runtimeClassName": "example-uninstalled-runtime"}}, False),
                                 ({"template": {"priorityClassName": "example-missing-priority"}}, False),
                                 ({"resources": {"example.org/backup-device": "1"}}, False),
                                 ({"container": {"envFrom": [{"secretRef": {"name": "nonexistent-backup-configuration"}}]}}, False),
                                 ({"container": {"env": [{"name": "TOKEN", "valueFrom": {"secretKeyRef": {
                                     "name": "nonexistent-backup-configuration", "key": "token"}}}]}}, False),
                                 ({"container": {"securityContext": {"runAsUser": 0}}}, False),
                                 ({"pod_security": {"runAsUser": 0}}, False),
                                 ({"cronjob": {"startingDeadlineSeconds": 0}}, False),
                                 ({"template": {"restartPolicy": "Always"}}, False), ({"activeDeadlineSeconds": 60}, False),
                                 ({"template": {"volumes": [{"name": "tmp", "persistentVolumeClaim": {
                                     "claimName": "nonexistent-backup-storage"}}]}}, False)):
            with self.subTest(change=change):
                documents = copy.deepcopy(infrastructure)
                spec = named(documents, "CronJob", "trove-artifact-backup")["spec"]["jobTemplate"]["spec"]
                if "template" in change:
                    spec["template"]["spec"].update(change["template"])
                elif "container" in change:
                    container = spec["template"]["spec"]["containers"][0]
                    for field, value in change["container"].items():
                        container[field] = container.get(field, []) + value if isinstance(value, list) else container.get(field, {}) | value
                elif "cronjob" in change:
                    named(documents, "CronJob", "trove-artifact-backup")["spec"].update(change["cronjob"])
                elif "pod_security" in change:
                    spec["template"]["spec"]["securityContext"] |= change["pod_security"]
                elif "resources" in change:
                    # Added to the requests and limits of the copy container.
                    for section in ("requests", "limits"):
                        spec["template"]["spec"]["containers"][0]["resources"][section].update(change["resources"])
                else:
                    spec.update(change)
                if accepted:
                    self.assert_backup_schedules(documents)
                else:
                    with self.assertRaises(AssertionError):
                        self.assert_backup_schedules(documents)

    def test_aws_artifact_backup_keeps_deleted_artifacts_and_every_keyring_record(self):
        """Run the copy job's script against stand-in buckets: what the server deletes stays in the backup bucket."""
        job = named(self.rendered["infrastructure", "aws"], "CronJob", "trove-artifact-backup")["spec"]
        self.assertFalse(job.get("suspend", False) or job["jobTemplate"]["spec"].get("suspend", False))
        container, = job["jobTemplate"]["spec"]["template"]["spec"]["containers"]
        with tempfile.TemporaryDirectory(prefix="trove-artifact-backup-") as directory:
            root = Path(directory)
            store = root / "store.json"
            (root / "aws").write_text(BACKUP_AWS.format(python=sys.executable))
            (root / "aws").chmod(0o755)
            script = container["command"][2]
            self.assertIn("/tmp/keyring-versions.json", script)
            script = script.replace("/tmp/", f"{directory}/")

            def run(artifacts, keyring, sync_fails=False):
                state = json.loads(store.read_text()) if store.exists() else {"backups": {}}
                store.write_text(json.dumps({**state, "artifacts": artifacts, "keyring": keyring, "sync_fails": sync_fails}))
                result = subprocess.run(["/bin/sh", "-c", script], capture_output=True, text=True, timeout=30, env={
                    "PATH": f"{directory}{os.pathsep}{os.environ['PATH']}", "STORE": str(store),
                    "ARTIFACT_BUCKET": "artifacts", "BACKUP_BUCKET": "backups", "KEYRING_SECRET": "source-identity-keyring"})
                backups = json.loads(store.read_text())["backups"]
                records = [json.loads(version)["VersionIdsToStages"] for key, versions in sorted(backups.items())
                           if key.startswith("keyring-versions/") for version in versions]
                return result, {key: value for key, value in backups.items() if key.startswith("artifacts/")}, records

            first, second = {"version-1": ["AWSCURRENT"]}, {"version-1": ["AWSPREVIOUS"], "version-2": ["AWSCURRENT"]}
            result, copies, records = run({"consent": "a", "response": "b"}, first)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(copies, {"artifacts/consent": ["a"], "artifacts/response": ["b"]})
            self.assertEqual(records, [first])
            # The server deleted one artifact and the keyring was rotated.
            result, copies, records = run({"response": "b"}, second)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(copies, {"artifacts/consent": ["a"], "artifacts/response": ["b"]})
            self.assertEqual(records, [first, second])
            # A failed copy fails the job, but not before the keyring is recorded.
            result, copies, records = run({}, second, sync_fails=True)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(copies, {"artifacts/consent": ["a"], "artifacts/response": ["b"]})
            self.assertEqual(records, [first, second, second])

    def test_aws_backup_alert_reads_only_the_backup_state_and_only_publishes_to_the_report_topic(self):
        infrastructure = self.rendered["infrastructure", "aws"]
        cron = named(infrastructure, "CronJob", "trove-backup-alert")["spec"]
        copy_job = named(infrastructure, "CronJob", "trove-artifact-backup")["spec"]
        # Once a day, after the artifact copy has ended or reached its deadline.
        self.assertEqual((cron["schedule"], cron["timeZone"], cron["concurrencyPolicy"]), ("0 6 * * *", "Etc/UTC", "Forbid"))
        copy_end = int(copy_job["schedule"].split()[1]) + copy_job["jobTemplate"]["spec"]["activeDeadlineSeconds"] / 3600
        self.assertLess(copy_end, int(cron["schedule"].split()[1]))
        self.assertFalse(cron.get("suspend", False))
        pod = cron["jobTemplate"]["spec"]["template"]
        spec = pod["spec"]
        self.assertEqual(pod["metadata"]["labels"], {"app": "trove-backup-alert"})
        self.assertEqual((spec["serviceAccountName"], spec["automountServiceAccountToken"], spec["restartPolicy"]),
                         ("trove-backup-alert", True, "Never"))
        self.assertEqual(spec["securityContext"], COPY_POD_SECURITY)
        check, = spec["containers"]
        self.assertEqual(check["image"], copy_job["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["image"])
        self.assertEqual(check["command"][:3], ["/usr/bin/python3", "-I", "-c"])
        self.assertEqual((check["securityContext"], check["resources"]), (COPY_SECURITY, COPY_RESOURCES))
        self.assertTrue(all(set(entry) == {"name", "value"} for entry in check["env"]))
        account = named(infrastructure, "ServiceAccount", "trove-backup-alert")
        self.assertIs(account["automountServiceAccountToken"], False)
        # Lists the Backups, Clusters and Jobs of trove, nothing else.
        role = named(infrastructure, "Role", "trove-backup-alert")
        self.assertEqual(role["metadata"]["namespace"], "trove")
        self.assertEqual(role["rules"], [
            {"apiGroups": ["postgresql.cnpg.io"], "resources": ["backups", "clusters"], "verbs": ["list"]},
            {"apiGroups": ["batch"], "resources": ["jobs"], "verbs": ["list"]}])
        binding = named(infrastructure, "RoleBinding", "trove-backup-alert")
        self.assertEqual((binding["roleRef"], binding["subjects"]), (
            {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "trove-backup-alert"},
            [{"kind": "ServiceAccount", "name": "trove-backup-alert", "namespace": "trove"}]))
        self.assertFalse([item for item in infrastructure if item["kind"] in ("ClusterRoleBinding", "RoleBinding") and
                          any(subject.get("name") == "trove-backup-alert" for subject in item.get("subjects", [])) and
                          item["metadata"]["name"] != "trove-backup-alert"])
        # STS through its interface endpoint, without the S3 endpoint, and SNS through the NAT gateway on 443 only. The
        # Kubernetes API through the Calico policy of the database pods.
        policy = named(infrastructure, "NetworkPolicy", "allow-backup-alert-egress")["spec"]
        self.assertEqual((policy["podSelector"], policy["policyTypes"]), ({"matchLabels": pod["metadata"]["labels"]}, ["Egress"]))
        self.assertEqual(policy["egress"], [{
            "to": [{"ipBlock": {"cidr": f"203.0.113.{host}/32"}} for host in (30, 31)], "ports": [{"protocol": "TCP", "port": 443}]}, {
            "to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": [
                "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]}}],
            "ports": [{"protocol": "TCP", "port": 443}]}])
        self.assertIn("app == 'trove-backup-alert'", named(infrastructure, "NetworkPolicy", "allow-kubernetes-api-egress")["spec"]["selector"])
        self.assertNotIn("troveplatform.org/backup", pod["metadata"]["labels"])
        # Its role may only publish, to the one topic that the account stack creates and whose subscriber is the alert address.
        identities = (ROOT / "terraform/aws/identities.tf").read_text()
        self.assertIn('service_account = "trove:trove-backup-alert"', identities)
        policy = re.search(r"(?ms)^    backup-alert = jsonencode\(\{\n(.*?)^    \}\)$", identities)[1]
        self.assertEqual(re.findall(r"(Effect|Action|Resource) += (.*)", policy), [
            ("Effect", '"Allow"'), ("Action", '"sns:Publish"'), ("Resource", "local.backup_alert_topic_arn")])
        self.assertIn('backup_alert_topic_arn = "arn:aws:sns:${var.region}:${local.account_id}:${local.name}-spend-reports"', identities)
        self.assertIn("TopicName: !Sub trove-${Environment}-spend-reports", (ROOT / "aws/account/account-setup.yaml").read_text())

    def backup_alert(self):
        """The backup alert's script with stand-ins for the Kubernetes reads and the AWS CLI."""
        container, = named(self.rendered["infrastructure", "aws"], "CronJob", "trove-backup-alert")["spec"]["jobTemplate"][
            "spec"]["template"]["spec"]["containers"]
        script = {"__name__": "backup_alert"}
        exec(compile(container["command"][3], "backup-alert", "exec"), script)
        return script

    def test_aws_backup_alert_sends_one_message_when_a_backup_failed_or_is_stale(self):
        now = datetime.datetime.now(datetime.timezone.utc)

        def stamp(hours):
            return (now - datetime.timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")

        def backup(name, cluster, created, phase, stopped=None):
            return {"metadata": {"name": name, "creationTimestamp": stamp(created)},
                    "spec": {"cluster": {"name": cluster}, "method": "plugin",
                             "pluginConfiguration": {"name": "barman-cloud.cloudnative-pg.io"}},
                    "status": {"phase": phase, **({"stoppedAt": stamp(stopped)} if stopped is not None else {})}}

        def job(name, created, condition):
            return {"metadata": {"name": name, "creationTimestamp": stamp(created),
                                 "ownerReferences": [{"kind": "CronJob", "name": "trove-artifact-backup"}]},
                    "status": {"conditions": [{"type": condition, "status": "True"}]}}

        def healthy():
            return {"clusters": [{"metadata": {"name": name, "creationTimestamp": stamp(100)}} for name in ("trove-db", "keycloak-db")],
                    "backups": [backup("trove-db-1", "trove-db", 3, "completed", 2.9), backup("keycloak-db-1", "keycloak-db", 2.8, "completed", 2.7)],
                    "jobs": [job("trove-artifact-backup-1", 26, "Failed"), job("trove-artifact-backup-2", 2, "Complete")]}

        def run(state, publish_fails=False):
            script, calls = self.backup_alert(), []

            def items(path):
                if isinstance(state, Exception):
                    raise state
                return state[path.rsplit("/", 1)[1]]

            def publish(arguments, check=False):
                # Like subprocess.run: a failed command raises only with check.
                calls.append(arguments)
                if publish_fails and check:
                    raise subprocess.CalledProcessError(255, arguments)

            script["items"] = items
            script["subprocess"] = type("Stand-in", (), {"run": staticmethod(publish)})
            with unittest.mock.patch.dict(os.environ, {"TOPIC_ARN": "arn:aws:sns:eu-central-1:111122223333:trove-test-spend-reports"}), \
                    contextlib.redirect_stdout(io.StringIO()):
                script["main"]()
            return calls

        self.assertEqual(run(healthy()), [])
        # A completed backup from the last 26 hours is enough while a newer one runs, and so is a backup that still runs.
        state = healthy()
        state["backups"].append(backup("trove-db-2", "trove-db", 1, "running"))
        state["backups"][1] = backup("keycloak-db-1", "keycloak-db", 1, "running")
        self.assertEqual(run(state), [])
        cases = []
        state = healthy()
        state["backups"].append(backup("trove-db-2", "trove-db", 1, "failed"))
        cases.append((state, ["The newest base backup of the database trove-db, trove-db-2, failed."]))
        state = healthy()
        state["backups"][1] = backup("keycloak-db-1", "keycloak-db", 30, "completed", 29)
        cases.append((state, ["The database keycloak-db has no base backup that ended in the last 26 hours."]))
        state = healthy()
        state["backups"][1] = backup("keycloak-db-1", "keycloak-db", 27, "running")
        cases.append((state, ["The database keycloak-db has no base backup that ended in the last 26 hours."]))
        state = healthy()
        state["jobs"].append(job("trove-artifact-backup-3", 1, "Failed"))
        cases.append((state, ["The newest artifact copy, trove-artifact-backup-3, failed."]))
        state = healthy()
        del state["clusters"][0]
        cases.append((state, ["The database trove-db does not exist."]))
        state = healthy()
        state["backups"] = [backup("keycloak-db-1", "keycloak-db", 2.8, "walArchivingFailing")]
        state["jobs"].append(job("trove-artifact-backup-3", 1, "Failed"))
        cases.append((state, ["The database trove-db has no base backup that ended in the last 26 hours.",
                              "The newest base backup of the database keycloak-db, keycloak-db-1, failed.",
                              "The newest artifact copy, trove-artifact-backup-3, failed."]))
        cases.append((urllib.error.URLError("refused"), ["The backup check could not read the backup state: <urlopen error refused>"]))
        for state, problems in cases:
            with self.subTest(problems=problems):
                call, = run(state)
                self.assertEqual(call, [
                    "aws", "sns", "publish", "--region", "eu-central-1",
                    "--topic-arn", "arn:aws:sns:eu-central-1:111122223333:trove-test-spend-reports",
                    "--subject", "Backup check failed in trove-test",
                    "--message", "\n".join(problems + ["", "AWS.md, Backups, describes how to inspect the backups and repeat one."]),
                    "--query", "MessageId", "--output", "text"])
        # A message that cannot be sent fails the job, which tries again.
        with self.assertRaises(subprocess.CalledProcessError):
            run(cases[0][0], publish_fails=True)

    def test_aws_backup_alert_judges_base_backups_like_the_runtime_observer(self):
        """Without archive generation labels, the alert and archive_generation.backup_state accept the same backups."""
        now = datetime.datetime(2026, 6, 1, 6, tzinfo=datetime.timezone.utc)
        script = self.backup_alert()
        cluster = {"metadata": {"name": "trove-db", "creationTimestamp": "2026-05-01T00:00:00Z"}}

        def backup(name, created, phase, stopped=None, **spec):
            return {"metadata": {"name": name, "creationTimestamp": created},
                    "spec": {"cluster": {"name": "trove-db"}, "method": "plugin",
                             "pluginConfiguration": {"name": "barman-cloud.cloudnative-pg.io"}, **spec},
                    "status": {"phase": phase, **({"stoppedAt": stopped} if stopped else {})}}

        cases = {
            "none": [],
            "current": [backup("a", "2026-06-01T03:00:00Z", "completed", "2026-06-01T03:05:00Z")],
            "stale": [backup("a", "2026-05-31T03:00:00Z", "completed", "2026-05-31T03:05:00Z")],
            "just within 26 hours": [backup("a", "2026-05-31T04:00:00Z", "completed", "2026-05-31T04:00:00Z")],
            "newest failed": [backup("a", "2026-05-31T03:00:00Z", "completed", "2026-05-31T03:05:00Z"),
                              backup("b", "2026-06-01T03:00:00Z", "failed")],
            "unknown phase": [backup("b", "2026-06-01T03:00:00Z", "walArchivingFailing")],
            "failed among the newest": [backup("a", "2026-06-01T03:00:00Z", "completed", "2026-06-01T03:05:00Z"),
                                        backup("b", "2026-06-01T03:00:00Z", "failed")],
            "older failure": [backup("a", "2026-05-31T03:00:00Z", "failed"),
                              backup("b", "2026-06-01T03:00:00Z", "completed", "2026-06-01T03:05:00Z")],
            "running": [backup("a", "2026-06-01T03:00:00Z", "running")],
            "running too long": [backup("a", "2026-05-31T03:00:00Z", "running")],
            "running after a recent one": [backup("a", "2026-05-31T05:00:00Z", "completed", "2026-05-31T05:05:00Z"),
                                           backup("b", "2026-06-01T03:00:00Z", "started")],
            "other method": [backup("a", "2026-06-01T03:00:00Z", "completed", "2026-06-01T03:05:00Z", method="volumeSnapshot")],
            "earlier cluster": [backup("a", "2026-04-30T03:00:00Z", "completed", "2026-04-30T03:05:00Z")],
        }
        for name, backups in cases.items():
            with self.subTest(case=name):
                try:
                    archive_generation.backup_state(cluster, backups, None, now)
                    accepted = True
                except ValueError:
                    accepted = False
                self.assertEqual(script["database_problem"]("trove-db", [cluster], backups, now) is None, accepted)
        self.assertEqual(script["LIMIT"], archive_generation.BACKUP_AGE_LIMIT)
        self.assertEqual(script["UNFINISHED"], archive_generation.UNFINISHED_BACKUP_PHASES)
        self.assertEqual(script["PLUGIN"], {"name": archive_generation.PLUGIN})

    def test_aws_gitops_uses_the_deployment_revision_for_all_trove_sources(self):
        root = yaml.safe_load((ROOT / "argocd-apps/aws/root-app.yaml").read_text())["spec"]["source"]
        applications = applications_of(self.rendered["argocd-apps", "aws"])
        for name, path in (("infrastructure", "infrastructure/aws"), ("apps", "apps/closed")):
            source = named(applications, "Application", name)["spec"]["source"]
            self.assertEqual(source["path"], f"TroveInfrastructure/{path}")
            self.assertEqual(source["targetRevision"], root["targetRevision"])
            self.assertEqual(source["repoURL"], root["repoURL"])
        chart, values = named(applications, "Application", "traefik")["spec"]["sources"]
        self.assertEqual(values["targetRevision"], root["targetRevision"])
        self.assertEqual(values["repoURL"], root["repoURL"])
        self.assertEqual(chart["helm"]["valueFiles"], [
            "$values/TroveInfrastructure/argocd-apps/prod/traefik-values.yaml",
            "$values/TroveInfrastructure/argocd-apps/aws/traefik-values.yaml",
        ])

    def test_a_database_is_degraded_while_archiving_or_its_last_backup_fails(self):
        values = yaml.safe_load((ROOT / "bootstrap/helm-values/base.yaml").read_text())
        rule = values["configs"]["cm"]["resource.customizations.health.postgresql.cnpg.io_Cluster"]
        runtime = lua51.LuaRuntime()
        check = runtime.eval(f"function(obj)\n{rule}\nend")
        def health(*conditions, phase="Cluster in healthy state"):
            status = {"phase": phase, "conditions": list(conditions)}
            return check(runtime.table_from({"status": status}, recursive=True)).status
        archiving = {"type": "ContinuousArchiving", "status": "True", "reason": "ContinuousArchivingSuccess"}
        succeeded = {"type": "LastBackupSucceeded", "status": "True", "reason": "LastBackupSucceeded"}
        self.assertEqual(health(), "Healthy")
        self.assertEqual(health(archiving, succeeded), "Healthy")
        # A backup that is starting is not a failure.
        self.assertEqual(health(archiving, succeeded | {"status": "False", "reason": "BackupStarted"}), "Healthy")
        self.assertEqual(health(archiving | {"status": "False", "reason": "ContinuousArchivingFailing"}, succeeded), "Degraded")
        self.assertEqual(health(archiving, succeeded | {"status": "False", "reason": "LastBackupFailed"}), "Degraded")
        self.assertEqual(health(archiving, succeeded, phase="Setting up primary"), "Progressing")
        self.assertEqual(health(archiving, succeeded, phase="Not enough disk space"), "Degraded")

    def test_a_child_is_healthy_only_for_its_current_source(self):
        values = yaml.safe_load((ROOT / "bootstrap/helm-values/base.yaml").read_text())
        rule = values["configs"]["cm"]["resource.customizations.health.argoproj.io_Application"]
        runtime = lua51.LuaRuntime()
        check = runtime.eval(f"function(obj)\n{rule}\nend")
        def health(application):
            return check(runtime.table_from(application, recursive=True)).status
        def changes(value):
            """Every copy of the source with one scalar changed."""
            for key, item in list(value.items() if isinstance(value, dict) else enumerate(value)):
                if isinstance(item, (dict, list)):
                    for changed in changes(item):
                        value[key] = changed
                        yield value
                else:
                    value[key] = not item if isinstance(item, bool) else f"{item}-changed"
                    yield value
                value[key] = item
        for application in applications_of(self.rendered["argocd-apps", "aws"]):
            field = "sources" if "sources" in application["spec"] else "source"
            application["status"] = {"health": {"status": "Healthy"}, "operationState": {"phase": "Succeeded"}, "sync": {
                "status": "Synced", "comparedTo": {field: set_aws_revision.without_empty(application["spec"][field])}}}
            if field == "sources":
                application["status"]["sync"]["comparedTo"]["source"] = {"repoURL": ""}
            with self.subTest(application=application["metadata"]["name"]):
                self.assertEqual(health(application), "Healthy")
                # The root applied another source, and the status still describes the previous one.
                for changed in changes(copy.deepcopy(application["spec"][field])):
                    current = {**application, "spec": {**application["spec"], field: changed}}
                    self.assertEqual(health(current), "Progressing")
                for status, expected in (({"operationState": {"phase": "Running"}}, "Progressing"),
                                         ({"operationState": {"phase": "Failed"}}, "Degraded"),
                                         ({"health": {"status": "Degraded"}}, "Degraded"),
                                         ({"sync": {"status": "Synced"}}, "Progressing"),
                                         ({"sync": {**application["status"]["sync"], "status": "OutOfSync"}}, "Progressing")):
                    self.assertEqual(health({**application, "status": {**application["status"], **status}}), expected)
        for source, compared, expected in (
            ({"path": "a", "kustomize": {"images": [], "namePrefix": ""}, "directory": {"recurse": False}}, {"path": "a"}, "Healthy"),
            ({"path": "a"}, {"path": "a", "kustomize": {"images": ["b"]}}, "Progressing"),
            ({"path": "a", "kustomize": {"images": ["b"]}}, {"path": "a", "kustomize": {"images": ["b", "c"]}}, "Progressing"),
            ({"path": "a", "kustomize": {"images": ["b"]}}, {"path": "a", "kustomize": "b"}, "Progressing"),
        ):
            with self.subTest(source=source, compared=compared):
                self.assertEqual(health({"spec": {"source": source}, "status": {
                    "health": {"status": "Healthy"}, "sync": {"status": "Synced", "comparedTo": {"source": compared}}}}), expected)
        self.assertEqual(health({"spec": {"source": {"path": "a"}}}), "Progressing")

    def test_aws_installs_the_cluster_components_the_overlays_need(self):
        applications = applications_of(self.rendered["argocd-apps", "aws"])
        infrastructure = self.rendered["infrastructure", "aws"]
        self.assertNotIn("bootstrap", [item["metadata"]["name"] for item in applications])
        for application in applications:
            with self.subTest(application=application["metadata"]["name"]):
                for source in application["spec"].get("sources", [application["spec"].get("source")]):
                    if "chart" in source:
                        self.assertRegex(source["targetRevision"], r"^v?\d+\.\d+\.\d+$")

        calico = named(applications, "Application", "calico")["spec"]["source"]
        self.assertEqual(calico["chart"], "tigera-operator")
        values = calico["helm"]["valuesObject"]
        self.assertRegex(values["tigeraOperator"]["version"], r"^v\d+\.\d+\.\d+@sha256:[0-9a-f]{64}$")
        self.assertEqual(values["installation"], {"kubernetesProvider": "EKS", "cni": {"type": "AmazonVPC"},
                                                  "calicoNetwork": {"bgp": "Disabled"}})
        argocd = yaml.safe_load((ROOT / "bootstrap/helm-values/aws.yaml").read_text())
        self.assertIn("resource.customizations.health.operator.tigera.io_Installation", argocd["configs"]["cm"])

        controller = named(applications, "Application", "aws-load-balancer-controller")
        values = controller["spec"]["source"]["helm"]["valuesObject"]
        version = controller["spec"]["source"]["targetRevision"]
        self.assertRegex(values["image"]["tag"], rf"^v{re.escape(version)}@sha256:[0-9a-f]{{64}}$")
        for integration in ("enableShield", "enableWaf", "enableWafv2", "enableServiceMutatorWebhook"):
            self.assertIs(values[integration], False)
        self.assertEqual(values["serviceAccount"]["name"], "aws-load-balancer-controller")
        self.assertEqual(controller["spec"]["destination"]["namespace"], "kube-system")
        self.assertEqual(set(values["defaultTags"]), {"Project", "Environment"})
        self.assertTrue(values["enableCertManager"])
        waves = {item["metadata"]["name"]: int(item["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"])
                 for item in applications}
        self.assertGreater(waves["aws-load-balancer-controller"], waves["cert-manager"])
        self.assertLess(waves["calico"], waves["infrastructure"])

        manager = named(applications, "Application", "cert-manager")
        values = manager["spec"]["source"]["helm"]["valuesObject"]
        self.assertEqual(values["serviceAccount"]["name"], "cert-manager")
        self.assertIn("eks.amazonaws.com/role-arn", values["serviceAccount"]["annotations"])

        storage = named(infrastructure, "StorageClass", "trove-ebs")
        self.assertEqual(storage["provisioner"], "ebs.csi.aws.com")
        self.assertEqual(storage["parameters"], {"type": "gp3", "encrypted": "true"})
        self.assertEqual(storage["volumeBindingMode"], "WaitForFirstConsumer")
        self.assertEqual(storage["reclaimPolicy"], "Retain")

        issuer = named(infrastructure, "ClusterIssuer", "letsencrypt-prod")["spec"]["acme"]
        self.assertEqual(issuer["server"], "https://acme-v02.api.letsencrypt.org/directory")
        solver, = issuer["solvers"]
        self.assertEqual(set(solver), {"dns01"})
        store = named(infrastructure, "ClusterSecretStore", "secret-store")["spec"]["provider"]["aws"]
        self.assertEqual(solver["dns01"]["route53"]["region"], store["region"])
        self.assertFalse([item for item in infrastructure if item["kind"] == "Certificate" and
                          item["metadata"]["name"] == "trove-main-tls-cert"])
        # Every consumer keeps the stable serving Secret.
        consumers = [route["spec"]["tls"]["secretName"] for route in infrastructure
                     if route["kind"] == "IngressRoute" and "tls" in route["spec"]]
        for document in infrastructure + self.rendered["apps", "aws"]:
            if document["kind"] == "Deployment":
                consumers += [volume["secret"]["secretName"] for volume in document["spec"]["template"]["spec"]
                              .get("volumes", []) if volume.get("secret", {}).get("secretName", "").endswith("-tls-secret")]
        self.assertEqual(len(consumers), 5)
        self.assertEqual(set(consumers), {"trove-main-tls-secret"})

    def test_inactive_and_empty_bootstrap_close_consumers_and_suspend_publisher(self):
        for generation in ("disabled", "generation-1"):
            for overlay in ("aws", "aws-dev"):
                with self.subTest(generation=generation, overlay=overlay):
                    components = ["../components/certificate-publication"]
                    if generation != "disabled":
                        components.append("../components/certificate-issuance")
                    components.append("../components/consumers-closed")
                    values = {**SITE_VALUES, "infrastructure_overlay": overlay, "apps_overlay": "closed", "public_access": "false",
                              "certificate_publisher_suspended": "true", "certificate_generation": generation,
                              "infrastructure_components": json.dumps(components), "apps_components": "[]"}
                    _, applications, children = render_site(values, deployment_annotations())
                    infra = children["infrastructure"]
                    self.assertEqual(any(item["kind"] == "Certificate" and item["metadata"]["name"] == "trove-main-tls-cert"
                                         for item in infra), generation != "disabled")
                    self.assertFalse([item for item in infra if item["kind"] == "IngressRoute" or
                                      item["metadata"]["name"] in ("keycloak", "keycloak-config-cli") and
                                      item["kind"] in ("Deployment", "Service", "Job")])
                    cron = named(infra, "CronJob", "trove-certificate-publisher")["spec"]
                    self.assertTrue(cron["suspend"])
                    self.assertFalse([item for item in infra if item["kind"] == "Job" and
                                      "certificate-publisher" in item["metadata"]["name"]])
                    pod = cron["jobTemplate"]["spec"]["template"]["spec"]
                    self.assertEqual(pod["containers"][0]["image"], f"ghcr.io/schmiedmayerlab/trove-server@sha256:{'a' * 64}")
                    self.assertTrue(pod["volumes"][0]["secret"]["optional"])
                    self.assertNotIn("args", pod["containers"][0])
                    self.assertEqual([(item["kind"], item["metadata"]["name"]) for item in children["apps"]],
                                     [("ConfigMap", "trove-consumers-closed")])
                    traefik = named(applications, "Application", "traefik")["spec"]["sources"][0]["helm"]["valuesObject"]
                    self.assertFalse(traefik["service"]["enabled"])
                    self.assertFalse(traefik["deployment"]["enabled"])
                    for forbidden in ("trove-main-tls-restore", "trove-main-tls-save", "PushSecret"):
                        self.assertNotIn(forbidden, json.dumps(infra))

    def test_internal_consumers_run_without_a_public_route_and_without_the_server(self):
        for overlay in ("aws", "aws-dev"):
            with self.subTest(overlay=overlay):
                values = {**SITE_VALUES, "infrastructure_overlay": overlay, "apps_overlay": overlay, "public_access": "false",
                          "infrastructure_components": json.dumps(["../components/certificate-publication", "../components/consumers-internal"]),
                          "apps_components": json.dumps(["../components/consumers-internal"])}
                _, applications, children = render_site(values, deployment_annotations())
                infra, apps = children["infrastructure"], children["apps"]
                self.assertFalse([item for item in infra + apps if item["kind"] in ("Ingress", "IngressRoute") or
                                  item["metadata"]["name"] == "keycloak-config-cli" and item["kind"] == "Job"])
                self.assertFalse([item for item in infra + apps if item["kind"] == "Service" and
                                  item["spec"].get("type", "ClusterIP") != "ClusterIP"])
                self.assertEqual(named(infra, "Deployment", "keycloak")["spec"].get("replicas", 1), 1)
                self.assertEqual(named(apps, "Deployment", "trove-server")["spec"]["replicas"], 0)
                self.assertTrue(named(apps, "CronJob", "trove-artifact-cleanup")["spec"]["suspend"])
                # The restore tool reads these.
                self.assertIn("TROVE_DATABASE_GENERATION", named(apps, "ConfigMap", "trove-server-config")["data"])
                named(apps, "Job", "trove-database-operator")
                traefik = named(applications, "Application", "traefik")["spec"]["sources"][0]["helm"]["valuesObject"]
                self.assertEqual((traefik["service"]["enabled"], traefik["deployment"]["enabled"]), (False, False))

    def test_registered_trusted_certificate_publication(self):
        for environment in ("dev", "staging", "prod"):
            with self.subTest(environment=environment):
                host = f"{environment}.trove.example.net"
                role = f"arn:aws:iam::111122223333:role/trove-{environment}-certificate-publisher"
                overlay = "aws-dev" if environment == "dev" else "aws"
                values = {**SITE_VALUES, "hostname": host, "cluster_name": f"trove-{environment}",
                          "infrastructure_overlay": overlay, "apps_overlay": overlay,
                          "certificate_environment": environment, "certificate_publisher_role_arn": role,
                          "certificate_generation": "generation-1",
                          "infrastructure_components": json.dumps(["../components/certificate-publication", "../components/certificate-issuance"])}
                _, applications, children = render_site(values, deployment_annotations())
                for name in ("infrastructure", "apps"):
                    source = named(applications, "Application", name)["spec"]["source"]
                    self.assertEqual(source["path"], f"TroveInfrastructure/{name}/{overlay}")
                    self.assertEqual(source["targetRevision"], deployment_annotations()["troveplatform.org/revision"])
                    self.assertEqual(source["repoURL"], "https://github.com/SchmiedmayerLab/Trove.git")
                traefik = named(applications, "Application", "traefik")["spec"]["sources"][0]["helm"]["valuesObject"]
                self.assertTrue(traefik["service"]["enabled"])
                self.assertTrue(traefik["deployment"]["enabled"])
                infra = children["infrastructure"]
                cert = named(infra, "Certificate", "trove-main-tls-cert")["spec"]
                self.assertEqual(cert["dnsNames"], [host])
                self.assertEqual(cert["issuerRef"]["name"], "letsencrypt-prod")
                self.assertEqual(cert["secretName"], "trove-main-tls-issued")
                self.assertFalse([item for item in infra if item["kind"] == "Secret" and
                                  item["metadata"]["name"].startswith("trove-main-tls-")])
                account = named(infra, "ServiceAccount", "trove-certificate-publisher")
                self.assertEqual(account["metadata"]["annotations"], {
                    "eks.amazonaws.com/role-arn": role, "eks.amazonaws.com/sts-regional-endpoints": "true"})
                self.assertEqual(named(infra, "ClusterRole", "trove-certificate-publisher")["rules"], [
                    {"apiGroups": [""], "resources": ["namespaces"], "resourceNames": ["kube-system"], "verbs": ["get"]}])
                self.assertEqual(named(infra, "Role", "trove-certificate-publisher")["rules"], [
                    {"apiGroups": [""], "resources": ["secrets"], "resourceNames": ["trove-main-tls-secret"],
                     "verbs": ["get", "patch"]}])
                for kind, role_kind in (("RoleBinding", "Role"), ("ClusterRoleBinding", "ClusterRole")):
                    binding = named(infra, kind, "trove-certificate-publisher")
                    self.assertEqual(binding["subjects"], [{"kind": "ServiceAccount", "namespace": "trove",
                                                           "name": "trove-certificate-publisher"}])
                    self.assertEqual(binding["roleRef"]["kind"], role_kind)
                    self.assertEqual(binding["roleRef"]["name"], "trove-certificate-publisher")
                cron = named(infra, "CronJob", "trove-certificate-publisher")["spec"]
                self.assertEqual(cron["concurrencyPolicy"], "Forbid")
                self.assertIs(cron["suspend"], False)
                self.assertEqual((cron["schedule"], cron["startingDeadlineSeconds"]), ("*/2 * * * *", 60))
                # Beside the longest wait for Secrets Manager, a run has two minutes for its start and its work.
                settling = int(re.search(r"static let limit = Duration\.seconds\((\d+)\)", (
                    ROOT.parent / "TroveServer/Sources/TroveServer/Core/CertificateSettlingBudget.swift").read_text()).group(1))
                deadline = cron["jobTemplate"]["spec"]["activeDeadlineSeconds"]
                self.assertEqual((cron["jobTemplate"]["spec"]["backoffLimit"], deadline), (0, settling + 120))
                self.assertEqual(setup_aws_environment.publisher.JOB_DEADLINE, deadline)
                # Only the Job's deadline ends a run.
                self.assertNotIn("activeDeadlineSeconds", cron["jobTemplate"]["spec"]["template"]["spec"])
                self.assertGreater(setup_aws_environment.PUBLISHER_LIMIT, deadline)
                self.assertGreater(setup_aws_environment.SETTLE_LIMIT, deadline)
                # The first run after a site opens starts at the next even minute.
                self.assertGreater(run_aws_procedure.PUBLICATION_LIMIT, deadline + 120)
                pod = cron["jobTemplate"]["spec"]["template"]["spec"]
                self.assertEqual(pod["serviceAccountName"], "trove-certificate-publisher")
                container, = pod["containers"]
                self.assertEqual(container["image"], f"ghcr.io/schmiedmayerlab/trove-server@sha256:{'a' * 64}")
                self.assertEqual(container["command"], ["./TroveServer", "publish-certificate"])
                self.assertNotIn("args", container)
                self.assertEqual(container["env"], [
                    {"name": "TROVE_ENVIRONMENT", "value": environment},
                    {"name": "TROVE_TLS_HOSTNAME", "value": host},
                    {"name": "TROVE_TLS_SECRET_ARN", "value": values["certificate_secret_arn"]},
                    {"name": "TROVE_TLS_ACTIVE_GENERATION", "value": "generation-1"},
                    {"name": "AWS_REGION", "value": values["region"]},
                ])
                # The IRSA webhook supplies AWS_ROLE_ARN and AWS_WEB_IDENTITY_TOKEN_FILE at pod admission.
                self.assertNotIn("envFrom", container)
                self.assertTrue(pod["automountServiceAccountToken"])
                self.assertEqual(container["volumeMounts"], [{
                    "name": "issued-tls", "mountPath": "/var/run/trove/tls-issued/", "readOnly": True}])
                self.assertEqual(pod["volumes"], [{"name": "issued-tls", "secret": {
                    "secretName": "trove-main-tls-issued", "optional": True, "defaultMode": 0o440,
                    "items": [{"key": "tls.crt", "path": "tls.crt"}, {"key": "tls.key", "path": "tls.key"}]
                }}])
                peers = named(infra, "NetworkPolicy", "allow-certificate-publisher-egress")["spec"]["egress"]
                self.assertEqual([rule["to"] for rule in peers], [json.loads(values[key]) for key in
                                 ("sts_peers", "secrets_manager_peers")])
                # The publisher brings its own access to the Kubernetes API, equal to that of the other workloads except for the pods.
                shared, own = (named(infra, "NetworkPolicy", name) for name in
                               ("allow-kubernetes-api-egress", "allow-certificate-publisher-api-egress"))
                self.assertEqual({key: own[key] for key in ("apiVersion", "spec")}, {
                    "apiVersion": shared["apiVersion"], "spec": shared["spec"] | {"selector": "app == 'trove-certificate-publisher'"}})
                self.assertEqual(own["metadata"]["namespace"], "trove")
                self.assertNotIn("trove-certificate-publisher", shared["spec"]["selector"])
                for route in ("trove-ingress", "auth-ingress"):
                    self.assertEqual(named(infra, "IngressRoute", route)["spec"]["tls"]["secretName"], "trove-main-tls-secret")
                for workload in ("trove-server", "trove-web", "keycloak"):
                    spec = named(infra + children["apps"], "Deployment", workload)["spec"]["template"]["spec"]
                    serving, = [v for v in spec["volumes"] if v["name"] in ("https", "serving-identity")]
                    self.assertEqual(serving["secret"]["secretName"], "trove-main-tls-secret")
                self.assertNotIn("letsencrypt-staging", json.dumps(children))
                self.assertNotIn("trove-rehearsal-tls-", json.dumps(children))
                for forbidden in (*PLACEHOLDERS, "trove-main-tls-restore", "trove-main-tls-save", "PushSecret"):
                    self.assertNotIn(forbidden, json.dumps(children))

    def test_rehearsal_isolates_the_issuer_and_all_five_tls_consumers(self):
        components = json.dumps(["../components/staging-certificate"])
        for overlay in ("aws", "aws-dev"):
            with self.subTest(overlay=overlay):
                values = {**SITE_VALUES, "infrastructure_overlay": overlay, "apps_overlay": overlay, "hostname": "tlsrehearsal.trove.example.net",
                          "cluster_name": "trove-tlsrehearsal", "infrastructure_components": components,
                          "certificate_environment": "tlsrehearsal", "certificate_secret_arn": "disabled",
                          "certificate_publisher_role_arn": "disabled",
                          "apps_components": components}
                children = render_site(values, deployment_annotations())[2]
                infrastructure = children["infrastructure"]
                documents = infrastructure + children["apps"]
                text = json.dumps(documents)
                for forbidden in (*PLACEHOLDERS, "letsencrypt-prod", "trove-main-tls-", "tls-certificate",
                                  "trove-certificate-publisher", "PushSecret", "acme-v02.api.letsencrypt.org"):
                    self.assertNotIn(forbidden, text)
                issuer, = [item for item in infrastructure if item["kind"] == "ClusterIssuer"]
                self.assertEqual(issuer["metadata"]["name"], "letsencrypt-staging")
                acme = issuer["spec"]["acme"]
                self.assertEqual(acme["server"], "https://acme-staging-v02.api.letsencrypt.org/directory")
                self.assertEqual(acme["solvers"], [{"dns01": {"route53": {
                    "region": values["region"], "hostedZoneID": values["hosted_zone_id"]}}}])
                self.assertNotIn("trove-certificate-publisher", json.dumps(documents))
                certificate = named(infrastructure, "Certificate", "trove-rehearsal-tls-cert")["spec"]
                self.assertEqual(certificate["issuerRef"], {"name": "letsencrypt-staging", "kind": "ClusterIssuer", "group": "cert-manager.io"})
                self.assertEqual(certificate["dnsNames"], [values["hostname"]])
                serving = "trove-rehearsal-tls-secret"
                self.assertEqual(certificate["secretName"], serving)
                for route in ("trove-ingress", "auth-ingress"):
                    self.assertEqual(named(infrastructure, "IngressRoute", route)["spec"]["tls"]["secretName"], serving)
                for workload in ("trove-server", "trove-web", "keycloak"):
                    pod = named(documents, "Deployment", workload)["spec"]["template"]["spec"]
                    volume, = [volume for volume in pod["volumes"] if volume["name"] in ("https", "serving-identity")]
                    self.assertEqual(volume["secret"]["secretName"], serving)

    def test_every_extension_database_runs_the_server_the_extension_image_was_built_for(self):
        # The pinned TimescaleDB extension image is built for PostgreSQL 18.7.
        for environment in ("prod", "aws", "aws-dev"):
            with self.subTest(environment=environment):
                documents = render(ROOT / "infrastructure" / environment)
                trove, keycloak = (named(documents, "Cluster", name)["spec"] for name in ("trove-db", "keycloak-db"))
                self.assertEqual(trove["imageName"], keycloak["imageName"])
                self.assertRegex(trove["imageName"],
                                 r"^ghcr\.io/cloudnative-pg/postgresql:18\.7-minimal-trixie@sha256:[0-9a-f]{64}$")
                extension, = trove["postgresql"]["extensions"]
                self.assertRegex(extension["image"]["reference"], EXTENSION_IMAGE)

    def test_aws_development_overlays_change_only_sizing_and_the_preview_marking(self):
        def sizing(documents):
            sizes, others = [], []
            for document in documents:
                document = json.loads(json.dumps(document))
                key = (document["kind"], document["metadata"]["name"])
                if key == ("ConfigMap", "trove-web-config"):
                    sizes.append((key, "preview", document["data"].pop("VITE_DEVELOPMENT_PREVIEW", None)))
                if document["kind"] == "PodDisruptionBudget":
                    sizes.append((key, "budget", document["spec"]))
                    continue
                if document["kind"] == "Cluster":
                    sizes.append((key, "storage", document["spec"]["storage"].pop("size")))
                    sizes.append((key, "resources", document["spec"].pop("resources", {}).get("requests", {})))
                if document["kind"] == "Deployment":
                    sizes.append((key, "replicas", document["spec"].pop("replicas", 1)))
                    for container in document["spec"]["template"]["spec"]["containers"]:
                        sizes.append((key, container["name"], container.get("resources", {}).pop("requests", {})))
                others.append(document)
            return sizes, others

        def quantity(value):
            value = str(value)
            for suffix, factor in (("m", 0.001), ("Mi", 2 ** 20), ("Gi", 2 ** 30)):
                if value.endswith(suffix):
                    return float(value[:-len(suffix)]) * factor
            return float(value)

        requests = {"cpu": 0.0, "memory": 0.0}
        sidecar = named(render(ROOT / "infrastructure/aws-dev"), "ObjectStore", "trove-backup")["spec"][
            "instanceSidecarConfiguration"]["resources"]["requests"]
        for layer in ("apps", "infrastructure"):
            with self.subTest(layer=layer):
                production, development = render(ROOT / layer / "aws"), render(ROOT / layer / "aws-dev")
                production_sizes, production_rest = sizing(production)
                development_sizes, development_rest = sizing(development)
                self.assertEqual(development_rest, production_rest)
                self.assertNotEqual(development_sizes, production_sizes)
                self.assertFalse(any(kind == "PodDisruptionBudget" for (kind, _), *_ in development_sizes))
                if layer == "apps":
                    # Only the development overlay marks the dashboard; the production overlay keeps the default.
                    preview = (("ConfigMap", "trove-web-config"), "preview")
                    self.assertIn((*preview, "true"), development_sizes)
                    self.assertIn((*preview, None), production_sizes)
                for document in development:
                    if document["kind"] == "Cluster":
                        self.assertEqual(document["spec"]["instances"], 1)
                        for resource, value in document["spec"]["resources"]["requests"].items():
                            requests[resource] += quantity(value)
                        # The Barman Cloud sidecar of each instance.
                        for resource, value in sidecar.items():
                            requests[resource] += quantity(value)
                    if document["kind"] == "Deployment":
                        replicas = document["spec"].get("replicas", 1)
                        self.assertEqual(replicas, 1)
                        for container in document["spec"]["template"]["spec"]["containers"]:
                            for resource, value in container.get("resources", {}).get("requests", {}).items():
                                requests[resource] += replicas * quantity(value)
        # AWS.md states the sum with the controllers and add-ons on two t3.large nodes.
        self.assertLessEqual(requests["cpu"], 0.75)
        self.assertLessEqual(requests["memory"], 3.9 * 2 ** 30)

    def test_aws_revision_and_digests_reach_every_source_of_this_repository(self):
        root = yaml.safe_load((ROOT / "argocd-apps/aws/root-app.yaml").read_text())["spec"]["source"]

        def deploy(revision, digit):
            annotations = {"troveplatform.org/revision": revision,
                           "troveplatform.org/fhir-validator-identity": f"sha256:{digit * 64}"}
            annotations.update({f"troveplatform.org/{name}-digest": f"sha256:{digit * 64}"
                                for name in ("server", "web", "fhir-validator", "document-extractor")})
            with tempfile.TemporaryDirectory() as directory:
                return render_source(copy_tree(directory), {**root, "kustomize": {
                    "commonAnnotations": annotations, "forceCommonAnnotations": True}})

        first, second = deploy("1" * 40, "a"), deploy("2" * 40, "b")
        # Without --force, kustomize refuses keys that the overlay already holds.
        with tempfile.TemporaryDirectory() as directory, self.assertRaises(ValueError):
            render_source(copy_tree(directory), {**root, "kustomize": {
                "commonAnnotations": {"troveplatform.org/revision": "1" * 40}}})
        self.assertEqual([item["metadata"]["name"] for item in first], [item["metadata"]["name"] for item in second])
        for before, after in zip(first, second):
            name = before["metadata"]["name"]
            with self.subTest(application=name):
                spec = after["spec"]
                if before["metadata"].get("labels", {}).get("troveplatform.org/revision-source") == "single":
                    self.assertEqual(before["spec"]["source"]["targetRevision"], "1" * 40)
                    self.assertEqual(spec["source"]["targetRevision"], "2" * 40)
                    self.assertEqual(spec["source"]["repoURL"], root["repoURL"])
                    spec["source"]["targetRevision"] = "1" * 40
                if name == "traefik":
                    self.assertEqual(spec["sources"][1]["targetRevision"], "2" * 40)
                    self.assertEqual(spec["sources"][1]["repoURL"], root["repoURL"])
                    spec["sources"][1]["targetRevision"] = "1" * 40
                if name == "infrastructure":
                    self.assertEqual(spec["source"]["kustomize"]["images"],
                                     [f"ghcr.io/schmiedmayerlab/trove-server@sha256:{'b' * 64}"])
                    spec["source"]["kustomize"]["images"] = before["spec"]["source"]["kustomize"]["images"]
                if name == "apps":
                    images = spec["source"]["kustomize"]["images"]
                    self.assertEqual([image.split("@")[1] for image in images], [f"sha256:{'b' * 64}"] * 4)
                    spec["source"]["kustomize"]["images"] = [image.replace("b" * 64, "a" * 64) for image in images]
                    self.assertEqual([image.split("@")[0] for image in images], [
                        "ghcr.io/schmiedmayerlab/trove-server", "ghcr.io/schmiedmayerlab/trove-web",
                        "ghcr.io/schmiedmayerlab/trove-fhir-validator",
                        "ghcr.io/schmiedmayerlab/trove-authoring-worker"])
                    identity = spec["source"]["kustomize"]["commonAnnotations"]
                    self.assertEqual(identity, {"troveplatform.org/fhir-validator-identity": f"sha256:{'b' * 64}"})
                    identity["troveplatform.org/fhir-validator-identity"] = f"sha256:{'a' * 64}"
                after["metadata"]["annotations"] = before["metadata"]["annotations"]
                # Only revisions and digests differ; chart versions stay as committed.
                self.assertEqual(after, before)

    def test_a_recovery_bootstrap_replaces_only_the_named_databases_origin(self):
        clusters = {"trove-db": ("trove", "trove-postgres-credentials"), "keycloak-db": ("keycloak", "keycloak-postgres-credentials")}
        _, _, empty = render_site(SITE_VALUES, deployment_annotations())
        for restored in (["trove-db"], ["keycloak-db"], list(clusters)):
            with self.subTest(restored=restored):
                values = SITE_VALUES | {"infrastructure_components": json.dumps([f"../components/{name}-recovery" for name in restored])}
                values |= {name.replace("-", "_") + "_recovery_source": f"{name}-source" for name in restored}
                _, _, layers = render_site(values, deployment_annotations())
                for name, (database, secret) in clusters.items():
                    current = named(layers["infrastructure"], "Cluster", name)
                    previous = copy.deepcopy(named(empty["infrastructure"], "Cluster", name))
                    if name in restored:
                        previous["spec"]["bootstrap"] = {"recovery": {"source": "origin", "database": database,
                                                                      "owner": database, "secret": {"name": secret}}}
                        previous["spec"]["externalClusters"] = [{"name": "origin", "plugin": {
                            "name": "barman-cloud.cloudnative-pg.io",
                            "parameters": {"barmanObjectName": "trove-backup", "serverName": f"{name}-source"}}}]
                        # The restore tool creates the Cluster as the root renders it later, so Argo CD changes nothing.
                        self.assertEqual(recover_aws_environment.recovery_cluster(
                            named(empty["infrastructure"], "Cluster", name), f"{name}-source"), current)
                    self.assertEqual(current, previous)

    def test_archive_generation_names_the_archives_and_the_database_generation(self):
        generation = SITE_VALUES["archive_generation"]
        _, _, legacy = render_site(SITE_VALUES | {"archive_generation": ""}, deployment_annotations())
        _, _, named_archives = render_site(SITE_VALUES, deployment_annotations())
        for database in ("trove-db", "keycloak-db"):
            previous = named(legacy["infrastructure"], "Cluster", database)
            current = named(named_archives["infrastructure"], "Cluster", database)
            parameters = current["spec"]["plugins"][0]["parameters"]
            self.assertEqual(parameters.pop("serverName"), f"{database}-{generation}")
            self.assertEqual(current, previous)
        # The server and the artifact cleanup read the same value, and the server's pods follow it.
        self.assertNotIn("TROVE_DATABASE_GENERATION", json.dumps(legacy))
        apps = named_archives["apps"]
        self.assertEqual(named(apps, "ConfigMap", "trove-server-config")["data"].pop("TROVE_DATABASE_GENERATION"), generation)
        reference = {"name": "TROVE_DATABASE_GENERATION", "valueFrom": {"configMapKeyRef": {
            "name": "trove-server-config", "key": "TROVE_DATABASE_GENERATION"}}}
        server = named(apps, "Deployment", "trove-server")["spec"]["template"]
        self.assertEqual(server["metadata"]["annotations"].pop("troveplatform.org/database-generation"), generation)
        cleanup = named(apps, "CronJob", "trove-artifact-cleanup")["spec"]["jobTemplate"]["spec"]["template"]
        for template, name in ((server, "trove-server-container"), (cleanup, "cleanup-artifacts")):
            container = next(item for item in template["spec"]["containers"] if item["name"] == name)
            container["env"].remove(reference)
        self.assertEqual(named_archives, legacy)

    def test_aws_site_values_and_a_deployment_leave_no_placeholder(self):
        template = SITE_TEMPLATE.read_text()
        variables = set(re.findall(r"\$\{([a-z_]+)\}", template)) | set(re.findall(r"%\{ if ([a-z_]+) [=!]=", template))
        site = (ROOT / "terraform/aws-cluster/site.tf").read_text()
        supplied = set(re.findall(r"^    ([a-z_]+) += ", site[site.index("site_values = {"):], re.MULTILINE))
        self.assertEqual(variables, set(SITE_VALUES))
        self.assertEqual(supplied, set(SITE_VALUES))

        root = yaml.safe_load((ROOT / "argocd-apps/aws/root-app.yaml").read_text())
        root_documents, applications, children = render_site(SITE_VALUES, deployment_annotations())

        self.assertEqual(set(children), {"infrastructure", "apps"})
        traefik = named(applications, "Application", "traefik")["spec"]["sources"][0]["helm"]
        values = {}
        for path in traefik["valueFiles"]:
            values = merged(values, yaml.safe_load((ROOT.parent / path.removeprefix("$values/")).read_text()))
        values = merged(values, traefik["valuesObject"])
        rendered = {"root": root_documents, "traefik values": values, **children}
        for name, documents in rendered.items():
            text = json.dumps(documents)
            for placeholder in PLACEHOLDERS:
                with self.subTest(rendered=name, placeholder=placeholder):
                    self.assertNotIn(placeholder, text)

        infrastructure, apps = children["infrastructure"], children["apps"]
        for application in applications:
            self.assertEqual(application["spec"]["project"], root["spec"]["project"])
        self.assertEqual(named(applications, "Application", "infrastructure")["spec"]["source"]["path"],
                         "TroveInfrastructure/infrastructure/aws-dev")
        # The development volumes have reached these sizes, and a volume does not shrink.
        self.assertEqual({name: named(infrastructure, "Cluster", name)["spec"]["storage"]["size"]
                          for name in ("trove-db", "keycloak-db")}, {"trove-db": "10Gi", "keycloak-db": "20Gi"})
        self.assertEqual(named(apps, "Deployment", "trove-server")["spec"]["replicas"], 1)
        host = SITE_VALUES["hostname"]
        self.assertNotIn("trove-main-tls-cert", {item["metadata"]["name"] for item in infrastructure})
        self.assertEqual(named(infrastructure, "ClusterIssuer", "letsencrypt-prod")["spec"]["acme"]["solvers"][0],
                         {"dns01": {"route53": {"region": "eu-central-1", "hostedZoneID": "Z0123456789EXAMPLE"}}})
        server_config = named(apps, "ConfigMap", "trove-server-config")["data"]
        self.assertEqual((server_config["KEYCLOAK_RESEARCHER_ISSUER"], server_config["KEYCLOAK_PARTICIPANT_ISSUER"]),
                         (f"https://{host}/auth/realms/trove-researchers", f"https://{host}/auth/realms/trove"))
        # Without an identity provider, team invitations name email addresses and no domain is listed; empty counts as unset.
        self.assertEqual((server_config["KEYCLOAK_IDENTITY_CLAIM"], server_config["TEAM_INVITATION_DOMAINS"]), ("", ""))
        pod = named(apps, "Deployment", "trove-server")["spec"]["template"]
        server = pod["spec"]["containers"][0]
        self.assertEqual(server["image"], f"ghcr.io/schmiedmayerlab/trove-server@sha256:{'a' * 64}")
        # The server reads the candidate's validator identity from its pod annotation.
        identity = next(entry for entry in server["env"] if entry["name"] == "FHIR_VALIDATOR_IDENTITY")
        key = re.fullmatch(r"metadata\.annotations\['(.+)'\]", identity["valueFrom"]["fieldRef"]["fieldPath"]).group(1)
        self.assertEqual(pod["metadata"]["annotations"][key], f"sha256:{'c' * 64}")
        peers = {name: named(infrastructure, "NetworkPolicy", name)["spec"]["egress"][index]["to"] for name, index in (
            ("allow-server-to-keycloak-egress", 0), ("allow-config-cli-to-keycloak-egress", 0), ("allow-server-to-aws-storage", 0))}
        self.assertEqual(peers["allow-server-to-keycloak-egress"], json.loads(SITE_VALUES["load_balancer_peers"]))
        self.assertEqual(peers["allow-config-cli-to-keycloak-egress"], json.loads(SITE_VALUES["load_balancer_peers"]))
        self.assertEqual(peers["allow-server-to-aws-storage"], json.loads(SITE_VALUES["storage_endpoint_peers"]))
        self.assertEqual(named(infrastructure, "NetworkPolicy", "allow-backup-to-aws-storage")["spec"]["egress"][0]["to"],
                         json.loads(SITE_VALUES["storage_endpoint_peers"]))
        self.assertEqual(named(infrastructure, "NetworkPolicy", "allow-artifact-backup-to-secrets-manager")["spec"][
            "egress"][0]["to"], json.loads(SITE_VALUES["secrets_manager_peers"]))
        self.assertEqual(named(infrastructure, "ObjectStore", "trove-backup")["spec"]["configuration"]["destinationPath"],
                         f"s3://{SITE_VALUES['backup_bucket']}/databases")
        for cluster in ("trove-db", "keycloak-db"):
            template = named(infrastructure, "Cluster", cluster)["spec"]["serviceAccountTemplate"]
            self.assertEqual(template["metadata"]["annotations"]["eks.amazonaws.com/role-arn"],
                             SITE_VALUES[f"{cluster.replace('-', '_')}_backup_role_arn"])
        self.assertEqual(named(infrastructure, "ServiceAccount", "trove-artifact-backup")["metadata"]["annotations"][
            "eks.amazonaws.com/role-arn"], SITE_VALUES["artifact_backup_role_arn"])
        self.assertEqual(named(apps, "ServiceAccount", "trove-artifact-cleanup")["metadata"]["annotations"][
            "eks.amazonaws.com/role-arn"], SITE_VALUES["artifact_cleanup_role_arn"])
        copy, = named(infrastructure, "CronJob", "trove-artifact-backup")["spec"]["jobTemplate"]["spec"]["template"][
            "spec"]["containers"]
        self.assertEqual({entry["name"]: entry["value"] for entry in copy["env"] if entry["name"] != "HOME"},
                         {"ARTIFACT_BUCKET": SITE_VALUES["artifact_bucket"], "BACKUP_BUCKET": SITE_VALUES["backup_bucket"],
                          "KEYRING_SECRET": SITE_VALUES["keyring_secret"]})
        # The backup alert publishes with its own role to the report topic, and reaches STS through its endpoint.
        self.assertEqual(named(infrastructure, "ServiceAccount", "trove-backup-alert")["metadata"]["annotations"][
            "eks.amazonaws.com/role-arn"], SITE_VALUES["backup_alert_role_arn"])
        check, = named(infrastructure, "CronJob", "trove-backup-alert")["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"]
        self.assertEqual({entry["name"]: entry["value"] for entry in check["env"] if entry["name"] != "HOME"},
                         {"TOPIC_ARN": SITE_VALUES["backup_alert_topic_arn"]})
        self.assertEqual(named(infrastructure, "NetworkPolicy", "allow-backup-alert-egress")["spec"]["egress"][0]["to"],
                         json.loads(SITE_VALUES["sts_peers"]))
        annotations = values["service"]["annotations"]
        self.assertEqual(annotations["service.beta.kubernetes.io/aws-load-balancer-subnets"],
                         SITE_VALUES["load_balancer_subnets"])
        self.assertEqual(annotations["service.beta.kubernetes.io/aws-load-balancer-eip-allocations"],
                         SITE_VALUES["load_balancer_allocations"])
        controller = named(applications, "Application", "aws-load-balancer-controller")["spec"]["source"]["helm"]
        self.assertEqual(controller["valuesObject"]["defaultTags"], {"Environment": "test", "Project": "Trove"})

    def test_aws_recovery_modes_keep_the_same_sizing_and_nonbackup_resources(self):
        backup_resources = {
            ("ObjectStore", "trove-backup"),
            ("ScheduledBackup", "trove-db-daily"), ("ScheduledBackup", "keycloak-db-daily"),
            ("ServiceAccount", "trove-artifact-backup"), ("CronJob", "trove-artifact-backup"),
            ("NetworkPolicy", "allow-backup-to-aws-storage"),
            ("NetworkPolicy", "allow-artifact-backup-to-secrets-manager"),
            ("ServiceAccount", "trove-backup-alert"), ("Role", "trove-backup-alert"), ("RoleBinding", "trove-backup-alert"),
            ("CronJob", "trove-backup-alert"), ("NetworkPolicy", "allow-backup-alert-egress"),
        }
        configured = {**IDENTITY_PROVIDER_SITE_VALUES,
                      "infrastructure_components": json.dumps(["../components/identity-provider", "../components/staging-certificate"])}
        for overlay, values in (("aws", SITE_VALUES), ("aws-dev", configured)):
            with self.subTest(overlay=overlay):
                dev_values = {name: value.replace("trove-test", "trove-dev") for name, value in values.items()}
                bounded = {**dev_values, "apps_overlay": overlay, "infrastructure_overlay": overlay,
                           "hostname": "dev.trove.example.net", "default_tags": json.dumps({"Environment": "dev", "Project": "Trove"})}
                disposable = {**bounded, "infrastructure_overlay": f"{overlay}-disposable",
                              "recovery_mode": "disposable"}
                bounded_children = render_site(bounded, deployment_annotations())[2]
                root, applications, disposable_children = render_site(disposable, deployment_annotations())
                self.assertEqual(bounded_children["apps"], disposable_children["apps"])
                self.assert_operator_verifies_the_database(bounded_children["apps"])
                infrastructure = bounded_children["infrastructure"]
                self.assertNotIn("retentionPolicy", named(infrastructure, "ObjectStore", "trove-backup")["spec"])
                self.assert_backup_schedules(infrastructure)
                expected = []
                removed = set()
                for document in infrastructure:
                    key = (document["kind"], document["metadata"]["name"])
                    if key in backup_resources:
                        removed.add(key)
                        continue
                    if document["kind"] == "Cluster":
                        for field in ("plugins", "inheritedMetadata", "serviceAccountTemplate"):
                            del document["spec"][field]
                    expected.append(document)
                self.assertEqual(removed, backup_resources)
                self.assertEqual(disposable_children["infrastructure"], expected)
                # Deleting a database keeps its volume in both modes, and the deployment takes and expires no volume snapshots.
                for documents in (infrastructure, disposable_children["infrastructure"]):
                    self.assertEqual(named(documents, "StorageClass", "trove-ebs")["reclaimPolicy"], "Retain")
                    self.assertEqual({item["spec"]["storage"]["storageClass"] for item in documents if item["kind"] == "Cluster"},
                                     {"trove-ebs"})
                    self.assertFalse([item["kind"] for item in documents if item["kind"].startswith("VolumeSnapshot")])
                self.assertFalse(any(item["kind"] in ("ScheduledBackup", "ObjectStore")
                                     for item in disposable_children["infrastructure"]))
                patches = named(applications, "Application", "infrastructure")["spec"]["source"]["kustomize"]["patches"]
                for name in {name for _, name in backup_resources} | {"serviceAccountTemplate"}:
                    self.assertNotIn(name, json.dumps(patches))
                for placeholder in PLACEHOLDERS:
                    self.assertNotIn(placeholder, json.dumps([root, disposable_children]))

    def test_aws_inference_provider_renders_only_with_its_site_values(self):
        component = {("ConfigMap", "trove-inference-provider"), ("ExternalSecret", "trove-inference-keyring"),
                     ("NetworkPolicy", "allow-server-to-inference-provider-egress"),
                     ("NetworkPolicy", "allow-server-to-credential-vault"),
                     ("NetworkPolicy", "allow-database-operator-to-credential-vault")}
        without = render_site(SITE_VALUES, deployment_annotations())[2]["apps"]
        self.assertFalse(component & {(item["kind"], item["metadata"]["name"]) for item in without})
        job = named(without, "Job", "trove-database-operator")["spec"]["template"]
        self.assertEqual([container["name"] for container in job["spec"]["initContainers"]], ["initialize-schema"])
        self.assertNotIn("eks.amazonaws.com/role-arn",
                         named(without, "ServiceAccount", "trove-database-operator")["metadata"].get("annotations", {}))

        routes = json.dumps({"version": 1, "routes": [{"id": "provider", "generation": 1}]}, separators=(",", ":"))
        settings = {"routes.json": routes, "INFERENCE_ALLOWANCE_LIMITS": '[{"dailyInput":5,"dailyOutput":1,"id":"deployment-provider"}]',
                    "INFERENCE_CREDENTIAL_SOURCE": "aws-secrets-manager/eu-central-1/inference-provider-key"}
        values = {**SITE_VALUES, "apps_components": json.dumps(["../components/inference-provider"]),
                  "inference_provider_settings": json.dumps(settings),
                  "inference_routes_digest": hashlib.sha256(routes.encode()).hexdigest()}
        apps = render_site(values, deployment_annotations())[2]["apps"]
        self.assertLessEqual(component, {(item["kind"], item["metadata"]["name"]) for item in apps})
        self.assert_operator_verifies_the_database(apps)
        provider, = named(apps, "NetworkPolicy", "allow-server-to-inference-provider-egress")["spec"]["egress"]
        self.assertEqual(provider, {"to": json.loads(values["inference_provider_peers"]), "ports": [{"protocol": "TCP", "port": 443}]})
        narrowed = render_site({**values, "inference_provider_peers": json.dumps([{"ipBlock": {"cidr": "192.0.2.0/24"}}]),
                                "inference_provider_port": "8443"}, deployment_annotations())[2]["apps"]
        self.assertEqual(named(narrowed, "NetworkPolicy", "allow-server-to-inference-provider-egress")["spec"]["egress"],
                         [{"to": [{"ipBlock": {"cidr": "192.0.2.0/24"}}], "ports": [{"protocol": "TCP", "port": 8443}]}])
        for placeholder in PLACEHOLDERS:
            with self.subTest(placeholder=placeholder):
                self.assertNotIn(placeholder, json.dumps(apps))
        self.assertEqual(named(apps, "ConfigMap", "trove-inference-provider")["data"], settings)
        self.assertEqual(named(apps, "ExternalSecret", "trove-inference-keyring")["spec"]["data"][0]["remoteRef"]["key"],
                         "inference-keyring")
        account = named(apps, "ServiceAccount", "trove-database-operator")["metadata"]["annotations"]
        self.assertEqual(account["eks.amazonaws.com/role-arn"], values["database_operator_role_arn"])

        # The provisioning step runs after schema initialization and before the grants, and alone receives the
        # operator's workload credentials.
        job = named(apps, "Job", "trove-database-operator")["spec"]["template"]
        self.assertEqual([container["name"] for container in job["spec"]["initContainers"]],
                         ["initialize-schema", "provision-inference"])
        self.assertEqual([container["name"] for container in job["spec"]["containers"]], ["grant-runtime", "grant-cleanup"])
        self.assertEqual(job["metadata"]["annotations"]["eks.amazonaws.com/skip-containers"],
                         "initialize-schema,grant-runtime,grant-cleanup")
        provision = job["spec"]["initContainers"][1]
        self.assertEqual(provision["image"], f"ghcr.io/schmiedmayerlab/trove-server@sha256:{'a' * 64}")
        self.assertEqual(provision["command"], ["./TroveServer", "provision-inference"])
        self.assertEqual(secrets(provision), {"trove-postgres-credentials"})
        environment = {entry["name"]: entry.get("value", entry.get("valueFrom")) for entry in provision["env"]}
        self.assertEqual(environment["INFERENCE_CREDENTIAL_SOURCE"],
                         {"configMapKeyRef": {"name": "trove-inference-provider", "key": "INFERENCE_CREDENTIAL_SOURCE"}})
        self.assertEqual(environment["INITIAL_TEAMS"],
                         {"configMapKeyRef": {"name": "trove-server-config", "key": "INITIAL_TEAMS", "optional": True}})
        volumes = {volume["name"]: volume for volume in job["spec"]["volumes"]}
        self.assertEqual(volumes["inference-keyring"]["secret"]["defaultMode"], 0o440)
        self.assertEqual(job["spec"]["securityContext"]["fsGroup"], 999)

        # The server reads the route file and the keyring, and the pods follow the route file.
        pod = named(apps, "Deployment", "trove-server")["spec"]["template"]
        server = pod["spec"]["containers"][0]
        self.assertEqual({entry["name"]: entry.get("value") for entry in server["env"] if entry["name"].startswith("INFERENCE_")},
                         {"INFERENCE_CONFIGURATION_FILE": "/run/trove/inference/routes.json",
                          "INFERENCE_KEYS_FILE": "/run/secrets/inference-keyring/keyring.json"})
        self.assertNotIn("trove-postgres-credentials", secrets(server))
        self.assertEqual(pod["metadata"]["annotations"]["troveplatform.org/inference-routes-digest"], values["inference_routes_digest"])
        peers = {name: [rule["to"] for rule in named(apps, "NetworkPolicy", name)["spec"]["egress"]] for name in (
            "allow-server-to-credential-vault", "allow-database-operator-to-credential-vault")}
        self.assertEqual(peers["allow-server-to-credential-vault"], [json.loads(values["secrets_manager_peers"])])
        self.assertEqual(peers["allow-database-operator-to-credential-vault"],
                         [json.loads(values["storage_endpoint_peers"]), json.loads(values["secrets_manager_peers"])])
        # Everything the operator Job uses exists before the hook runs.
        job_wave = int(named(apps, "Job", "trove-database-operator")["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"])
        for kind, name in sorted(component) + [("ServiceAccount", "trove-database-operator")]:
            with self.subTest(kind=kind, name=name):
                wave = int(named(apps, kind, name)["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"])
                self.assertLess(wave, job_wave)

    def test_aws_directory_renders_only_with_its_site_values(self):
        component = {("ExternalSecret", "trove-directory-credentials"), ("NetworkPolicy", "allow-server-to-directory-egress")}
        without = render_site(SITE_VALUES, deployment_annotations())[2]
        self.assertFalse(component & {(item["kind"], item["metadata"]["name"]) for item in without["infrastructure"]})
        self.assertFalse([key for key in named(without["apps"], "ConfigMap", "trove-server-config")["data"] if key.startswith("DIRECTORY_")])
        # The server mounts the password whenever the secret exists, and the secret stays optional.
        pod = named(without["apps"], "Deployment", "trove-server")["spec"]["template"]["spec"]
        volume, = [volume for volume in pod["volumes"] if volume["name"] == "directory-credentials"]
        self.assertEqual(volume["secret"], {"secretName": "trove-directory-credentials", "optional": True, "defaultMode": 0o440,
                                            "items": [{"key": "password", "path": "password"}]})
        self.assertIn({"name": "directory-credentials", "mountPath": "/run/secrets/directory", "readOnly": True},
                      pod["containers"][0]["volumeMounts"])

        with_directory = render_site(DIRECTORY_SITE_VALUES, deployment_annotations())[2]
        infrastructure, apps = with_directory["infrastructure"], with_directory["apps"]
        secret = named(infrastructure, "ExternalSecret", "trove-directory-credentials")["spec"]
        self.assertEqual(secret["secretStoreRef"], {"name": "secret-store", "kind": "ClusterSecretStore"})
        self.assertEqual(secret["target"]["name"], volume["secret"]["secretName"])
        self.assertEqual([(entry["secretKey"], entry["remoteRef"]["key"], entry["remoteRef"]["property"]) for entry in secret["data"]],
                         [("password", "directory-credentials", "password")])
        self.assertIn('"directory-credentials",', (ROOT / "terraform/aws/secrets.tf").read_text())
        egress = named(infrastructure, "NetworkPolicy", "allow-server-to-directory-egress")["spec"]
        self.assertEqual(egress["podSelector"], {"matchLabels": {"app": "trove-server"}})
        self.assertEqual(egress["egress"][0]["ports"], [{"protocol": "TCP", "port": 3389}])
        block = egress["egress"][0]["to"][0]["ipBlock"]
        self.assertEqual(block["cidr"], "0.0.0.0/0")
        for private in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"):
            self.assertIn(private, block["except"])
        config = named(apps, "ConfigMap", "trove-server-config")["data"]
        self.assertEqual({key: value for key, value in config.items() if key.startswith("DIRECTORY_")}, DIRECTORY_SETTINGS)
        # Only the component, the server's settings and its pod template change.
        changed = {"infrastructure": set(), "apps": {("ConfigMap", "trove-server-config"), ("Deployment", "trove-server")}}
        for name in ("infrastructure", "apps"):
            before = {(item["kind"], item["metadata"]["name"]): item for item in without[name]}
            after = {(item["kind"], item["metadata"]["name"]): item for item in with_directory[name]}
            self.assertEqual(set(after) - set(before), component if name == "infrastructure" else set())
            self.assertEqual(set(before) - set(after), set())
            self.assertEqual({key for key in before if before[key] != after[key]}, changed[name])
        before = named(without["apps"], "Deployment", "trove-server")["spec"]["template"]["metadata"]["annotations"]
        after = named(apps, "Deployment", "trove-server")["spec"]["template"]["metadata"]["annotations"]
        self.assertEqual({key for key in after if before.get(key) != after[key]}, {"troveplatform.org/directory-digest"})
        self.assertEqual(after["troveplatform.org/directory-digest"], DIRECTORY_SITE_VALUES["directory_settings_digest"])

    def test_aws_identity_provider_renders_only_with_its_site_values(self):
        component = {("ConfigMap", "keycloak-identity-provider"), ("ExternalSecret", "keycloak-identity-provider-secret"),
                     ("NetworkPolicy", "allow-keycloak-to-identity-provider-egress")}
        without = render_site(SITE_VALUES, deployment_annotations())[2]
        participant, realm, environment = realm_import(without["infrastructure"])
        names = {(item["kind"], item["metadata"]["name"]) for item in without["infrastructure"]}
        self.assertFalse(component & names)
        keycloak = named(without["infrastructure"], "Deployment", "keycloak")["spec"]["template"]["spec"]
        self.assertNotIn("KC_VAULT", {entry["name"] for entry in keycloak["containers"][0]["env"]})
        # Local accounts keep the platform administrator role, which an operator assigns in the Keycloak console.
        server = named(without["apps"], "ConfigMap", "trove-server-config")["data"]
        self.assertIn(server["KEYCLOAK_PLATFORM_ADMIN_ROLE"], {role["name"] for role in realm["roles"]["realm"]})
        # Without an identity provider the researcher realm keeps local accounts and the built-in sign-in.
        for key in ("identityProviders", "identityProviderMappers", "authenticationFlows", "authenticatorConfig"):
            self.assertEqual(realm[key], [])
        self.assertEqual(realm["browserFlow"], "browser")
        # Local accounts can be required to update their password.
        update_password, = [action for action in realm["requiredActions"] if action["alias"] == "UPDATE_PASSWORD"]
        self.assertIs(update_password["enabled"], True)
        # No session links an account to an identity of the provider, with or without one configured.
        linking = {"alias": "idp_link", "name": "Linking Identity Provider", "providerId": "idp_link", "enabled": False,
                   "defaultAction": False}
        self.assertIn(linking, realm["requiredActions"])
        # Groups that an operator creates outside the import stay.
        job = named(without["infrastructure"], "Job", "keycloak-config-cli")["spec"]["template"]["spec"]["containers"][0]
        self.assertIn({"name": "IMPORT_MANAGED_GROUP", "value": "no-delete"}, job["env"])

        with_provider = render_site(IDENTITY_PROVIDER_SITE_VALUES, deployment_annotations())[2]
        infrastructure, apps = with_provider["infrastructure"], with_provider["apps"]
        for placeholder in PLACEHOLDERS:
            self.assertNotIn(placeholder, json.dumps(with_provider))
        self.assertEqual(named(infrastructure, "ConfigMap", "keycloak-identity-provider")["data"], IDENTITY_PROVIDER_SETTINGS)
        secret = named(infrastructure, "ExternalSecret", "keycloak-identity-provider-secret")["spec"]
        self.assertEqual(secret["secretStoreRef"], {"name": "secret-store", "kind": "ClusterSecretStore"})
        self.assertEqual([(entry["secretKey"], entry["remoteRef"]["key"], entry["remoteRef"]["property"]) for entry in secret["data"]],
                         [("clientSecret", "identity-provider-credentials", "clientSecret")])
        self.assertIn('"identity-provider-credentials",', (ROOT / "terraform/aws/secrets.tf").read_text())
        egress = named(infrastructure, "NetworkPolicy", "allow-keycloak-to-identity-provider-egress")["spec"]
        self.assertEqual(egress["podSelector"], {"matchLabels": {"app": "keycloak"}})
        self.assertEqual(egress["egress"][0]["ports"], [{"protocol": "TCP", "port": 443}])
        block = egress["egress"][0]["to"][0]["ipBlock"]
        self.assertEqual(block["cidr"], "0.0.0.0/0")
        for private in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"):
            self.assertIn(private, block["except"])
        # Everything else is unchanged, also in content: the provider changes only Keycloak, its import and the
        # server's invitation settings, which also change the server's pod template.
        changed = {"infrastructure": {("Job", "keycloak-config-cli"), ("Deployment", "keycloak")},
                   "apps": {("ConfigMap", "trove-server-config"), ("Deployment", "trove-server")}}
        for name in ("infrastructure", "apps"):
            before = {(item["kind"], item["metadata"]["name"]): item for item in without[name]}
            after = {(item["kind"], item["metadata"]["name"]): item for item in with_provider[name]}
            self.assertEqual(set(after) - set(before), component if name == "infrastructure" else set())
            self.assertEqual(set(before) - set(after), set())
            self.assertEqual({key for key in before if before[key] != after[key]}, changed[name])
        before = named(without["apps"], "ConfigMap", "trove-server-config")["data"]
        after = named(apps, "ConfigMap", "trove-server-config")["data"]
        self.assertEqual({key for key in after if before.get(key) != after[key]}, {"KEYCLOAK_IDENTITY_CLAIM", "TEAM_INVITATION_DOMAINS"})
        before = named(without["apps"], "Deployment", "trove-server")["spec"]["template"]["metadata"]["annotations"]
        after = named(apps, "Deployment", "trove-server")["spec"]["template"]["metadata"]["annotations"]
        self.assertEqual({key for key in after if before.get(key) != after[key]},
                         {"troveplatform.org/identity-claim", "troveplatform.org/team-invitation-domains"})

        provider_participant, realm, environment = realm_import(infrastructure)
        # The participant realm is the same with and without the provider.
        self.assertEqual(provider_participant, participant)
        # The client secret reaches Keycloak only through its vault, never through the import.
        self.assertFalse([value for value in environment.values() if value.startswith("secret keycloak-identity-provider")])
        provider, = realm["identityProviders"]
        key = re.fullmatch(r"\$\{vault\.([a-z-]+)\}", provider["config"]["clientSecret"]).group(1)
        keycloak = named(infrastructure, "Deployment", "keycloak")["spec"]["template"]["spec"]
        container, = keycloak["containers"]
        variables = {entry["name"]: entry.get("value") for entry in container["env"]}
        self.assertEqual(variables["KC_VAULT"], "file")
        mount = next(mount for mount in container["volumeMounts"] if mount["mountPath"] == variables["KC_VAULT_DIR"])
        volume = next(volume for volume in keycloak["volumes"] if volume["name"] == mount["name"])["secret"]
        self.assertEqual(volume["secretName"], "keycloak-identity-provider-secret")
        self.assertTrue(volume["optional"])
        # Keycloak's file vault names the file <realm>_<key>; neither may hold an underscore.
        self.assertEqual(volume["items"], [{"key": "clientSecret", "path": f"{realm['realm']}_{key}"}])
        self.assertEqual(realm["realm"], "trove-researchers")
        self.assertNotIn("_", realm["realm"] + key)
        # The researcher realm's only sign-in is the provider; an existing session continues.
        flows = {flow["alias"]: flow for flow in realm["authenticationFlows"]}
        self.assertEqual([step["authenticator"] for step in flows[realm["browserFlow"]]["authenticationExecutions"]],
                         ["auth-cookie", "identity-provider-redirector"])
        config, = realm["authenticatorConfig"]
        self.assertEqual(config["config"]["defaultProvider"], provider["alias"])
        first_sign_in = flows[provider["firstBrokerLoginFlowAlias"]]
        self.assertEqual([step["authenticator"] for step in first_sign_in["authenticationExecutions"]], ["idp-create-user-if-unique"])
        self.assertFalse(realm["registrationAllowed"])
        self.assertFalse(realm["resetPasswordAllowed"])
        # Accounts of the provider have no password, and no required action lets them set one.
        update_password, = [action for action in realm["requiredActions"] if action["alias"] == "UPDATE_PASSWORD"]
        self.assertIs(update_password["enabled"], False)
        self.assertIn(linking, realm["requiredActions"])
        roles = {role["name"] for role in realm["roles"]["realm"]}
        # One mapper sets the username to the identity claim, the other grants the platform administrator role; the
        # provider grants no researcher role and no group.
        username, mapper = realm["identityProviderMappers"]
        self.assertEqual((mapper["identityProviderMapper"], mapper["config"]["role"], mapper["config"]["syncMode"]),
                         ("oidc-advanced-role-idp-mapper", "trove-platform-admin", "FORCE"))
        self.assertIn(mapper["config"]["role"], roles)
        self.assertEqual([user["username"] for user in realm["users"]], ["service-account-trove-server"])
        # The server's platform administrator role is the one that the mapper grants.
        server = named(apps, "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(server["KEYCLOAK_PLATFORM_ADMIN_ROLE"], mapper["config"]["role"])
        # The Keycloak username is the identity claim that the administrators mapper reads, without a fallback.
        # Keycloak takes email verification from the provider and sends no verification mail.
        claim, = json.loads(mapper["config"]["claims"])
        self.assertEqual((username["identityProviderMapper"], username["config"]),
                         ("oidc-username-idp-mapper", {"syncMode": "FORCE", "target": "LOCAL", "template": f"${{CLAIM.{claim['key']}}}"}))
        # The server reads the username from the claim that researcher tokens carry it in.
        identity = next(scope for scope in realm["clientScopes"] if scope["name"] == "trove-identity")
        self.assertIn({"user.attribute": "username", "claim.name": server["KEYCLOAK_IDENTITY_CLAIM"]},
                      [{key: item["config"].get(key) for key in ("user.attribute", "claim.name")} for item in identity["protocolMappers"]])
        self.assertEqual(server["TEAM_INVITATION_DOMAINS"], "example.edu")
        self.assertIs(provider["trustEmail"], True)
        self.assertIs(realm["verifyEmail"], False)

    def test_aws_server_pods_are_replaced_when_its_team_settings_change(self):
        # The server reads trove-server-config through envFrom at start. Its pod template carries the invitation
        # settings and the initial teams as annotations, so a changed setting rolls the Deployment.
        def server(values):
            apps = render_site(values, deployment_annotations())[2]["apps"]
            return named(apps, "ConfigMap", "trove-server-config")["data"], named(apps, "Deployment", "trove-server")
        listed = {**SITE_VALUES, "team_invitation_domains": json.dumps("example.edu,med.example.edu")}
        # As terraform/aws-cluster encodes the module's JSON once more for the YAML of the patch.
        teams = [{"administrators": ["jane@example.edu"], "name": "R&D \"Lab\""}]
        encoded = json.dumps(teams, separators=(",", ":"))
        initial = {**SITE_VALUES, "initial_teams": json.dumps(encoded),
                   "initial_teams_digest": hashlib.sha256(encoded.encode()).hexdigest()}
        rendered = {name: server(values) for name, values in (("unset", SITE_VALUES), ("domains", listed),
                                                                ("provider", IDENTITY_PROVIDER_SITE_VALUES), ("teams", initial))}
        self.assertEqual(json.loads(rendered["teams"][0]["INITIAL_TEAMS"]), teams)
        self.assertEqual(rendered["unset"][0]["INITIAL_TEAMS"], "")
        for name, (config, deployment) in rendered.items():
            with self.subTest(site=name):
                template = deployment["spec"]["template"]
                self.assertIn({"configMapRef": {"name": "trove-server-config"}}, template["spec"]["containers"][0]["envFrom"])
                annotations = template["metadata"]["annotations"]
                self.assertEqual((annotations["troveplatform.org/identity-claim"],
                                  annotations["troveplatform.org/team-invitation-domains"],
                                  annotations["troveplatform.org/initial-teams-digest"]),
                                 (config["KEYCLOAK_IDENTITY_CLAIM"], config["TEAM_INVITATION_DOMAINS"],
                                  hashlib.sha256(config["INITIAL_TEAMS"].encode()).hexdigest()))
        templates = {name: json.dumps(deployment["spec"]["template"], sort_keys=True) for name, (_, deployment) in rendered.items()}
        self.assertEqual(len(set(templates.values())), len(templates))

    def test_gke_overlay_takes_the_identity_provider_as_the_readme_describes(self):
        # README.md, Identity Provider: add the component to infrastructure/prod and patch its ConfigMap with the
        # module's settings; terraform/gke creates the secret.
        with tempfile.TemporaryDirectory() as directory:
            tree = copy_tree(directory)
            overlay = tree / "infrastructure/prod/kustomization.yaml"
            kustomization = yaml.safe_load(overlay.read_text())
            kustomization["components"] = [*kustomization.get("components", []), "../components/identity-provider"]
            patch = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "keycloak-identity-provider", "namespace": "trove"},
                     "data": IDENTITY_PROVIDER_SETTINGS}
            kustomization["patches"] = [*kustomization.get("patches", []), {"patch": yaml.safe_dump(patch)}]
            overlay.write_text(yaml.safe_dump(kustomization))
            documents = render(tree / "infrastructure/prod")
        _, realm, _ = realm_import(documents)
        provider, = realm["identityProviders"]
        self.assertEqual(provider["alias"], "institution")
        self.assertEqual(realm["browserFlow"], IDENTITY_PROVIDER_SETTINGS["RESEARCHER_SIGN_IN_FLOW"])
        secret = named(documents, "ExternalSecret", "keycloak-identity-provider-secret")["spec"]
        self.assertEqual([entry["remoteRef"]["key"] for entry in secret["data"]], ["identity-provider-credentials"])
        self.assertIn('"identity-provider-credentials",', (ROOT / "terraform/gke/secrets.tf").read_text())
        self.assertNotIn("REPLACE_", json.dumps(documents))

    def test_identity_provider_settings_match_the_realm_and_the_cluster_configuration(self):
        realm = (ROOT / "infrastructure/base/keycloak/realm/researcher-realm.json").read_text()
        participant = (ROOT / "infrastructure/base/keycloak/realm/participant-realm.json").read_text()
        component = ROOT / "infrastructure/components/identity-provider"
        settings = yaml.safe_load((component / "settings.yaml").read_text())["data"]
        configuration = (ROOT / "terraform/modules/identity-provider/main.tf").read_text()
        rendered = set(re.findall(r"^    ([A-Z_]+) += ", configuration, re.MULTILINE))
        read = set(re.findall(r"\$\(env:([A-Z_]+)", realm)) - {"WEB_URL", "SERVER_CLIENT_SECRET"}
        self.assertEqual(set(settings), rendered)
        self.assertEqual(set(IDENTITY_PROVIDER_SETTINGS), rendered)
        self.assertEqual(read, rendered)
        # The participant realm reads no setting.
        self.assertNotIn("$(env:", participant)
        # A remaining placeholder is no list, flow or boolean, so the import fails.
        self.assertTrue(all(value.startswith("REPLACE_") for value in settings.values()))
        role = re.search(r'platform_admin_role += "([a-z-]+)"', configuration).group(1)
        self.assertIn(role, {item["name"] for item in substituted(realm, {"WEB_URL": "https://example.org",
                                                                         "SERVER_CLIENT_SECRET": "x"})["roles"]["realm"]})

    def test_aws_project_admits_only_this_repository_and_the_platform_namespaces(self):
        project = yaml.safe_load((ROOT / "argocd-apps/aws/project.yaml").read_text())["spec"]
        root = yaml.safe_load((ROOT / "argocd-apps/aws/root-app.yaml").read_text())["spec"]
        applications = applications_of(self.rendered["argocd-apps", "aws"])
        sources = {source["repoURL"] for application in applications + [{"spec": root}]
                   for source in application["spec"].get("sources", [application["spec"].get("source")])}
        self.assertEqual(set(project["sourceRepos"]), sources)
        self.assertEqual([url for url in sources if urllib.parse.urlsplit(url).hostname == "github.com"],
                         ["https://github.com/SchmiedmayerLab/Trove.git"])
        destinations = {(item["server"], item["namespace"]) for item in project["destinations"]}
        used = {(application["spec"]["destination"]["server"], application["spec"]["destination"]["namespace"])
                for application in applications + [{"spec": root}]}
        # cert-manager keeps its leader election lease in kube-system.
        self.assertEqual(destinations, used | {("https://kubernetes.default.svc", "kube-system")})
        for layer in ("infrastructure", "apps"):
            for document in self.rendered[layer, "aws"]:
                namespace = document["metadata"].get("namespace")
                if namespace:
                    self.assertIn(("https://kubernetes.default.svc", namespace), destinations)
        self.assertNotIn({"group": "*", "kind": "*"}, project["clusterResourceWhitelist"])
        # The root empties the default project that Argo CD creates with everything allowed.
        default = named(self.rendered["argocd-apps", "aws"], "AppProject", "default")
        self.assertEqual(default["metadata"]["namespace"], "argocd")
        self.assertEqual(default["spec"], {"sourceRepos": [], "destinations": [], "clusterResourceWhitelist": []})
        self.assertEqual([item["kind"] for item in self.rendered["argocd-apps", "aws"] if item["kind"] != "Application"],
                         ["AppProject"])

    @unittest.skipUnless(os.environ.get("TROVE_TEST_CHART_RENDERS"),
                         "set TROVE_TEST_CHART_RENDERS to the output of tools/render_charts.py argocd-apps/aws")
    def test_aws_project_admits_every_chart_resource(self):
        project = yaml.safe_load((ROOT / "argocd-apps/aws/project.yaml").read_text())["spec"]
        allowed = {(item["group"], item["kind"]) for item in project["clusterResourceWhitelist"]}
        destinations = {item["namespace"] for item in project["destinations"]}
        renders = Path(os.environ["TROVE_TEST_CHART_RENDERS"])
        documents = {}
        for application in applications_of(self.rendered["argocd-apps", "aws"]):
            if "path" not in application["spec"].get("source", {}):
                path = renders / f"{application['metadata']['name']}.yaml"
                documents[application["spec"]["destination"]["namespace"], path.stem] = [
                    item for item in yaml.safe_load_all(path.read_text()) if item]
        documents["trove", "overlays"] = self.rendered["infrastructure", "aws"] + self.rendered["apps", "aws"]
        # Built-in cluster-scoped kinds, and the Installation, whose CRD the Calico operator creates.
        cluster = {("", "Namespace"), ("rbac.authorization.k8s.io", "ClusterRole"),
                   ("rbac.authorization.k8s.io", "ClusterRoleBinding"), ("storage.k8s.io", "StorageClass"),
                   ("networking.k8s.io", "IngressClass"), ("apiextensions.k8s.io", "CustomResourceDefinition"),
                   ("admissionregistration.k8s.io", "MutatingWebhookConfiguration"),
                   ("admissionregistration.k8s.io", "ValidatingWebhookConfiguration"),
                   ("scheduling.k8s.io", "PriorityClass"), ("apiregistration.k8s.io", "APIService"),
                   ("operator.tigera.io", "Installation")}
        for items in documents.values():
            cluster |= {(item["spec"]["group"], item["spec"]["names"]["kind"]) for item in items
                        if item["kind"] == "CustomResourceDefinition" and item["spec"]["scope"] == "Cluster"}
        for (namespace, name), items in documents.items():
            for item in items:
                group = item["apiVersion"].rpartition("/")[0]
                with self.subTest(application=name, kind=item["kind"], name=item["metadata"]["name"]):
                    if (group, item["kind"]) in cluster:
                        self.assertIn((group, item["kind"]), allowed)
                    else:
                        self.assertIn(item["metadata"].get("namespace", namespace), destinations)

    @unittest.skipUnless(os.environ.get("TROVE_TEST_CHART_RENDERS"),
                         "set TROVE_TEST_CHART_RENDERS to the output of tools/render_charts.py argocd-apps/aws")
    def test_aws_argocd_bounds_each_sync_and_calico_runs_by_digest(self):
        documents = [item for item in yaml.safe_load_all(
            (Path(os.environ["TROVE_TEST_CHART_RENDERS"]) / "argocd.yaml").read_text()) if item]
        # Every sync ends, children included, but leaves a first deployment hours for the certificate.
        parameters = named(documents, "ConfigMap", "argocd-cmd-params-cm")["data"]
        self.assertGreaterEqual(int(parameters["controller.sync.timeout.seconds"]), 4 * 3600)
        operator = [item for item in yaml.safe_load_all(
            (Path(os.environ["TROVE_TEST_CHART_RENDERS"]) / "calico.yaml").read_text()) if item]
        container, = named(operator, "Deployment", "tigera-operator")["spec"]["template"]["spec"]["containers"]
        self.assertRegex(container["image"], r"^quay\.io/tigera/operator:v\d+\.\d+\.\d+@sha256:[0-9a-f]{64}$")
        # The operator receives the API group of the policy for the Kubernetes API.
        policy = named(self.rendered["infrastructure", "aws"], "NetworkPolicy", "allow-kubernetes-api-egress")
        self.assertEqual([entry for entry in container["env"] if entry["name"] == "CALICO_API_GROUP"],
                         [{"name": "CALICO_API_GROUP", "value": policy["apiVersion"]}])

    @unittest.skipUnless(os.environ.get("TROVE_TEST_CHART_RENDERS"),
                         "set TROVE_TEST_CHART_RENDERS to the output of tools/render_charts.py argocd-apps/aws")
    def test_the_controller_pause_stops_no_webhook_that_infrastructure_needs(self):
        # Argo CD compares and applies infrastructure while the controllers are stopped. Without the server of a webhook with
        # the policy Fail, the API server refuses the kinds that the webhook covers.
        groups = {item["apiVersion"].rpartition("/")[0] for item in self.rendered["infrastructure", "aws"]}
        for chart, namespace in (("cert-manager", "cert-manager"), ("external-secrets-operator", "external-secrets")):
            controllers, kept, _ = bootstrap_aws_certificate.LEGACY_OPERATORS[namespace]
            documents = [item for item in yaml.safe_load_all(
                (Path(os.environ["TROVE_TEST_CHART_RENDERS"]) / f"{chart}.yaml").read_text()) if item]
            deployments = [item for item in documents if item["kind"] == "Deployment"]
            self.assertEqual({item["metadata"]["name"] for item in deployments}, {*controllers, kept})
            serving = set()
            for webhook in [webhook for item in documents if item["kind"].endswith("WebhookConfiguration") for webhook in item["webhooks"]]:
                if webhook.get("failurePolicy") == "Ignore" or not any(
                        group in groups or group == "*" for rule in webhook["rules"] for group in rule["apiGroups"]):
                    continue
                selector = named(documents, "Service", webhook["clientConfig"]["service"]["name"])["spec"]["selector"]
                servers = {item["metadata"]["name"] for item in deployments
                           if selects({"matchLabels": selector}, item["spec"]["template"]["metadata"]["labels"])}
                self.assertTrue(servers, webhook["name"])
                serving |= servers
            self.assertEqual(serving, {kept}, chart)

    def test_source_keyring_is_restricted_to_serving_and_never_seeded_in_production(self):
        for environment in ("dev", "prod"):
            with self.subTest(environment=environment):
                documents = self.rendered["apps", environment]
                pod = named(documents, "Deployment", "trove-server")["spec"]["template"]["spec"]
                self.assertEqual(pod["securityContext"]["fsGroup"], 999)
                volume = next(item for item in pod["volumes"] if item["name"] == "source-identity-keyring")
                self.assertEqual(volume["secret"], {
                    "secretName": "trove-source-identity-keyring", "defaultMode": 0o440,
                    "items": [{"key": "keyring.secret", "path": "keyring.secret"}],
                })
                server = pod["containers"][0]
                mount = next(item for item in server["volumeMounts"] if item["name"] == volume["name"])
                self.assertEqual(mount, {"name": volume["name"], "mountPath": "/run/secrets/source-identity", "readOnly": True})
                config = named(documents, "ConfigMap", "trove-server-config")["data"]
                self.assertEqual(config["SOURCE_IDENTITY_KEYRING_FILE"], mount["mountPath"] + "/keyring.secret")
                for kind, name in (("Job", "trove-database-operator"), ("Deployment", "trove-web")):
                    self.assertNotIn("source-identity-keyring", json.dumps(named(documents, kind, name)))
                external = named(self.rendered["infrastructure", environment], "ExternalSecret", "trove-source-identity-keyring")
                self.assertEqual(external["spec"]["data"], [{"secretKey": "keyring.secret", "remoteRef": {
                    "key": "source-identity-keyring", "conversionStrategy": "Default",
                    "decodingStrategy": "None", "metadataPolicy": "None",
                }}])
        production = json.dumps(self.rendered["infrastructure", "prod"])
        self.assertNotIn("keyBase64", production)
        self.assertNotIn("vault-source-identity-keyring-setup", production)

    def test_compose_initializes_keys_explicitly_and_serving_reuses_them_read_only(self):
        compose = yaml.safe_load((ROOT / "docker/docker-compose.yml").read_text())
        initializer = compose["services"]["source-keyring-init"]
        server = compose["services"]["server"]
        path = "/var/lib/trove/source-identity"
        self.assertIn("source_identity_keys", compose["volumes"])
        self.assertEqual(initializer["profiles"], ["tools"])
        self.assertEqual(initializer["image"], server["image"])
        self.assertEqual(initializer["command"], ["create-source-keyring", "--output", path + "/keyring.secret"])
        self.assertNotIn("environment", initializer)
        self.assertNotIn("depends_on", initializer)
        self.assertNotIn("source-keyring-init", server["depends_on"])
        self.assertEqual(initializer["volumes"], ["source_identity_keys:" + path])
        self.assertIn("source_identity_keys:" + path + ":ro", server["volumes"])
        self.assertEqual(server["environment"]["SOURCE_IDENTITY_KEYRING_FILE"], path + "/keyring.secret")
        for name in ("web", "server-migrate", "server-grants"):
            self.assertNotIn("source_identity_keys", json.dumps(compose["services"][name]))

    def test_serving_never_receives_operator_credentials_or_initializes_schema(self):
        for environment in ("dev", "prod"):
            with self.subTest(environment=environment):
                deployment = named(self.rendered["apps", environment], "Deployment", "trove-server")
                pod = deployment["spec"]["template"]["spec"]
                # The development overlay seeds the fixture memberships with the runtime credentials before serving.
                for init in pod.get("initContainers", []):
                    self.assertEqual(environment, "dev")
                    self.assertEqual(init["name"], "seed-team-memberships")
                    self.assertEqual(init["command"], ["/bin/sh", "-c"])
                    self.assertEqual([part.split()[1] for part in init["args"][0].split("&&")], ["seed-team-membership"] * 2)
                    self.assertIn(RUNTIME, secrets(init))
                self.assertNotIn(OWNER, json.dumps(pod))
                server = pod["containers"][0]
                self.assertIn(RUNTIME, secrets(server))
                self.assertFalse(named(self.rendered["apps", environment], "ServiceAccount", "trove-server")
                                 ["automountServiceAccountToken"])

    def test_one_bounded_job_runs_schema_before_grants_with_separate_credentials(self):
        for environment in ("dev", "prod"):
            with self.subTest(environment=environment):
                job = named(self.rendered["apps", environment], "Job", "trove-database-operator")
                self.assertEqual(job["spec"]["backoffLimit"], 1)
                self.assertEqual(job["spec"]["activeDeadlineSeconds"], 300)
                pod = job["spec"]["template"]["spec"]
                self.assertEqual(pod["restartPolicy"], "Never")
                self.assertFalse(pod["automountServiceAccountToken"])
                self.assertEqual(pod["serviceAccountName"], "trove-database-operator")
                self.assertTrue(pod["securityContext"]["runAsNonRoot"])
                self.assertEqual(len(pod["initContainers"]), 1)
                self.assertEqual([container["name"] for container in pod["containers"]], ["grant-runtime", "grant-cleanup"])
                initialize, grant, cleanup = pod["initContainers"][0], *pod["containers"]
                self.assertEqual(initialize["command"], ["./TroveServer", "migrate", "--yes"])
                self.assertEqual(grant["command"], ["bash", "/operator/grant-runtime.sh"])
                self.assertEqual(secrets(initialize), {OWNER})
                self.assertEqual(secrets(grant), {OWNER, RUNTIME})
                # The cleanup login uses the same grant script in its restricted mode. It reads only the serving
                # login's name, which the script refuses as the cleanup login.
                self.assertEqual({key: value for key, value in cleanup.items() if key != "env"},
                                 {key: value for key, value in grant.items() if key not in ("env", "name")} | {"name": "grant-cleanup"})
                environment_of = {entry["name"]: entry.get("value", entry.get("valueFrom")) for entry in cleanup["env"]}
                grant_environment = {entry["name"]: entry.get("value", entry.get("valueFrom")) for entry in grant["env"]}
                self.assertEqual(environment_of["DATABASE_RUNTIME_CLEANUP"], "true")
                self.assertNotIn("DATABASE_RUNTIME_CLEANUP", grant_environment)
                for variable, key in (("DATABASE_USERNAME", "username"), ("DATABASE_PASSWORD", "password")):
                    self.assertEqual(environment_of[variable], {"secretKeyRef": {"name": CLEANUP, "key": key}})
                self.assertEqual(environment_of["SERVING_DATABASE_USERNAME"], {"secretKeyRef": {"name": RUNTIME, "key": "username"}})
                self.assertEqual({name: value for name, value in environment_of.items() if not name.startswith(("DATABASE_", "SERVING_"))},
                                 {name: value for name, value in grant_environment.items() if not name.startswith("DATABASE_")})
                server = named(self.rendered["apps", environment], "Deployment", "trove-server")
                self.assertEqual(initialize["image"], server["spec"]["template"]["spec"]["containers"][0]["image"])
                for container in (initialize, grant, cleanup):
                    self.assertFalse(container["securityContext"]["allowPrivilegeEscalation"])
                    self.assertEqual(container["securityContext"]["capabilities"]["drop"], ["ALL"])

    def test_artifact_cleanup_runs_hourly_from_the_server_image_with_only_the_cleanup_login(self):
        for site in ("dev", "prod", "gke", "aws"):
            with self.subTest(site=site):
                apps = render(ROOT / "apps/gke") if site == "gke" else self.rendered["apps", site]
                cron = named(apps, "CronJob", "trove-artifact-cleanup")
                spec = cron["spec"]
                self.assertEqual((spec["schedule"], spec["timeZone"], spec["concurrencyPolicy"]),
                                 ("30 * * * *", "Etc/UTC", "Forbid"))
                wave = "argocd.argoproj.io/sync-wave"
                operator = named(apps, "Job", "trove-database-operator")
                self.assertGreater(int(cron["metadata"]["annotations"][wave]), int(operator["metadata"]["annotations"][wave]))
                job = spec["jobTemplate"]["spec"]
                self.assertEqual((job["backoffLimit"], job["activeDeadlineSeconds"]), (0, 1800))
                template = job["template"]
                self.assertEqual(template["metadata"]["labels"], {"app": "trove-artifact-cleanup"})
                pod = template["spec"]
                self.assertEqual(pod["serviceAccountName"], "trove-artifact-cleanup")
                self.assertFalse(pod["automountServiceAccountToken"])
                self.assertFalse(named(apps, "ServiceAccount", "trove-artifact-cleanup")["automountServiceAccountToken"])
                self.assertEqual(pod["restartPolicy"], "Never")
                self.assertTrue(pod["securityContext"]["runAsNonRoot"])
                container, = pod["containers"]
                self.assertNotIn("initContainers", pod)
                self.assertEqual(container["command"], ["./TroveServer", "cleanup-artifacts"])
                server = named(apps, "Deployment", "trove-server")["spec"]["template"]["spec"]["containers"][0]
                self.assertEqual(container["image"], server["image"])
                self.assertFalse(container["securityContext"]["allowPrivilegeEscalation"])
                self.assertEqual(container["securityContext"]["capabilities"]["drop"], ["ALL"])
                # The database and object storage settings of the serving process, with the cleanup login.
                self.assertEqual(container["envFrom"], [{"configMapRef": {"name": "trove-server-config"}}])
                environment = {entry["name"]: entry.get("value", entry.get("valueFrom")) for entry in container["env"]}
                for variable, key in (("DATABASE_USERNAME", "username"), ("DATABASE_PASSWORD", "password")):
                    self.assertEqual(environment.pop(variable), {"secretKeyRef": {"name": CLEANUP, "key": key}})
                self.assertNotIn(OWNER, json.dumps(pod))
                self.assertNotIn(RUNTIME, json.dumps(pod))
                expected = {}
                if site != "dev":
                    expected["TLS_CA_FILE"] = "/run/secrets/database/ca.crt"
                    self.assertEqual(container["volumeMounts"], [
                        {"name": "database-ca", "mountPath": "/run/secrets/database", "readOnly": True}])
                    self.assertEqual(pod["volumes"], [{"name": "database-ca", "secret": {
                        "secretName": "trove-db-ca", "items": [{"key": "ca.crt", "path": "ca.crt"}]}}])
                else:
                    self.assertNotIn("volumes", pod)
                if site == "gke":
                    expected |= {variable: {"secretKeyRef": {"name": "trove-artifact-storage", "key": key}}
                                 for variable, key in (("S3_ACCESS_KEY", "access-key"), ("S3_SECRET_KEY", "secret-key"))}
                self.assertEqual(environment, expected)
                account = named(apps, "ServiceAccount", "trove-artifact-cleanup")["metadata"].get("annotations", {})
                if site == "aws":
                    server_account = named(apps, "ServiceAccount", "trove-server")["metadata"]["annotations"]
                    self.assertEqual(account, {"eks.amazonaws.com/role-arn": "arn:aws:iam::000000000000:role/trove-artifact-cleanup",
                                               "eks.amazonaws.com/sts-regional-endpoints": "true"})
                    self.assertNotEqual(account["eks.amazonaws.com/role-arn"], server_account["eks.amazonaws.com/role-arn"])
                else:
                    self.assertEqual(account, {})

    def test_artifact_cleanup_reaches_only_the_database_object_storage_and_dns(self):
        cleanup = {"app": "trove-artifact-cleanup"}
        expected = {
            "prod": {"allow-dns-egress", "allow-server-to-db-egress"},
            "aws": {"allow-dns-egress", "allow-server-to-db-egress", "allow-server-to-aws-storage"},
            "dev": {"allow-dns-egress", "allow-server-to-db-egress", "allow-server-to-dev-services-egress"},
        }
        for environment, names in expected.items():
            with self.subTest(environment=environment):
                # The Calico policy for the Kubernetes API has its own test.
                policies = [document for document in self.rendered["infrastructure", environment]
                            if document["kind"] == "NetworkPolicy" and document["apiVersion"] == "networking.k8s.io/v1"]
                egress = {policy["metadata"]["name"]: policy["spec"] for policy in policies
                          if "Egress" in policy["spec"]["policyTypes"] and selects(policy["spec"]["podSelector"], cleanup)}
                self.assertEqual(set(egress) - {"default-deny-egress"}, names)
                self.assertNotIn("egress", egress["default-deny-egress"])
                self.assertEqual(egress["allow-server-to-db-egress"]["egress"], [
                    {"to": [{"podSelector": {"matchLabels": {"cnpg.io/cluster": "trove-db"}}}],
                     "ports": [{"protocol": "TCP", "port": 5432}]}])
                if environment == "aws":
                    rule, = egress["allow-server-to-aws-storage"]["egress"]
                    self.assertEqual(rule["ports"], [{"protocol": "TCP", "port": 443}])
                    self.assertTrue(all(ip_network(peer["ipBlock"]["cidr"]).prefixlen == 32 for peer in rule["to"]))
                if environment == "dev":
                    self.assertEqual(egress["allow-server-to-dev-services-egress"]["egress"], [
                        {"to": [{"podSelector": {"matchLabels": {"app": "trove-timescale"}}}], "ports": [{"protocol": "TCP", "port": 5432}]},
                        {"to": [{"podSelector": {"matchLabels": {"app": "seaweedfs"}}}], "ports": [{"protocol": "TCP", "port": 8333}]},
                    ])
                # Each database and the development object store admit the cleanup pods.
                targets = [{"cnpg.io/cluster": "trove-db"}] + ([{"app": "trove-timescale"}, {"app": "seaweedfs"}]
                                                               if environment == "dev" else [])
                for target in targets:
                    admitted = any(
                        selects(peer["podSelector"], cleanup)
                        for policy in policies if "Ingress" in policy["spec"]["policyTypes"]
                        and selects(policy["spec"]["podSelector"], target)
                        for rule in policy["spec"].get("ingress", []) for peer in rule.get("from", []) if "podSelector" in peer
                    )
                    self.assertTrue(admitted, target)
                # Nothing that admits the server's other destinations admits the cleanup pods.
                self.assertNotIn("allow-server-to-keycloak-egress", egress)

    def test_grant_script_refuses_the_serving_login_as_cleanup_login(self):
        script = ROOT / "database-operator/grant-runtime.sh"
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / "psql"
            fake.write_text("#!/bin/sh\nexit 42\n")
            fake.chmod(0o755)
            base = {"PATH": f"{directory}{os.pathsep}{os.environ['PATH']}", "PGUSER": "trove", "PGDATABASE": "trove",
                    "PGPASSWORD": "operator-password-synthetic", "DATABASE_USERNAME": "trove_cleanup",
                    "DATABASE_PASSWORD": "cleanup-password-synthetic"}
            for extra, refusal in (
                ({"DATABASE_RUNTIME_CLEANUP": "true", "SERVING_DATABASE_USERNAME": "trove_cleanup"}, "distinct from the serving login"),
                ({"DATABASE_RUNTIME_CLEANUP": "yes"}, "Invalid cleanup login configuration"),
                ({"DATABASE_RUNTIME_CLEANUP": "true"}, "named in SERVING_DATABASE_USERNAME"),
                ({"DATABASE_RUNTIME_CLEANUP": "true", "SERVING_DATABASE_USERNAME": "trove_runtime"}, None),
                ({}, None),
            ):
                with self.subTest(extra=extra):
                    result = subprocess.run(["bash", str(script)], env=base | extra, capture_output=True, text=True, timeout=30)
                    if refusal:
                        self.assertEqual(result.returncode, 1)
                        self.assertIn(refusal, result.stderr)
                    else:
                        # The checks pass and the script reaches the database client.
                        self.assertEqual(result.returncode, 42, result.stderr)

    def test_compose_provisions_the_cleanup_login_and_runs_the_cleanup_every_hour(self):
        services = yaml.safe_load((ROOT / "docker/docker-compose.yml").read_text())["services"]
        grants, cleanup_grants, cleanup = services["server-grants"], services["server-cleanup-grants"], services["artifact-cleanup"]
        self.assertEqual({key: value for key, value in cleanup_grants.items() if key != "environment"},
                         {key: value for key, value in grants.items() if key != "environment"})
        environment = cleanup_grants["environment"]
        self.assertEqual((environment["DATABASE_USERNAME"], environment["DATABASE_PASSWORD"], environment["DATABASE_RUNTIME_CLEANUP"],
                          environment["SERVING_DATABASE_USERNAME"]),
                         ("${DATABASE_CLEANUP_USERNAME}", "${DATABASE_CLEANUP_PASSWORD}", "true", "${DATABASE_USERNAME}"))
        self.assertEqual(cleanup["image"], services["server"]["image"])
        self.assertEqual(cleanup["command"], ["while :; do ./TroveServer cleanup-artifacts; sleep 3600; done"])
        self.assertEqual((cleanup["environment"]["DATABASE_USERNAME"], cleanup["environment"]["DATABASE_PASSWORD"]),
                         ("${DATABASE_CLEANUP_USERNAME}", "${DATABASE_CLEANUP_PASSWORD}"))
        self.assertEqual({key: value for key, value in cleanup["environment"].items() if key.startswith("S3_")},
                         {key: value for key, value in services["server"]["environment"].items() if key.startswith("S3_")})
        self.assertNotIn("DATABASE_OPERATOR", json.dumps(cleanup))
        self.assertEqual(cleanup["depends_on"]["server-cleanup-grants"], {"condition": "service_completed_successfully"})
        example = dict(line.split("=", 1) for line in (ROOT / "docker/.env.example").read_text().splitlines()
                       if line and not line.startswith("#"))
        self.assertNotEqual(example["DATABASE_CLEANUP_USERNAME"], example["DATABASE_USERNAME"])
        self.assertGreaterEqual(len(example["DATABASE_CLEANUP_PASSWORD"]), 16)

    def test_sync_dependencies_precede_job_and_serving_follows_it(self):
        for environment in ("dev", "prod"):
            documents = self.rendered["apps", environment]
            job = named(documents, "Job", "trove-database-operator")
            annotations = job["metadata"]["annotations"]
            self.assertEqual(annotations["argocd.argoproj.io/hook"], "Sync")
            self.assertEqual(annotations["argocd.argoproj.io/hook-delete-policy"], "BeforeHookCreation")
            job_wave = int(annotations["argocd.argoproj.io/sync-wave"])
            volumes = job["spec"]["template"]["spec"]["volumes"]
            code_name = next(volume for volume in volumes if volume["name"] == "operator")["configMap"]["name"]
            for kind, name in (("ConfigMap", "trove-server-config"), ("ConfigMap", code_name),
                               ("ServiceAccount", "trove-database-operator")):
                resource = named(documents, kind, name)
                self.assertLess(int(resource["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"]), job_wave)
            server = named(documents, "Deployment", "trove-server")
            self.assertGreater(int(server["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"]), job_wave)
            code = named(documents, "ConfigMap", code_name)["data"]
            for filename in ("grant-runtime.sh", "grant-runtime.sql"):
                self.assertEqual(code[filename], (ROOT / "database-operator" / filename).read_text())

    def test_production_requires_tls_and_development_points_at_one_authority(self):
        production = named(self.rendered["apps", "prod"], "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(production["APP_ENVIRONMENT"], "production")
        self.assertEqual(production["LOG_LEVEL"], "warning")
        self.assertEqual(production["PGSSLMODE"], "verify-full")
        self.assertTrue(production["KEYCLOAK_URL"].startswith("https://"))
        self.assertTrue(production["KEYCLOAK_RESEARCHER_ISSUER"].startswith("https://"))
        self.assertTrue(production["KEYCLOAK_PARTICIPANT_ISSUER"].startswith("https://"))
        development = named(self.rendered["apps", "dev"], "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(development["DATABASE_HOST"], "trove-timescale")
        self.assertEqual(development["PGSSLMODE"], "disable")
        clusters = [item["metadata"]["name"] for item in self.rendered["infrastructure", "dev"]
                    if item["kind"] == "Cluster"]
        self.assertEqual(clusters, ["keycloak-db"])

    def test_development_authority_and_object_store_use_retained_claims_and_pinned_images(self):
        documents = self.rendered["infrastructure", "dev"]
        for name in ("trove-timescale", "seaweedfs"):
            with self.subTest(name=name):
                store = named(documents, "StatefulSet", name)["spec"]
                self.assertEqual(store["persistentVolumeClaimRetentionPolicy"],
                                 {"whenDeleted": "Retain", "whenScaled": "Retain"})
                self.assertEqual(store["volumeClaimTemplates"][0]["spec"]["accessModes"], ["ReadWriteOnce"])
                self.assertNotIn("emptyDir", json.dumps(store))
                self.assertRegex(store["template"]["spec"]["containers"][0]["image"], r"@sha256:[a-f0-9]{64}$")

    def test_production_database_trust_mounts_exclude_ca_private_keys(self):
        for layer, kind, name, secret in (
            ("apps", "Deployment", "trove-server", "trove-db-ca"),
            ("apps", "Job", "trove-database-operator", "trove-db-ca"),
            ("infrastructure", "Deployment", "keycloak", "keycloak-db-ca"),
        ):
            with self.subTest(workload=name):
                pod = named(self.rendered[layer, "prod"], kind, name)["spec"]["template"]["spec"]
                volume = next(item for item in pod["volumes"] if item["name"] == "database-ca")
                self.assertEqual(volume["secret"], {
                    "secretName": secret, "items": [{"key": "ca.crt", "path": "ca.crt"}],
                })
                for container in pod.get("initContainers", []) + pod["containers"]:
                    mount = next(item for item in container["volumeMounts"] if item["name"] == "database-ca")
                    self.assertEqual(mount, {
                        "name": "database-ca", "mountPath": "/run/secrets/database", "readOnly": True,
                    })
        config = named(self.rendered["apps", "prod"], "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(config["TLS_CA_FILE"], "/run/secrets/database/ca.crt")

    def assert_operator_verifies_the_database(self, apps):
        """Every client of the operator Job requires a certificate of the database's own authority for its host name."""
        config = named(apps, "ConfigMap", "trove-server-config")["data"]
        # The server's client leaves out TLS only in development. psql verifies the server only in this mode, which
        # test_database_operator_transport.py checks against PostgreSQL.
        self.assertEqual((config["APP_ENVIRONMENT"], config["PGSSLMODE"]), ("production", "verify-full"))
        pod = named(apps, "Job", "trove-database-operator")["spec"]["template"]["spec"]
        self.assertEqual([item["secret"] for item in pod["volumes"] if item["name"] == "database-ca"],
                         [{"secretName": "trove-db-ca", "items": [{"key": "ca.crt", "path": "ca.crt"}]}])
        # A command, a script or a connection string that sets TLS would override the environment.
        source, = [item["configMap"]["name"] for item in pod["volumes"] if item["name"] == "operator"]
        scripts = {name: (ROOT / "database-operator" / name).read_text() for name in ("grant-runtime.sh", "grant-runtime.sql")}
        self.assertEqual(named(apps, "ConfigMap", source)["data"], scripts)
        self.assertNotRegex("".join(scripts.values()), r"(?i)pgssl|sslmode|sslrootcert")
        grant = ["bash", "/operator/grant-runtime.sh"]
        commands = {"initialize-schema": ["./TroveServer", "migrate", "--yes"], "grant-runtime": grant, "grant-cleanup": grant,
                    "provision-inference": ["./TroveServer", "provision-inference"]}
        for container in pod["initContainers"] + pod["containers"]:
            with self.subTest(container=container["name"]):
                self.assertEqual(container["command"], commands[container["name"]])
                self.assertNotIn("args", container)
                self.assertIn({"name": "database-ca", "mountPath": "/run/secrets/database", "readOnly": True},
                              container["volumeMounts"])
                mode, authority = (("PGSSLMODE", "PGSSLROOTCERT") if container["name"].startswith("grant-")
                                   else ("APP_ENVIRONMENT", "TLS_CA_FILE"))
                self.assertEqual([item for item in container["env"] if item["name"] == mode], [
                    {"name": mode, "valueFrom": {"configMapKeyRef": {"name": "trove-server-config", "key": mode}}}])
                self.assertEqual([item for item in container["env"] if item["name"] == authority],
                                 [{"name": authority, "value": "/run/secrets/database/ca.crt"}])

    def test_database_operator_verifies_the_database_in_every_production_overlay(self):
        # The AWS site tests check the overlays with their site values and the inference component.
        for site, apps in (("prod", self.rendered["apps", "prod"]), ("aws", self.rendered["apps", "aws"]),
                           ("gke", render(ROOT / "apps/gke"))):
            with self.subTest(site=site):
                self.assert_operator_verifies_the_database(apps)

    def test_production_database_has_matching_pinned_engine_and_extension(self):
        documents = self.rendered["infrastructure", "prod"]
        database = named(documents, "Cluster", "trove-db")["spec"]
        identity = named(documents, "Cluster", "keycloak-db")["spec"]
        # The pinned extension image is built for PostgreSQL 18.7; the identity database has no extension.
        self.assertRegex(database["imageName"], r"postgresql:18\.7-minimal-trixie@sha256:[a-f0-9]{64}$")
        self.assertEqual(identity["imageName"], database["imageName"])
        self.assertFalse(database["enableSuperuserAccess"])
        engine = database["postgresql"]
        self.assertEqual(engine["shared_preload_libraries"], ["timescaledb"])
        self.assertEqual(engine["parameters"]["timescaledb.telemetry_level"], "off")
        self.assertEqual(len(engine["extensions"]), 1)
        extension = engine["extensions"][0]
        self.assertEqual(extension["name"], "timescaledb-oss")
        self.assertRegex(extension["image"]["reference"], EXTENSION_IMAGE)
        self.assertNotIn("extensions", identity.get("postgresql", {}))
        installation = named(documents, "Database", "trove")["spec"]
        self.assertEqual(installation["cluster"], {"name": "trove-db"})
        self.assertEqual(installation["owner"], database["bootstrap"]["initdb"]["owner"])
        self.assertEqual(installation["extensions"], [{"name": "timescaledb", "version": "2.32.3"}])
        self.assertFalse(any(item["kind"] == "Database" for item in self.rendered["infrastructure", "dev"]))

    def test_development_and_test_timescale_match_the_production_extension(self):
        documents = self.rendered["infrastructure", "prod"]
        extension = named(documents, "Cluster", "trove-db")["spec"]["postgresql"]["extensions"][0]["image"]["reference"]
        production = re.search(r"trove-timescaledb-oss:(\d+\.\d+\.\d+)-18-", extension).group(1)
        installed = named(documents, "Database", "trove")["spec"]["extensions"][0]["version"]
        self.assertEqual(installed, production)
        # Every environment runs the Apache-2 edition of production; only the benchmark needs compression.
        found = subprocess.run(
            ["git", "grep", "-I", "-o", "-E", r"timescale/timescaledb:[^\"'[:space:]]+", "--", ".", ":!*.md", ":!*/tests/*"],
            cwd=ROOT.parent, check=True, capture_output=True, text=True,
        ).stdout.splitlines()
        references = [line.split(":", 1) for line in found]
        benchmark = [image for path, image in references if path == "TroveServer/Benchmarks/docker-compose.yml"]
        images = [image for path, image in references if path != "TroveServer/Benchmarks/docker-compose.yml"]
        pinned = re.compile(r"timescale/timescaledb:(\S+)@(sha256:[0-9a-f]{64})")
        self.assertEqual(len(images), 8)
        self.assertEqual(len(set(images)), 1)
        self.assertEqual(len(benchmark), 1)
        tag, digest = pinned.fullmatch(images[0]).groups()
        benchmark_tag, benchmark_digest = pinned.fullmatch(benchmark[0]).groups()
        self.assertEqual(tag, f"{production}-pg18-oss")
        self.assertEqual(benchmark_tag, f"{production}-pg18")
        self.assertNotEqual(benchmark_digest, digest)

    def test_duplicated_pins_stay_identical(self):
        repository = ROOT.parent
        def references(pattern, *paths):
            return [match for path in paths for match in re.findall(pattern, (repository / path).read_text())]

        keycloak = set(references(r"quay\.io/keycloak/keycloak:(\S+)", "TroveInfrastructure/docker/docker-compose.yml",
                                  "TroveInfrastructure/infrastructure/base/keycloak/keycloak.yaml"))
        self.assertEqual(len(keycloak), 1)
        version = re.fullmatch(r"(\d+\.\d+\.\d+)-\d+@sha256:[0-9a-f]{64}", keycloak.pop()).group(1)
        workflow = (repository / ".github/workflows/build-and-test.yml").read_text()
        verifier = (ROOT / "validator/verify_process_restart.py").read_text()
        checksum = re.search(r"KEYCLOAK_SHA256: ([0-9a-f]{64})", workflow).group(1)
        self.assertIn(f"KEYCLOAK_VERSION: {version}\n", workflow)
        self.assertIn(f'KEYCLOAK_VERSION = "{version}"', verifier)
        self.assertIn(f'KEYCLOAK_SHA = "{checksum}"', verifier)
        self.assertIn(f"^{checksum}$", (repository / ".gitleaks.toml").read_text())
        for readme in ("TroveInfrastructure/validator/README.md", "TroveServer/Benchmarks/README.md"):
            self.assertEqual(set(references(r"keycloak-(\d+\.\d+\.\d+)\.tar\.gz", readme)), {version})
        self.assertEqual(set(references(r"keycloak-(\d+\.\d+\.\d+)\b", "TroveiOS/README.md")), {version})
        configuration = references(r"image: (quay\.io/adorsys/keycloak-config-cli:\S+)",
                                   "TroveInfrastructure/docker/docker-compose.yml",
                                   "TroveInfrastructure/infrastructure/base/keycloak/keycloak-config-cli-job.yaml")
        self.assertEqual(len(configuration), 2)
        self.assertEqual(len(set(configuration)), 1)

        vault = references(r"image: (hashicorp/vault:\S+)", "TroveInfrastructure/infrastructure/dev/vault-server.yaml",
                           "TroveInfrastructure/infrastructure/dev/vault-seed-jobs.yaml")
        self.assertEqual(len(vault), 6)
        self.assertEqual(len(set(vault)), 1)
        self.assertRegex(vault[0], r":\d+\.\d+\.\d+@sha256:[0-9a-f]{64}$")

        storage = references(r"chrislusf/seaweedfs:\S+?@sha256:[0-9a-f]{64}", "TroveInfrastructure/docker/docker-compose.yml",
                             "TroveInfrastructure/infrastructure/dev/seaweedfs.yaml", ".github/workflows/swift-package.yml",
                             "TroveInfrastructure/validator/verify_process_restart.py")
        self.assertEqual(len(storage), 4)
        self.assertEqual(len(set(storage)), 1)

        operator = yaml.safe_load((ROOT / "argocd-apps/base/cnpg-operator.yaml").read_text())["spec"]["source"]
        operator_version = re.fullmatch(r"(\d+\.\d+\.\d+)@sha256:[0-9a-f]{64}", operator["helm"]["valuesObject"]["image"]["tag"]).group(1)
        self.assertIn(f"CloudNativePG {operator_version} (chart {operator['targetRevision']})", (ROOT / "README.md").read_text())
        clusters = references(r"cloudnative-pg/postgresql:(\d+)\.\d+-minimal-(\w+)@sha256:[0-9a-f]{64}",
                              "TroveInfrastructure/infrastructure/base/db/cluster.yaml",
                              "TroveInfrastructure/infrastructure/base/db/keycloak-cluster.yaml")
        # The extension image is built on Debian Trixie; its tag names only the PostgreSQL major version.
        extensions = references(r"trove-timescaledb-oss:\d+\.\d+\.\d+-(\d+)-sha-[0-9a-f]{40}-\d+-\d+@sha256:[0-9a-f]{64}",
                                "TroveInfrastructure/infrastructure/prod/patches/db-cluster.yaml")
        self.assertEqual(len(clusters), 2)
        self.assertEqual(len(extensions), 1)
        self.assertEqual(set(clusters), {(extensions[0], "trixie")})

    def test_only_the_schema_owner_can_provision_runtime_roles(self):
        database = named(self.rendered["infrastructure", "prod"], "Cluster", "trove-db")["spec"]
        self.assertNotIn("managed", database)
        self.assertEqual(database["bootstrap"]["initdb"]["postInitApplicationSQL"], [
            "ALTER ROLE trove CREATEROLE", "GRANT pg_read_all_settings TO trove",
        ])
        chart = yaml.safe_load((ROOT / "argocd-apps/base/cnpg-operator.yaml").read_text())
        self.assertEqual(chart["spec"]["source"]["targetRevision"], "0.29.1")
        self.assertRegex(chart["spec"]["source"]["helm"]["valuesObject"]["image"]["tag"],
                         r"^1\.30\.1@sha256:[a-f0-9]{64}$")

    def test_production_identity_tls_is_consistent(self):
        documents = self.rendered["infrastructure", "prod"]
        container = named(documents, "Deployment", "keycloak")["spec"]["template"]["spec"]["containers"][0]
        env = {item["name"]: item.get("value") for item in container["env"]}
        self.assertEqual(env["KC_HTTP_ENABLED"], "false")
        self.assertEqual(env["KC_HOSTNAME_STRICT"], "true")
        self.assertEqual(env["KC_DB_TLS_MODE"], "verify-server")
        self.assertEqual(env["KC_DB_TLS_TRUST_STORE_FILE"], "/run/secrets/database/ca.crt")
        self.assertEqual(container["ports"], [{"name": "https", "containerPort": 8443}])
        service = named(documents, "Service", "keycloak")["spec"]["ports"]
        self.assertEqual([(port["port"], port["targetPort"]) for port in service], [(8443, 8443)])
        backend = named(documents, "IngressRoute", "auth-ingress")["spec"]["routes"][0]["services"][0]
        self.assertEqual(backend["name"], "keycloak")
        self.assertEqual(backend["port"], 8443)
        self.assertEqual(backend["scheme"], "https")
        transport = named(documents, "ServersTransport", backend["serversTransport"])["spec"]
        self.assertEqual(transport, {"serverName": "console.troveplatform.org", "insecureSkipVerify": False})
        importer = named(documents, "Job", "keycloak-config-cli")["spec"]["template"]["spec"]
        self.assertFalse(importer["automountServiceAccountToken"])
        importer_env = {item["name"]: item.get("value") for item in importer["containers"][0]["env"]}
        self.assertEqual(importer_env["KEYCLOAK_SSLVERIFY"], "true")
        config = named(self.rendered["apps", "prod"], "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(importer_env["KEYCLOAK_URL"], config["KEYCLOAK_URL"])
        self.assertEqual(config["KEYCLOAK_URL"], env["KC_HOSTNAME"])
        dev = named(self.rendered["infrastructure", "dev"], "Service", "keycloak")
        self.assertEqual(dev["spec"]["ports"][0]["targetPort"], 8080)

    def test_renewed_serving_certificates_reach_running_pods(self):
        # Only a Secret volume mounted without subPath receives renewals; the processes
        # then read the files again without a restart.
        renewed = {"trove-main-tls-secret", "trove-fhir-validator-tls"}
        for layer in ("apps", "infrastructure"):
            for environment in ("prod", "aws"):
                mounted = set()
                for document in self.rendered[layer, environment]:
                    if document["kind"] not in ("Deployment", "StatefulSet"):
                        continue
                    pod = document["spec"]["template"]["spec"]
                    volumes = {volume["name"] for volume in pod.get("volumes", [])
                               if volume.get("secret", {}).get("secretName") in renewed}
                    for container in pod.get("initContainers", []) + pod["containers"]:
                        for mount in container.get("volumeMounts", []):
                            if mount["name"] in volumes:
                                with self.subTest(layer=layer, environment=environment, workload=document["metadata"]["name"]):
                                    self.assertNotIn("subPath", mount)
                                    self.assertNotIn("subPathExpr", mount)
                                mounted.add(document["metadata"]["name"])
                expected = {"apps": {"trove-server", "trove-web"}, "infrastructure": {"keycloak"}}[layer]
                if layer == "apps" and environment == "aws":
                    expected = expected | {"trove-fhir-validator"}
                self.assertEqual(mounted, expected, (layer, environment))

    def test_application_https_identity_is_only_mounted_in_production_serving_pods(self):
        documents = self.rendered["apps", "prod"]
        pod = named(documents, "Deployment", "trove-server")["spec"]["template"]["spec"]
        container = pod["containers"][0]
        identity = next(item for item in pod["volumes"] if item["name"] == "serving-identity")
        self.assertEqual(identity["secret"], {
            "secretName": "trove-main-tls-secret",
            "items": [{"key": "tls.crt", "path": "tls.crt"}, {"key": "tls.key", "path": "tls.key"}],
        })
        mount = next(item for item in container["volumeMounts"] if item["name"] == "serving-identity")
        self.assertEqual(mount, {"name": "serving-identity", "mountPath": "/run/secrets/https", "readOnly": True})
        for probe in ("startupProbe", "readinessProbe", "livenessProbe"):
            self.assertEqual(container[probe]["httpGet"], {
                "path": "/api/v0/health/ready" if probe == "readinessProbe" else "/api/v0/health", "port": 8080, "scheme": "HTTPS",
            })
        config = named(documents, "ConfigMap", "trove-server-config")["data"]
        self.assertEqual(config["TLS_CERTIFICATE_FILE"], "/run/secrets/https/tls.crt")
        self.assertEqual(config["TLS_PRIVATE_KEY_FILE"], "/run/secrets/https/tls.key")
        route = named(self.rendered["infrastructure", "prod"], "IngressRoute", "trove-ingress")
        backend = route["spec"]["routes"][1]["services"][0]
        self.assertEqual(backend["name"], "trove-server-service")
        self.assertEqual(backend["port"], 8080)
        self.assertEqual(backend["scheme"], "https")
        self.assertEqual(backend["serversTransport"], "platform-https")
        for environment in ("dev", "prod"):
            operator = named(self.rendered["apps", environment], "Job", "trove-database-operator")
            self.assertNotIn("trove-main-tls-secret", json.dumps(operator))
            self.assertNotIn("TLS_PRIVATE_KEY_FILE", json.dumps(operator))
        dev = named(self.rendered["apps", "dev"], "Deployment", "trove-server")
        self.assertNotIn("serving-identity", json.dumps(dev))
        self.assertNotIn("HTTPS", json.dumps(dev))

    def test_dashboard_transport_is_secure_by_default_and_development_is_explicit(self):
        for environment, scheme in (("prod", "HTTPS"), ("dev", "HTTP")):
            with self.subTest(environment=environment):
                documents = self.rendered["apps", environment]
                config = named(documents, "ConfigMap", "trove-web-config")["data"]
                self.assertEqual(config["APP_ENVIRONMENT"], "production" if environment == "prod" else "development")
                pod = named(documents, "Deployment", "trove-web")["spec"]["template"]["spec"]
                container = pod["containers"][0]
                self.assertEqual(container["securityContext"]["runAsUser"], 101)
                self.assertEqual(container["securityContext"]["runAsGroup"], 101)
                self.assertTrue(container["securityContext"]["runAsNonRoot"])
                self.assertTrue(container["securityContext"]["readOnlyRootFilesystem"])
                self.assertEqual(pod["securityContext"]["fsGroup"], 101)
                cache = next(item for item in pod["volumes"] if item["name"] == "nginx-cache")
                self.assertEqual(cache["emptyDir"], {"medium": "Memory", "sizeLimit": "16Mi"})
                self.assertNotIn(OWNER, json.dumps(pod))
                self.assertNotIn(RUNTIME, json.dumps(pod))
                for probe in ("startupProbe", "readinessProbe", "livenessProbe"):
                    check = container[probe]["httpGet"]
                    self.assertEqual(check["port"], 8080)
                    self.assertEqual(check["path"], "/")
                    self.assertEqual(check.get("scheme", "HTTP"), scheme)
        pod = named(self.rendered["apps", "prod"], "Deployment", "trove-web")["spec"]["template"]["spec"]
        self.assertEqual({item["name"] for item in pod["volumes"]}, {"serving-identity", "nginx-cache"})
        identity = next(item for item in pod["volumes"] if item["name"] == "serving-identity")
        self.assertEqual(identity, {"name": "serving-identity", "secret": {
            "secretName": "trove-main-tls-secret",
            "items": [{"key": "tls.crt", "path": "tls.crt"}, {"key": "tls.key", "path": "tls.key"}],
        }})
        mount = next(item for item in pod["containers"][0]["volumeMounts"] if item["name"] == "serving-identity")
        self.assertEqual(mount, {
            "name": "serving-identity", "mountPath": "/run/secrets/https", "readOnly": True,
        })
        for environment in ("dev", "prod"):
            route = named(self.rendered["infrastructure", environment], "IngressRoute", "trove-ingress")
            backend = route["spec"]["routes"][0]["services"][0]
            expected = {"name": "trove-web-service", "port": 80}
            if environment == "prod":
                expected.update(scheme="https", serversTransport="platform-https")
            self.assertEqual(backend, expected)

    def test_identity_network_rules_match_tls_routes_and_limit_public_egress(self):
        documents = self.rendered["infrastructure", "prod"]
        values = yaml.safe_load((ROOT / "argocd-apps/prod/traefik-values.yaml").read_text())
        address = values["service"]["spec"]["loadBalancerIP"]
        for name in ("allow-server-to-keycloak-egress", "allow-config-cli-to-keycloak-egress"):
            policy = named(documents, "NetworkPolicy", name)["spec"]
            self.assertEqual(policy["egress"], [{"to": [{"ipBlock": {"cidr": f"{address}/32"}}],
                                                "ports": [{"protocol": "TCP", "port": 443}]}])
        names = {item["metadata"]["name"] for item in documents if item["kind"] == "NetworkPolicy"}
        self.assertNotIn("allow-server-to-keycloak", names)
        self.assertNotIn("allow-config-cli-to-keycloak", names)
        ingress = named(documents, "NetworkPolicy", "allow-traefik-to-keycloak")["spec"]["ingress"]
        self.assertEqual(ingress[0]["ports"], [{"protocol": "TCP", "port": 8443}])
        egress = named(documents, "NetworkPolicy", "allow-traefik-egress")["spec"]["egress"]
        self.assertEqual(egress[0]["to"][0]["podSelector"]["matchExpressions"][0]["values"],
                         ["trove-server", "trove-web"])
        self.assertIn({"to": [{"podSelector": {"matchLabels": {"app": "keycloak"}}}],
                       "ports": [{"protocol": "TCP", "port": 8443}]}, egress)

    def test_cluster_traefik_runs_the_verified_image_by_digest(self):
        verifier = (ROOT / "tools/verify_web_image.py").read_text()
        reference = re.search(r'^TRAEFIK = "traefik:(v[0-9.]+)@(sha256:[0-9a-f]{64})"$', verifier, re.MULTILINE)
        for environment in ("dev", "prod"):
            with self.subTest(environment=environment):
                values = yaml.safe_load((ROOT / f"argocd-apps/{environment}/traefik-values.yaml").read_text())
                self.assertEqual(values["image"], {"digest": reference.group(2)})
                self.assertEqual(values["versionOverride"], reference.group(1))

    def test_operator_and_argocd_images_are_pinned_by_digest(self):
        digest = r"sha256:[0-9a-f]{64}"
        manager = yaml.safe_load((ROOT / "argocd-apps/base/cert-manager.yaml").read_text())["spec"]["source"]["helm"]["valuesObject"]
        self.assertRegex(manager["image"]["digest"], f"^{digest}$")
        for component in ("webhook", "cainjector", "acmesolver", "startupapicheck"):
            self.assertRegex(manager[component]["image"]["digest"], f"^{digest}$")
        secrets = yaml.safe_load((ROOT / "argocd-apps/base/external-secrets-operator.yaml").read_text())
        values = secrets["spec"]["source"]["helm"]["valuesObject"]
        version = secrets["spec"]["source"]["targetRevision"]
        for image in (values["image"], values["webhook"]["image"], values["certController"]["image"]):
            self.assertRegex(image["tag"], f"^v{re.escape(version)}@{digest}$")
        bootstrap = yaml.safe_load((ROOT / "bootstrap/helm-values/base.yaml").read_text())
        for image in (bootstrap["global"]["image"], bootstrap["dex"]["image"], bootstrap["redis"]["image"]):
            self.assertRegex(image["tag"], f"@{digest}$")

    def test_ingress_access_logs_exclude_headers_urls_and_participant_identifiers(self):
        for environment in ("dev", "prod"):
            values = yaml.safe_load((ROOT / f"argocd-apps/{environment}/traefik-values.yaml").read_text())
            self.assertNotIn("logs", values)
            self.assertEqual(values["log"], {"level": "WARN"})
            access = values["accessLog"]
            self.assertTrue(access["enabled"])
            self.assertEqual(access["format"], "json")
            self.assertEqual(access["fields"], {
                "defaultMode": "drop",
                "names": dict.fromkeys(("StartUTC", "RequestMethod", "DownstreamStatus", "Duration",
                                        "RouterName", "ServiceName"), "keep"),
                "headers": {"defaultMode": "drop"},
            })

    def test_runtime_secret_is_distinct_and_production_secrets_have_no_seed_values(self):
        for environment in ("dev", "prod"):
            documents = self.rendered["infrastructure", environment]
            owner = named(documents, "ExternalSecret", OWNER)
            runtime = named(documents, "ExternalSecret", RUNTIME)
            self.assertNotEqual(owner["spec"]["data"][0]["remoteRef"]["key"],
                                runtime["spec"]["data"][0]["remoteRef"]["key"])
        source = (ROOT / "terraform/gke/secrets.tf").read_text()
        self.assertIn('"server-runtime-db-credentials"', source)
        self.assertNotIn('resource "google_secret_manager_secret_version"', source)
        self.assertNotIn("secret_data", source)

    def test_object_store_readiness_waits_for_the_s3_endpoint_not_only_the_master(self):
        store = named(self.rendered["infrastructure", "dev"], "StatefulSet", "seaweedfs")
        container = store["spec"]["template"]["spec"]["containers"][0]
        for probe in ("startupProbe", "readinessProbe"):
            self.assertEqual(container[probe]["httpGet"], {"path": "/", "port": "s3"})
            self.assertEqual(container[probe]["timeoutSeconds"], 3)

    def test_operator_egress_is_not_given_the_serving_apps_identity(self):
        documents = self.rendered["infrastructure", "dev"]
        policy = named(documents, "NetworkPolicy", "allow-operator-to-timescale")["spec"]
        self.assertEqual(policy["podSelector"]["matchLabels"], {"app": "trove-database-operator"})
        self.assertEqual(policy["egress"], [{"to": [{"podSelector": {"matchLabels": {"app": "trove-timescale"}}}],
                                          "ports": [{"protocol": "TCP", "port": 5432}]}])
        job = named(self.rendered["apps", "dev"], "Job", "trove-database-operator")
        self.assertEqual(job["spec"]["template"]["metadata"]["labels"]["app"], "trove-database-operator")

    def test_compose_development_ports_are_loopback_only_and_storage_matches_kubernetes(self):
        services = yaml.safe_load((ROOT / "docker/docker-compose.yml").read_text())["services"]
        for name, service in services.items():
            for port in service.get("ports", []):
                with self.subTest(service=name, port=port):
                    self.assertTrue(port.startswith("127.0.0.1:"))
        store = named(self.rendered["infrastructure", "dev"], "StatefulSet", "seaweedfs")
        self.assertEqual(services["seaweedfs"]["image"], store["spec"]["template"]["spec"]["containers"][0]["image"])
        self.assertEqual(services["seaweedfs"]["ports"], ["127.0.0.1:8333:8333"])
        self.assertIn("http://127.0.0.1:8333/", services["seaweedfs"]["healthcheck"]["test"][1])
