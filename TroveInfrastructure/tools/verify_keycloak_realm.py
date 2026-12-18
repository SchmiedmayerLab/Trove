# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Import the realm with and without an identity provider and check sign-in through it.

Starts a Keycloak container for the Trove realm and a second one as the upstream
identity provider, both at the image the deployment pins, and imports
infrastructure/base/keycloak/realm/00-realm.json with the pinned keycloak-config-cli.
The identity provider settings are those that terraform/aws-cluster renders for its
test values, with the endpoints of the upstream container. Fixture credentials only.
"""

import base64
import contextlib
import hashlib
import html
import html.parser
import http.cookiejar
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid


ROOT = Path(__file__).resolve().parents[1]
REALM = ROOT / "infrastructure/base/keycloak/realm/00-realm.json"
SETTINGS = ROOT / "terraform/aws-cluster/tests/identity-provider-settings.json"
# The administrator of both Keycloak containers. Its password and the client secret are generated for each run
# and never written to a file of this machine, passed as a command argument or printed.
ADMIN_USER = "fixture-admin"
WEB_URL = "http://localhost:5173"
WEB_REDIRECT = WEB_URL + "/callback"
APP_REDIRECT = "trove://callback"
# The clients that sign in through the identity provider, with a redirect address the realm registers for each.
RESEARCHER_CLIENTS = {"trove-web": WEB_REDIRECT, "trove-cli": "http://127.0.0.1:8765/oauth/callback",
                      "trove-draft-editor": "http://127.0.0.1:8765/oauth/callback"}
# The deployment reads the client secret from this file of Keycloak's vault.
VAULT_FILE = "trove_identity-provider-client-secret"
# Keycloak reads the vault from this folder in its container, which must exist at start; the check writes the file
# over standard input.
VAULT_DIR = "/tmp"
# The role that the administrators mapper grants.
PLATFORM_ADMIN_ROLE = "trove-platform-admin"
# Upstream accounts; the administrators mapper in SETTINGS lists admin1 and admin.two. The
# outsider matches admin.two only if Keycloak reads the dot as a pattern instead of literal text.
ADMINISTRATOR, OUTSIDER = "admin1", "adminxtwo"
UPSTREAM_USERS = (ADMINISTRATOR, OUTSIDER)


def pinned_image(path, repository):
    """Return the digest-pinned reference of an image in a committed manifest."""
    references = set(re.findall(rf"image: ({re.escape(repository)}:\S+@sha256:[0-9a-f]{{64}})$", path.read_text(), re.MULTILINE))
    if len(references) != 1:
        raise RuntimeError(f"Expected one pinned {repository} image in {path}, found {len(references)}")
    return references.pop()


def provider_settings(public_url, internal_url):
    """Return the realm import environment for the identity provider with the upstream container's endpoints.

    The browser reaches the issuer and the authorization endpoint; Keycloak reaches the others in the container network.
    """
    settings = json.loads(SETTINGS.read_text())
    providers = json.loads(settings["IDENTITY_PROVIDERS"])
    if len(providers) != 1:
        raise RuntimeError("Expected one identity provider in the settings")
    endpoints = "/realms/upstream/protocol/openid-connect"
    providers[0]["config"].update({
        "issuer": public_url + "/realms/upstream",
        "authorizationUrl": public_url + endpoints + "/auth",
        "tokenUrl": internal_url + endpoints + "/token",
        "jwksUrl": internal_url + endpoints + "/certs",
        "userInfoUrl": internal_url + endpoints + "/userinfo",
    })
    return {**settings, "IDENTITY_PROVIDERS": json.dumps(providers)}, providers[0]


def upstream_realm(provider, broker_endpoint):
    """Return the upstream realm with the client that the settings name; setup sets the secret and the passwords."""
    return {
        "realm": "upstream",
        "enabled": True,
        "sslRequired": "none",
        "clients": [{
            "clientId": provider["config"]["clientId"],
            "enabled": True,
            "publicClient": False,
            "standardFlowEnabled": True,
            "directAccessGrantsEnabled": False,
            "attributes": {"pkce.code.challenge.method": "S256"},
            "redirectUris": [broker_endpoint],
        }],
        "users": [{
            "username": name, "enabled": True, "email": f"{name}@example.edu", "emailVerified": True,
            "firstName": name.title(), "lastName": "Example",
        } for name in UPSTREAM_USERS],
    }


def visible_text(page):
    """Return the text of a page without scripts, styles and markup."""
    text = re.sub(r"<(script|style)\b.*?</\1>|<[^>]+>", " ", page or "", flags=re.DOTALL | re.IGNORECASE)
    return " ".join(html.unescape(text).split())


def token_claims(token):
    payload = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))


class Page(html.parser.HTMLParser):
    """Forms and links of a Keycloak page."""

    def __init__(self, text):
        super().__init__()
        self.forms, self.links = {}, []
        self.feed(text or "")

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == "form" and attributes.get("id"):
            self.forms[attributes["id"]] = attributes.get("action", "")
        if tag == "a" and attributes.get("href"):
            self.links.append(attributes["href"])


class LoopbackCookies(http.cookiejar.DefaultCookiePolicy):
    """Keycloak marks its cookies Secure; the containers serve plain HTTP on the loopback interface."""

    def return_ok_secure(self, cookie, request):
        return True


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Browser:
    def __init__(self):
        jar = http.cookiejar.CookieJar(LoopbackCookies())
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect())

    def follow(self, url, data=None, until=None):
        """Follow redirects until a page, or until a URL that starts with `until`."""
        for _ in range(20):
            if until and url.startswith(until):
                return url, None
            try:
                with self.opener.open(url, data, timeout=30) as response:
                    return url, response.read().decode()
            except urllib.error.HTTPError as error:
                if error.code not in (301, 302, 303, 307):
                    return url, f"HTTP {error.code}\n" + error.read().decode(errors="replace")
                url, data = urllib.parse.urljoin(url, error.headers["Location"]), None
        raise RuntimeError("Too many redirects")


class Check:
    def __init__(self, work):
        self.work = work
        self.name = "trove-realm-check-" + uuid.uuid4().hex[:12]
        self.keycloak = pinned_image(ROOT / "infrastructure/base/keycloak/keycloak.yaml", "quay.io/keycloak/keycloak")
        self.config_cli = pinned_image(ROOT / "infrastructure/base/keycloak/keycloak-config-cli-job.yaml",
                                       "quay.io/adorsys/keycloak-config-cli")
        self.containers, self.network, self.results, self.imports = [], False, [], []
        trove_port, upstream_port = free_ports(2)
        self.trove = f"http://localhost:{trove_port}/auth"
        self.upstream = f"http://localhost:{upstream_port}"
        self.settings, self.provider = provider_settings(self.upstream, f"http://{self.name}-upstream:8080")
        self.ports = {"trove": trove_port, "upstream": upstream_port}
        self.admin_login, self.broker_login = secrets.token_urlsafe(24), secrets.token_urlsafe(32)

    def redact(self, text):
        """Text without the generated administrator password and client secret."""
        for value in (self.admin_login, self.broker_login):
            text = text.replace(value, "[redacted]")
        return text

    def record(self, name, passed, detail=""):
        self.results.append((name, passed))
        print(("PASS " if passed else "FAIL ") + name + (f": {self.redact(detail)}" if detail and not passed else ""), flush=True)

    def docker(self, *args, timeout=120, check=True, stdin=None, environment=None):
        """Run docker; values in `environment` reach it through its process environment, never its arguments."""
        return subprocess.run(["docker", *args], capture_output=True, text=True, timeout=timeout, check=check, input=stdin,
                              env={**os.environ, **environment} if environment else None)

    def start(self, role, port, *arguments, environment=(), mounts=()):
        name = f"{self.name}-{role}"
        # Recorded first, so that cleanup removes a container whose start failed or timed out.
        self.containers.append(name)
        options = ["run", "--detach", "--name", name, "--network", self.name, "--publish", f"127.0.0.1:{port}:8080",
                   "--env", f"KC_BOOTSTRAP_ADMIN_USERNAME={ADMIN_USER}", "--env", "KC_BOOTSTRAP_ADMIN_PASSWORD"]
        for item in environment:
            options += ["--env", item]
        for source, target in mounts:
            options += ["--mount", f"type=bind,source={source},target={target},readonly"]
        self.docker(*options, self.keycloak, "start-dev", *arguments, timeout=600,
                    environment={"KC_BOOTSTRAP_ADMIN_PASSWORD": self.admin_login})

    def wait(self, url, container):
        deadline = time.monotonic() + 240
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(url, timeout=3):
                    return
            except (OSError, urllib.error.URLError):
                if self.docker("inspect", "-f", "{{.State.Running}}", container).stdout.strip() != "true":
                    raise RuntimeError(f"{container} exited")
                time.sleep(1)
        raise RuntimeError(f"Keycloak did not answer at {url}")

    def setup(self):
        # Keycloak runs as an unprivileged user in the container; the realm file holds no secret.
        self.work.chmod(0o755)
        broker = f"{self.trove}/realms/trove/broker/{self.provider['alias']}/endpoint"
        realm = self.work / "upstream.json"
        realm.write_text(json.dumps(upstream_realm(self.provider, broker)))
        realm.chmod(0o644)
        self.docker("network", "create", self.name)
        self.network = True
        self.start("upstream", self.ports["upstream"], "--import-realm", environment=[f"KC_HOSTNAME={self.upstream}"],
                   mounts=[(realm, "/opt/keycloak/data/import/upstream.json")])
        self.start("trove", self.ports["trove"], environment=[f"KC_HOSTNAME={self.trove}", "KC_HTTP_RELATIVE_PATH=/auth",
                                                             "KC_VAULT=file", f"KC_VAULT_DIR={VAULT_DIR}"])
        self.wait(self.upstream + "/realms/upstream", f"{self.name}-upstream")
        self.wait(self.trove + "/realms/master", f"{self.name}-trove")
        # The vault file is written over standard input, readable only by Keycloak's user.
        self.docker("exec", "-i", f"{self.name}-trove", "bash", "-c",
                    f"umask 077 && cat > {VAULT_DIR}/{VAULT_FILE}", stdin=self.broker_login)
        upstream = {"base": self.upstream, "realm": "upstream"}
        client, = self.admin(f"clients?clientId={urllib.parse.quote(self.provider['config']['clientId'])}", **upstream)
        self.admin(f"clients/{client['id']}", "PUT", {**client, "secret": self.broker_login}, **upstream)
        for name in UPSTREAM_USERS:
            user, = self.admin(f"users?username={urllib.parse.quote(name)}&exact=true", **upstream)
            self.admin(f"users/{user['id']}/reset-password", "PUT",
                       {"type": "password", "value": f"fixture-{name}", "temporary": False}, **upstream)

    def import_realm(self, with_provider):
        environment = {"KEYCLOAK_URL": f"http://{self.name}-trove:8080/auth", "KEYCLOAK_USER": ADMIN_USER,
                       "KEYCLOAK_PASSWORD": self.admin_login, "KEYCLOAK_AVAILABILITYCHECK_ENABLED": "true",
                       "KEYCLOAK_AVAILABILITYCHECK_TIMEOUT": "120s", "IMPORT_FILES_LOCATIONS": "/config/*",
                       "IMPORT_VAR_SUBSTITUTION_ENABLED": "true", "SERVER_CLIENT_SECRET": "fixture-server-secret",
                       "WEB_URL": WEB_URL, **(self.settings if with_provider else {})}
        options = ["run", "--rm", "--name", f"{self.name}-import", "--network", self.name,
                   "--mount", f"type=bind,source={REALM},target=/config/00-realm.json,readonly"]
        for key, value in environment.items():
            options += ["--env", key if key == "KEYCLOAK_PASSWORD" else f"{key}={value}"]
        result = self.docker(*options, self.config_cli, timeout=600, check=False,
                             environment={"KEYCLOAK_PASSWORD": environment["KEYCLOAK_PASSWORD"]})
        self.imports.append(result.stdout + result.stderr)
        if result.returncode:
            print(self.redact(result.stdout[-4000:] + result.stderr[-4000:]), file=sys.stderr)
        return result.returncode == 0

    def admin(self, path, method="GET", body=None, base=None, realm="trove"):
        base = base or self.trove
        data = urllib.parse.urlencode({"grant_type": "password", "client_id": "admin-cli",
                                       "username": ADMIN_USER, "password": self.admin_login}).encode()
        with urllib.request.urlopen(f"{base}/realms/master/protocol/openid-connect/token", data, timeout=30) as response:
            token = json.load(response)["access_token"]
        request = urllib.request.Request(f"{base}/admin/realms/{realm}/{path}", method=method,
                                         data=None if body is None else json.dumps(body).encode(),
                                         headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            text = response.read()
            return json.loads(text) if text else None

    def authorization(self, client, redirect, **parameters):
        verifier = secrets.token_urlsafe(48)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        query = urllib.parse.urlencode({"client_id": client, "redirect_uri": redirect, "response_type": "code", "scope": "openid",
                                        "code_challenge": challenge, "code_challenge_method": "S256",
                                        "state": secrets.token_urlsafe(8), **parameters})
        return f"{self.trove}/realms/trove/protocol/openid-connect/auth?{query}", verifier

    def exchange(self, url, verifier, client, redirect):
        """Exchange the authorization code; return the token response."""
        code = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)["code"][0]
        data = urllib.parse.urlencode({"grant_type": "authorization_code", "client_id": client, "code": code,
                                       "redirect_uri": redirect, "code_verifier": verifier}).encode()
        with urllib.request.urlopen(f"{self.trove}/realms/trove/protocol/openid-connect/token", data, timeout=30) as response:
            return json.load(response)

    def first_page(self, client, redirect):
        return Browser().follow(self.authorization(client, redirect)[0])

    def sign_in(self, browser, client, redirect, username, login, at=None, **parameters):
        """Sign in with the password form that the authorization request leads to; return the tokens.

        With `at`, the authorization request must lead to a page or redirect that starts with it.
        """
        url, verifier = self.authorization(client, redirect, **parameters)
        url, page = browser.follow(url, until=redirect)
        if at and not url.startswith(at):
            raise RuntimeError(f"The sign-in did not reach {at}: {url}")
        if not url.startswith(redirect):
            action = Page(page).forms.get("kc-form-login")
            if not action:
                raise RuntimeError(f"No password form at {url}")
            data = urllib.parse.urlencode({"username": username, "password": login, "credentialId": ""}).encode()
            url, page = browser.follow(action.replace("&amp;", "&"), data, until=redirect)
        if not url.startswith(redirect):
            raise RuntimeError(f"No authorization code: {url.split('?')[0]} {visible_text(page)[:500]}")
        return self.exchange(url, verifier, client, redirect)

    def provider_sign_in(self, name, browser=None, **parameters):
        """Sign in to the dashboard through the identity provider; return the access token claims."""
        tokens = self.sign_in(browser or Browser(), "trove-web", WEB_REDIRECT, name, f"fixture-{name}", at=self.upstream,
                              **parameters)
        return token_claims(tokens["access_token"])

    def attempt(self, name, function):
        try:
            passed, detail = function()
        except (RuntimeError, OSError, KeyError, ValueError, StopIteration) as error:
            passed, detail = False, f"{type(error).__name__}: {error}"
        self.record(name, passed, detail)

    def login_form(self, client, redirect):
        url, page = self.first_page(client, redirect)
        return "kc-form-login" in Page(page).forms and url.startswith(self.trove), url

    def run(self):
        alias = self.provider["alias"]
        self.setup()

        self.record("import without an identity provider", self.import_realm(False))
        self.attempt("the realm has no identity provider", lambda: (self.admin("identity-provider/instances") == [], ""))
        for client, redirect in RESEARCHER_CLIENTS.items():
            self.attempt(f"{client} shows the password form without an identity provider",
                         lambda client=client, redirect=redirect: self.login_form(client, redirect))

        self.record("import with an identity provider", self.import_realm(True))
        self.record("import with an identity provider again", self.import_realm(True))
        self.attempt("the realm has the identity provider", lambda: (
            [item["alias"] for item in self.admin("identity-provider/instances")] == [alias], ""))
        self.attempt("account linking (idp_link) is disabled", lambda: (
            self.admin("authentication/required-actions/idp_link").get("enabled") is False, ""))

        def redirects(client, redirect):
            url, page = self.first_page(client, redirect)
            # The page is the identity provider's sign-in page, so the realm showed no password form.
            return url.startswith(self.upstream) and "kc-form-login" in Page(page).forms, url
        for client, redirect in RESEARCHER_CLIENTS.items():
            self.attempt(f"the {client} sign-in goes to the identity provider without a password form",
                         lambda client=client, redirect=redirect: redirects(client, redirect))

        def participant_page():
            url, page = self.first_page("trove-app", APP_REDIRECT)
            parsed = Page(page)
            return "kc-form-login" in parsed.forms and not any("/broker/" in link for link in parsed.links), url
        self.attempt("the participant app keeps the password form and offers no identity provider", participant_page)

        def administrator():
            claims = self.provider_sign_in(ADMINISTRATOR)
            roles = claims.get("roles", [])
            detail = json.dumps({"roles": roles, "identity_provider": claims.get("identity_provider")})
            return (PLATFORM_ADMIN_ROLE in roles and "trove-researcher" not in roles
                    and claims.get("identity_provider") == alias), detail
        self.attempt(f"a listed identity receives {PLATFORM_ADMIN_ROLE} and the identity_provider claim", administrator)

        def outsider():
            claims = self.provider_sign_in(OUTSIDER)
            roles = claims.get("roles", [])
            return (PLATFORM_ADMIN_ROLE not in roles and "trove-researcher" not in roles
                    and claims.get("identity_provider") == alias), str(roles)
        self.attempt(f"an unlisted identity receives neither {PLATFORM_ADMIN_ROLE} nor trove-researcher", outsider)

        session = Browser()

        def participant_token():
            self.admin("users", "POST", {"username": "local@example.org", "email": "local@example.org", "emailVerified": True,
                                         "firstName": "Local", "lastName": "Example", "enabled": True,
                                         "credentials": [{"type": "password", "value": "fixture-local", "temporary": False}]})
            local = self.admin("users?username=local@example.org&exact=true")[0]
            self.admin(f"users/{local['id']}/role-mappings/realm", "POST", [self.admin(f"roles/{PLATFORM_ADMIN_ROLE}")])
            tokens = self.sign_in(session, "trove-app", APP_REDIRECT, "local@example.org", "fixture-local")
            claims = token_claims(tokens["access_token"])
            roles = sorted(set(claims.get("roles", [])))
            return roles == ["trove-participant"] and "identity_provider" not in claims, str(roles)
        self.attempt("a participant app token holds only trove-participant", participant_token)

        # The dashboard continues the password session and then signs it out to sign in through the identity provider.
        dashboard = {}

        def local_session_enters_the_dashboard():
            dashboard.update(self.sign_in(session, "trove-web", WEB_REDIRECT, "", "", at=WEB_REDIRECT))
            claims = token_claims(dashboard["access_token"])
            return "identity_provider" not in claims, str(claims.get("identity_provider"))
        self.attempt("the dashboard continues a password session without the identity_provider claim",
                     local_session_enters_the_dashboard)

        def signed_out_session_signs_in_through_the_provider():
            data = urllib.parse.urlencode({"client_id": "trove-web", "id_token_hint": dashboard["id_token"],
                                           "post_logout_redirect_uri": WEB_URL + "/"}).encode()
            url, _ = session.follow(f"{self.trove}/realms/trove/protocol/openid-connect/logout", data, until=WEB_URL)
            if not url.startswith(WEB_URL):
                raise RuntimeError(f"The sign-out did not return to the dashboard: {url}")
            claims = self.provider_sign_in(ADMINISTRATOR, session)
            roles = claims.get("roles", [])
            return claims.get("identity_provider") == alias and PLATFORM_ADMIN_ROLE in roles, str(roles)
        self.attempt("after signing out, the same browser signs in through the identity provider",
                     signed_out_session_signs_in_through_the_provider)

        def prompt_login_is_refused():
            # A browser of its own, because the refused attempt changes the session's state in the browser.
            browser = Browser()
            self.sign_in(browser, "trove-app", APP_REDIRECT, "local@example.org", "fixture-local")
            try:
                self.provider_sign_in(ADMINISTRATOR, browser, prompt="login")
            except RuntimeError as error:
                return "already authenticated as different user" in str(error), str(error)[:300]
            return False, "prompt=login replaced the session of another user"
        self.attempt("Keycloak refuses prompt=login as another user of the session, so the dashboard signs out first",
                     prompt_login_is_refused)

        self.record("import without an identity provider after one", self.import_realm(False))
        self.attempt("the import removes the identity provider", lambda: (self.admin("identity-provider/instances") == [], ""))
        for client, redirect in RESEARCHER_CLIENTS.items():
            self.attempt(f"{client} shows the password form again",
                         lambda client=client, redirect=redirect: self.login_form(client, redirect))

        logs = self.docker("logs", f"{self.name}-trove", check=False)
        exposed = any(self.broker_login in text for text in [logs.stdout, logs.stderr, *self.imports])
        self.record("the client secret appears in no Keycloak or import log", not exposed)

        failed = [name for name, passed in self.results if not passed]
        print(f"{len(self.results) - len(failed)} passed, {len(failed)} failed", flush=True)
        return not failed

    def print_keycloak_log(self):
        """Print the end of the Trove Keycloak log, which holds fixture values only."""
        if f"{self.name}-trove" in self.containers:
            logs = self.docker("logs", "--tail", "80", f"{self.name}-trove", check=False)
            print("Trove Keycloak log:\n" + self.redact(logs.stdout + logs.stderr), file=sys.stderr, flush=True)

    def cleanup(self):
        for name in [*reversed(self.containers), f"{self.name}-import"]:
            self.docker("rm", "--force", "--volumes", name, check=False)
        if self.network:
            self.docker("network", "rm", self.name, check=False)


def free_ports(count):
    """Return distinct free loopback ports; each probe stays bound until all are chosen."""
    with contextlib.ExitStack() as stack:
        probes = [stack.enter_context(socket.socket()) for _ in range(count)]
        for probe in probes:
            probe.bind(("127.0.0.1", 0))
        return [probe.getsockname()[1] for probe in probes]


def main():
    with tempfile.TemporaryDirectory(prefix="trove-realm-check-") as directory:
        check = Check(Path(directory))
        passed = False
        try:
            passed = check.run()
            return 0 if passed else 1
        finally:
            if not passed:
                check.print_keycloak_log()
            check.cleanup()


if __name__ == "__main__":
    sys.exit(main())
