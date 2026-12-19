# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import base64
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest.mock import call, patch

import yaml


SPEC = importlib.util.spec_from_file_location("keycloak_realm", Path(__file__).resolve().parents[1] / "verify_keycloak_realm.py")
keycloak_realm = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(keycloak_realm)
ROOT = Path(__file__).resolve().parents[2]


class KeycloakRealmCheckTests(unittest.TestCase):
    def test_images_are_the_deployed_digest_pinned_references(self):
        for path, repository in (("keycloak.yaml", "quay.io/keycloak/keycloak"),
                                 ("keycloak-config-cli-job.yaml", "quay.io/adorsys/keycloak-config-cli")):
            with self.subTest(repository=repository):
                manifest = ROOT / "infrastructure/base/keycloak" / path
                reference = keycloak_realm.pinned_image(manifest, repository)
                self.assertRegex(reference, rf"^{re.escape(repository)}:\S+@sha256:[0-9a-f]{{64}}$")
                self.assertIn(f"image: {reference}\n", manifest.read_text())

    def test_an_unpinned_or_ambiguous_image_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "manifest.yaml"
            for text in ("image: quay.io/keycloak/keycloak:26.8.2\n",
                         f"image: quay.io/keycloak/keycloak:1@sha256:{'a' * 64}\nimage: quay.io/keycloak/keycloak:2@sha256:{'b' * 64}\n"):
                with self.subTest(text=text):
                    manifest.write_text(text)
                    with self.assertRaisesRegex(RuntimeError, "Expected one pinned"):
                        keycloak_realm.pinned_image(manifest, "quay.io/keycloak/keycloak")

    def test_provider_settings_change_only_the_endpoints_of_the_rendered_settings(self):
        rendered = json.loads((ROOT / "terraform/modules/identity-provider/tests/identity-provider-settings.json").read_text())
        settings, provider = keycloak_realm.provider_settings("http://localhost:1", "http://upstream:8080")
        self.assertEqual({key: value for key, value in settings.items() if key != "IDENTITY_PROVIDERS"},
                         {key: value for key, value in rendered.items() if key != "IDENTITY_PROVIDERS"})
        expected, = json.loads(rendered["IDENTITY_PROVIDERS"])
        self.assertEqual(json.loads(settings["IDENTITY_PROVIDERS"]), [provider])
        endpoints = {"issuer", "authorizationUrl", "tokenUrl", "jwksUrl", "userInfoUrl"}
        self.assertEqual({key: value for key, value in provider["config"].items() if key not in endpoints},
                         {key: value for key, value in expected["config"].items() if key not in endpoints})
        self.assertEqual({key: value for key, value in provider.items() if key != "config"},
                         {key: value for key, value in expected.items() if key != "config"})
        # The browser reaches the issuer and the authorization endpoint, Keycloak the others.
        self.assertEqual(provider["config"]["issuer"], "http://localhost:1/realms/upstream")
        self.assertTrue(provider["config"]["authorizationUrl"].startswith("http://localhost:1/"))
        for key in ("tokenUrl", "jwksUrl", "userInfoUrl"):
            self.assertTrue(provider["config"][key].startswith("http://upstream:8080/realms/upstream/"))
        self.assertEqual(provider["config"]["clientSecret"], "${vault.identity-provider-client-secret}")

    def test_upstream_users_match_the_administrators_and_the_client(self):
        settings, provider = keycloak_realm.provider_settings("http://localhost:1", "http://upstream:8080")
        realm = keycloak_realm.upstream_realm(provider, "http://localhost:2/auth/realms/trove-researchers/broker/institution/endpoint")
        client, = realm["clients"]
        self.assertEqual(client["clientId"], provider["config"]["clientId"])
        self.assertEqual(client["redirectUris"], ["http://localhost:2/auth/realms/trove-researchers/broker/institution/endpoint"])
        # The secret and the passwords are set at run time, so the realm file holds none.
        self.assertNotIn("secret", client)
        self.assertFalse([user for user in realm["users"] if "credentials" in user])
        username, mapper = json.loads(settings["IDENTITY_PROVIDER_MAPPERS"])
        self.assertEqual(mapper["config"]["role"], keycloak_realm.PLATFORM_ADMIN_ROLE)
        claim, = json.loads(mapper["config"]["claims"])
        # The provider releases the account name as preferred_username, which becomes the Keycloak username.
        self.assertEqual(claim["key"], "preferred_username")
        self.assertEqual(username["config"]["template"], "${CLAIM.preferred_username}")
        users = {user["username"]: user for user in realm["users"]}
        self.assertEqual(list(users), [keycloak_realm.ADMINISTRATOR, keycloak_realm.OUTSIDER, keycloak_realm.RESEARCHER,
                                       keycloak_realm.UNVERIFIED, keycloak_realm.UNCLAIMED])
        self.assertTrue(re.fullmatch(claim["value"], keycloak_realm.ADMINISTRATOR))
        for name in (keycloak_realm.OUTSIDER, keycloak_realm.RESEARCHER, keycloak_realm.UNVERIFIED, keycloak_realm.RENAMED):
            self.assertFalse(re.fullmatch(claim["value"], name))
        # The new account name differs from the old one beyond case, and its case differs from its lowercase form.
        self.assertNotEqual(keycloak_realm.RENAMED.lower(), keycloak_realm.RESEARCHER)
        self.assertNotEqual(keycloak_realm.RENAMED.lower(), keycloak_realm.RENAMED)
        # Three accounts have no names, which the upstream user profile does not require.
        for name in (keycloak_realm.RESEARCHER, keycloak_realm.UNVERIFIED, keycloak_realm.UNCLAIMED):
            self.assertFalse({"firstName", "lastName"} & set(users[name]))
        profile, = realm["components"]["org.keycloak.userprofile.UserProfileProvider"]
        attributes = json.loads(profile["config"]["kc.user.profile.config"][0])["attributes"]
        self.assertEqual([item["name"] for item in attributes if "required" in item], ["email"])
        # Only the unverified account releases email_verified, as false, and every account but the unclaimed one releases
        # its username as preferred_username.
        self.assertEqual([(item["config"]["user.attribute"], item["config"]["claim.name"], item["config"]["jsonType.label"])
                          for item in client["protocolMappers"]],
                         [(keycloak_realm.STATED_EMAIL_VERIFIED, "email_verified", "boolean"),
                          (keycloak_realm.ACCOUNT_NAME, "preferred_username", "String")])
        self.assertEqual({name: user["attributes"] for name, user in users.items()},
                         {**{name: {keycloak_realm.ACCOUNT_NAME: [name]} for name in users if name != keycloak_realm.UNCLAIMED},
                          keycloak_realm.UNVERIFIED: {keycloak_realm.ACCOUNT_NAME: [keycloak_realm.UNVERIFIED],
                                                      keycloak_realm.STATED_EMAIL_VERIFIED: ["false"]},
                          keycloak_realm.UNCLAIMED: {}})

    def test_api_claims_require_what_the_server_reads(self):
        claims = {"aud": ["trove-api", "account"], "sub": "s", "email": "e@example.org", "azp": "trove-web", "sid": "x"}
        self.assertTrue(keycloak_realm.api_claims(claims, "trove-web"))
        self.assertTrue(keycloak_realm.api_claims({**claims, "aud": "trove-api", "azp": "trove-app", "sid": None}, "trove-app"))
        for key in ("aud", "sub", "email", "azp", "sid"):
            with self.subTest(key=key):
                self.assertFalse(keycloak_realm.api_claims({**claims, key: None}, "trove-web"))

    def test_token_claims_and_page_forms(self):
        payload = base64.urlsafe_b64encode(json.dumps({"iss": "https://example.test/realms/x"}).encode()).rstrip(b"=").decode()
        self.assertEqual(keycloak_realm.token_claims(f"header.{payload}.signature"), {"iss": "https://example.test/realms/x"})
        page = keycloak_realm.Page('<form id="kc-form-login" action="/login?a=1&amp;b=2"></form><a href="/broker/x">x</a>')
        self.assertEqual(page.forms, {"kc-form-login": "/login?a=1&b=2"})
        self.assertEqual(page.links, ["/broker/x"])

    def test_cleanup_removes_every_owned_container_and_the_network(self):
        with tempfile.TemporaryDirectory() as directory:
            check = keycloak_realm.Check(Path(directory))
        check.containers = [f"{check.name}-upstream", f"{check.name}-trove"]
        check.network = True
        with patch.object(check, "docker") as docker:
            check.cleanup()
        self.assertEqual(docker.call_args_list, [
            call("rm", "--force", "--volumes", f"{check.name}-trove", check=False),
            call("rm", "--force", "--volumes", f"{check.name}-upstream", check=False),
            call("rm", "--force", "--volumes", f"{check.name}-import", check=False),
            call("network", "rm", check.name, check=False),
        ])

    def test_a_container_is_recorded_before_it_starts(self):
        with tempfile.TemporaryDirectory() as directory:
            check = keycloak_realm.Check(Path(directory))
        with patch.object(check, "docker", side_effect=subprocess.TimeoutExpired("docker run", 600)):
            with self.assertRaises(subprocess.TimeoutExpired):
                check.start("trove", 1)
        self.assertEqual(check.containers, [f"{check.name}-trove"])

    def test_the_mail_catcher_is_pinned_by_digest(self):
        self.assertRegex(keycloak_realm.MAIL_CATCHER, r"^ghcr\.io/axllent/mailpit:v[\d.]+@sha256:[0-9a-f]{64}$")

    def test_free_ports_are_distinct(self):
        ports = keycloak_realm.free_ports(2)
        self.assertEqual(len(set(ports)), 2)
        self.assertTrue(all(0 < port < 65536 for port in ports))

    def test_researcher_clients_are_the_sign_in_clients_of_the_researcher_realm_and_their_redirects(self):
        files = {name: (keycloak_realm.REALMS / name).read_text() for name in keycloak_realm.REALM_FILES}
        # Defaults for the optional settings and a placeholder for the others give the realms without a provider.
        realms = {name: json.loads(re.sub(r"\$\(env:[A-Z_]+(?::-([^)]*))?\)",
                                          lambda match: "placeholder" if match.group(1) is None else match.group(1), text))
                  for name, text in files.items()}
        participant, researcher = (realms[name] for name in keycloak_realm.REALM_FILES)
        self.assertEqual((participant["realm"], researcher["realm"]),
                         (keycloak_realm.PARTICIPANT_REALM, keycloak_realm.RESEARCHER_REALM))
        # Argo CD signs in to the researcher realm too, through its own client; the server has no sign-in.
        signing_in = {client["clientId"]: client["redirectUris"] for client in researcher["clients"]
                      if client.get("standardFlowEnabled") and client["clientId"] != "argocd"}
        self.assertEqual(set(signing_in), set(keycloak_realm.RESEARCHER_CLIENTS))
        self.assertEqual([client["clientId"] for client in participant["clients"]], ["trove-app"])
        self.assertEqual(participant["clients"][0]["redirectUris"], [keycloak_realm.APP_REDIRECT])
        for client, redirect in keycloak_realm.RESEARCHER_CLIENTS.items():
            with self.subTest(client=client):
                registered = [uri.replace("placeholder", keycloak_realm.WEB_URL) for uri in signing_in[client]]
                self.assertTrue(any(redirect == uri or (uri.endswith("/*") and redirect.startswith(uri[:-1]))
                                    for uri in registered))

    def test_visible_text_leaves_out_scripts_and_markup(self):
        page = "<html><script>var a = '<b>';</script><p>Invalid username or password for &#39;x&#39;.</p></html>"
        self.assertEqual(keycloak_realm.visible_text(page), "Invalid username or password for 'x'.")

    def test_imports_use_the_import_settings_of_the_job(self):
        job = yaml.safe_load((ROOT / "infrastructure/base/keycloak/keycloak-config-cli-job.yaml").read_text())
        container, = job["spec"]["template"]["spec"]["containers"]
        settings = {entry["name"]: entry["value"] for entry in container["env"] if entry["name"].startswith("IMPORT_")}
        self.assertEqual(keycloak_realm.IMPORT_SETTINGS, settings)

    def test_the_infrastructure_workflow_runs_the_check(self):
        workflow = (ROOT.parent / ".github/workflows/infrastructure.yml").read_text()
        self.assertIn("python3 -B TroveInfrastructure/tools/verify_keycloak_realm.py\n", workflow)


if __name__ == "__main__":
    unittest.main()
