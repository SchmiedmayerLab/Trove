# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Import the participant and researcher realms with and without an identity provider and check sign-in.

Starts a Keycloak container for the Trove realms, with the theme of infrastructure/base/keycloak/theme
mounted like the deployment mounts it, and a second one as the upstream identity provider, both at the
image the deployment pins, and imports the realms of infrastructure/base/keycloak/realm with the pinned
keycloak-config-cli. A mail catcher receives the emails that the participant realm sends. The identity
provider settings are those that terraform/modules/identity-provider renders for its test values,
with the endpoints of the upstream container. Fixture credentials only.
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
REALMS = ROOT / "infrastructure/base/keycloak/realm"
REALM_FILES = ("participant-realm.json", "researcher-realm.json")
# The login and email theme of both realms, in the folder where Keycloak reads themes.
THEME = ROOT / "infrastructure/base/keycloak/theme"
THEME_NAME = "trove"
THEME_DIR = f"/opt/keycloak/themes/{THEME_NAME}"
# Receives the participant realm's emails over SMTP on port 1025 and lists them over HTTP on port 8025. Dependabot does
# not update this pin.
MAIL_CATCHER = "ghcr.io/axllent/mailpit:v1.29@sha256:757f22b56c1da03570afdb3d259effe5091018008a81bbedc8158cee7e16fdbc"
PARTICIPANT_REALM, RESEARCHER_REALM = "trove", "trove-researchers"
SETTINGS = ROOT / "terraform/modules/identity-provider/tests/identity-provider-settings.json"
# The administrator of both Keycloak containers. Its password and the client secret are generated for each run
# and never written to a file of this machine, passed as a command argument or printed.
ADMIN_USER = "fixture-admin"
WEB_URL = "http://localhost:5173"
WEB_REDIRECT = WEB_URL + "/callback"
APP_REDIRECT = "trove://callback"
# The researcher realm's clients that people sign in to, with a redirect address the realm registers for each.
RESEARCHER_CLIENTS = {"trove-web": WEB_REDIRECT, "trove-cli": "http://127.0.0.1:8765/oauth/callback",
                      "trove-draft-editor": "http://127.0.0.1:8765/oauth/callback"}
# The deployment reads the client secret from this file of Keycloak's vault: <realm>_<key>.
VAULT_FILE = f"{RESEARCHER_REALM}_identity-provider-client-secret"
# Keycloak reads the vault from this folder in its container, which must exist at start; the check writes the file
# over standard input.
VAULT_DIR = "/tmp"
# The import settings of the deployed keycloak-config-cli Job.
IMPORT_SETTINGS = {"IMPORT_FILES_LOCATIONS": "/config/*", "IMPORT_VAR_SUBSTITUTION_ENABLED": "true",
                   "IMPORT_MANAGED_GROUP": "no-delete"}
# The role that the administrators mapper grants.
PLATFORM_ADMIN_ROLE = "trove-platform-admin"
# Upstream accounts; the administrators mapper in SETTINGS lists admin1 and admin.two. The
# outsider matches admin.two only if Keycloak reads the dot as a pattern instead of literal text.
ADMINISTRATOR, OUTSIDER = "admin1", "adminxtwo"
# Accounts without names. The upstream realm releases no email_verified claim, except for the
# unverified account, whose attribute STATED_EMAIL_VERIFIED releases email_verified false.
RESEARCHER, UNVERIFIED = "researcher1", "researcher2"
# The upstream realm releases the identity claim preferred_username from the attribute ACCOUNT_NAME,
# which holds each account's username, except for the unclaimed account, for which the provider releases
# no identity claim.
UNCLAIMED = "researcher3"
NAMED_USERS = (ADMINISTRATOR, OUTSIDER)
UPSTREAM_USERS = (ADMINISTRATOR, OUTSIDER, RESEARCHER, UNVERIFIED, UNCLAIMED)
STATED_EMAIL_VERIFIED = "stated_email_verified"
ACCOUNT_NAME = "account_name"
# The account name that the provider releases for the researcher account after its first sign-in.
RENAMED = "Researcher1.Renamed"
# The upstream user profile: names are optional, so an account without names signs in without a profile page.
UPSTREAM_PROFILE = {
    "attributes": [
        {"name": "username", "displayName": "${username}",
         "validations": {"length": {"min": 3, "max": 255}, "username-prohibited-characters": {}, "up-username-not-idn-homograph": {}},
         "permissions": {"view": ["admin", "user"], "edit": ["admin", "user"]}},
        {"name": "email", "displayName": "${email}", "validations": {"email": {}, "length": {"max": 255}},
         "required": {"roles": ["user"]}, "permissions": {"view": ["admin", "user"], "edit": ["admin", "user"]}},
        *({"name": name, "displayName": "${" + name + "}", "permissions": {"view": ["admin", "user"], "edit": ["admin", "user"]}}
          for name in ("firstName", "lastName")),
    ],
    "unmanagedAttributePolicy": "ENABLED",
}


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
            # Release email_verified and preferred_username only for an account with the attribute; setup removes
            # the built-in mappers of the two claims.
            "protocolMappers": [{
                "name": name, "protocol": "openid-connect", "protocolMapper": "oidc-usermodel-attribute-mapper",
                "config": {"user.attribute": attribute, "claim.name": claim, "jsonType.label": kind,
                           "id.token.claim": "true", "access.token.claim": "true", "userinfo.token.claim": "true"},
            } for name, attribute, claim, kind in (
                ("stated email verification", STATED_EMAIL_VERIFIED, "email_verified", "boolean"),
                ("account name", ACCOUNT_NAME, "preferred_username", "String"))],
        }],
        "components": {"org.keycloak.userprofile.UserProfileProvider": [{
            "providerId": "declarative-user-profile", "config": {"kc.user.profile.config": [json.dumps(UPSTREAM_PROFILE)]},
        }]},
        "users": [{
            "username": name, "enabled": True, "email": f"{name}@example.edu", "emailVerified": True,
            **({"firstName": name.title(), "lastName": "Example"} if name in NAMED_USERS else {}),
            "attributes": {**({ACCOUNT_NAME: [name]} if name != UNCLAIMED else {}),
                           **({STATED_EMAIL_VERIFIED: ["false"]} if name == UNVERIFIED else {})},
        } for name in UPSTREAM_USERS],
    }


def visible_text(page):
    """Return the text of a page without scripts, styles and markup."""
    text = re.sub(r"<(script|style)\b.*?</\1>|<[^>]+>", " ", page or "", flags=re.DOTALL | re.IGNORECASE)
    return " ".join(html.unescape(text).split())


def api_claims(claims, client):
    """Whether an access token carries what the server reads: audience, subject, email, client and, for the dashboard, session."""
    audience = claims.get("aud")
    audiences = audience if isinstance(audience, list) else [audience]
    return ("trove-api" in audiences and bool(claims.get("sub")) and bool(claims.get("email")) and claims.get("azp") == client
            and (client != "trove-web" or bool(claims.get("sid"))))


def token_claims(token):
    payload = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))


class Page(html.parser.HTMLParser):
    """Forms and links of a Keycloak page."""

    def __init__(self, text):
        super().__init__()
        self.forms, self.links, self.stylesheets = {}, [], []
        self.feed(text or "")

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == "form" and attributes.get("id"):
            self.forms[attributes["id"]] = attributes.get("action", "")
        if tag == "a" and attributes.get("href"):
            self.links.append(attributes["href"])
        if tag == "link" and attributes.get("rel") == "stylesheet" and attributes.get("href"):
            self.stylesheets.append(attributes["href"])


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
        trove_port, upstream_port, mail_port = free_ports(3)
        self.mail = f"http://127.0.0.1:{mail_port}"
        self.trove = f"http://localhost:{trove_port}/auth"
        self.upstream = f"http://localhost:{upstream_port}"
        self.settings, self.provider = provider_settings(self.upstream, f"http://{self.name}-upstream:8080")
        self.ports = {"trove": trove_port, "upstream": upstream_port, "mail": mail_port}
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
        broker = f"{self.trove}/realms/{RESEARCHER_REALM}/broker/{self.provider['alias']}/endpoint"
        realm = self.work / "upstream.json"
        realm.write_text(json.dumps(upstream_realm(self.provider, broker)))
        realm.chmod(0o644)
        self.docker("network", "create", self.name)
        self.network = True
        self.start("upstream", self.ports["upstream"], "--import-realm", environment=[f"KC_HOSTNAME={self.upstream}"],
                   mounts=[(realm, "/opt/keycloak/data/import/upstream.json")])
        self.start("trove", self.ports["trove"], environment=[f"KC_HOSTNAME={self.trove}", "KC_HTTP_RELATIVE_PATH=/auth",
                                                             "KC_VAULT=file", f"KC_VAULT_DIR={VAULT_DIR}"],
                   mounts=[(THEME, THEME_DIR)])
        self.containers.append(f"{self.name}-mail")
        self.docker("run", "--detach", "--name", f"{self.name}-mail", "--network", self.name,
                    "--publish", f"127.0.0.1:{self.ports['mail']}:8025", MAIL_CATCHER, timeout=600)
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
        # The built-in email and profile scopes release email_verified and preferred_username for every account;
        # without them, only the client's mappers do.
        scopes = {item["name"]: item for item in self.admin("client-scopes", **upstream)}
        for scope, claim in (("email", "email_verified"), ("profile", "preferred_username")):
            mapper, = [item for item in scopes[scope]["protocolMappers"] if item["config"].get("claim.name") == claim]
            self.admin(f"client-scopes/{scopes[scope]['id']}/protocol-mappers/models/{mapper['id']}", "DELETE", **upstream)

    def rename_upstream(self, name, account_name):
        """Change the account name that the provider releases for an upstream account; None releases no name."""
        upstream = {"base": self.upstream, "realm": "upstream"}
        user, = self.admin(f"users?username={urllib.parse.quote(name)}&exact=true", **upstream)
        user = self.admin(f"users/{user['id']}", **upstream)
        attributes = {key: value for key, value in user.get("attributes", {}).items() if key != ACCOUNT_NAME}
        if account_name is not None:
            attributes[ACCOUNT_NAME] = [account_name]
        self.admin(f"users/{user['id']}", "PUT", {**user, "attributes": attributes}, **upstream)

    def import_realm(self, with_provider):
        environment = {"KEYCLOAK_URL": f"http://{self.name}-trove:8080/auth", "KEYCLOAK_USER": ADMIN_USER,
                       "KEYCLOAK_PASSWORD": self.admin_login, "KEYCLOAK_AVAILABILITYCHECK_ENABLED": "true",
                       "KEYCLOAK_AVAILABILITYCHECK_TIMEOUT": "120s", **IMPORT_SETTINGS,
                       "SERVER_CLIENT_SECRET": "fixture-server-secret",
                       "WEB_URL": WEB_URL, **(self.settings if with_provider else {})}
        options = ["run", "--rm", "--name", f"{self.name}-import", "--network", self.name]
        for name in REALM_FILES:
            options += ["--mount", f"type=bind,source={REALMS / name},target=/config/{name},readonly"]
        for key, value in environment.items():
            options += ["--env", key if key == "KEYCLOAK_PASSWORD" else f"{key}={value}"]
        result = self.docker(*options, self.config_cli, timeout=600, check=False,
                             environment={"KEYCLOAK_PASSWORD": environment["KEYCLOAK_PASSWORD"]})
        self.imports.append(result.stdout + result.stderr)
        if result.returncode:
            print(self.redact(result.stdout[-4000:] + result.stderr[-4000:]), file=sys.stderr)
        return result.returncode == 0

    def admin(self, path, method="GET", body=None, base=None, realm=RESEARCHER_REALM):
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

    def server_info(self):
        data = urllib.parse.urlencode({"grant_type": "password", "client_id": "admin-cli",
                                       "username": ADMIN_USER, "password": self.admin_login}).encode()
        with urllib.request.urlopen(f"{self.trove}/realms/master/protocol/openid-connect/token", data, timeout=30) as response:
            token = json.load(response)["access_token"]
        request = urllib.request.Request(f"{self.trove}/admin/serverinfo", headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)

    def themed(self, realm):
        """Whether both realms name the trove login and email theme and keep Keycloak's account console."""
        representation = self.admin("", realm=realm)
        settings = {key: representation.get(key) for key in ("loginTheme", "emailTheme", "accountTheme", "displayName")}
        return settings == {"loginTheme": THEME_NAME, "emailTheme": THEME_NAME, "accountTheme": None,
                            "displayName": "Trove"}, json.dumps(settings)

    def serves_theme(self, client, redirect, realm):
        """Whether a sign-in page links the theme's stylesheets and Keycloak serves them as committed."""
        url, page = self.first_page(client, redirect, realm)
        stylesheets = Page(page).stylesheets
        expected = [f"/login/{THEME_NAME}/css/{name}" for name in ("tokens.css", "trove.css")]
        if [urllib.parse.urlparse(link).path.rsplit("/resources/", 1)[-1].split("/", 1)[-1] for link in stylesheets] \
                != [path.lstrip("/") for path in expected]:
            return False, f"{url.split('?')[0]} {stylesheets}"
        for link, path in zip(stylesheets, expected):
            with urllib.request.urlopen(urllib.parse.urljoin(url, link), timeout=30) as response:
                if response.read() != (THEME / "login/resources/css" / path.rsplit("/", 1)[-1]).read_bytes():
                    return False, f"{link} differs from the committed file"
        return True, ""

    def reset_email(self):
        """Request a password reset for a participant account; return the subject, HTML and plain text of the email."""
        address = "reset-participant@example.org"
        realm = self.admin("", realm=PARTICIPANT_REALM)
        self.admin("", "PUT", {**realm, "smtpServer": {"host": f"{self.name}-mail", "port": "1025",
                                                       "from": "no-reply@trove.example.org", "fromDisplayName": "Trove"}},
                   realm=PARTICIPANT_REALM)
        self.admin("users", "POST", {"username": address, "email": address, "emailVerified": True, "enabled": True},
                   realm=PARTICIPANT_REALM)
        browser = Browser()
        url, page = browser.follow(f"{self.trove}/realms/{PARTICIPANT_REALM}/login-actions/reset-credentials?client_id=trove-app")
        action = Page(page).forms.get("kc-reset-password-form")
        if not action:
            raise RuntimeError(f"No password reset form at {url.split('?')[0]}")
        url, page = browser.follow(urllib.parse.urljoin(url, action), urllib.parse.urlencode({"username": address}).encode())
        if page is None or page.startswith("HTTP ") or "kc-reset-password-form" in Page(page).forms:
            raise RuntimeError(f"Keycloak did not accept the password reset at {url.split('?')[0]}")
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            with urllib.request.urlopen(f"{self.mail}/api/v1/messages", timeout=30) as response:
                found = [item for item in json.load(response)["messages"] if address in [to["Address"] for to in item["To"]]]
            if found:
                with urllib.request.urlopen(f"{self.mail}/api/v1/message/{found[0]['ID']}", timeout=30) as response:
                    message = json.load(response)
                return message["Subject"], message["HTML"], message["Text"]
            time.sleep(1)
        raise RuntimeError("No password reset email arrived")

    def themed_email(self):
        """Whether the reset email has the Trove layout and texts in its HTML part, the same link in both parts, and no secret."""
        subject, html_part, text = self.reset_email()
        light = re.search(r"<#assign light = \{([^}]*)\}>", (THEME / "email/html/palette.ftl").read_text())
        if not light:
            raise RuntimeError("palette.ftl has no light palette")
        colors = dict(re.findall(r'"(\w+)": "(#[0-9a-f]{6})"', light.group(1)))
        links = re.findall(r'<a class="button" href="([^"]+)"', html_part)
        text_links = re.findall(r"https?://\S+", text)
        checks = {
            "subject": subject == "Reset your password",
            "layout": 'class="brand"' in html_part and '<td class="realm">Trove</td>' in html_part
                      and all(colors[name] in html_part for name in ("background", "brand", "button", "buttonText")),
            "button": len(links) == 1 and links[0].startswith(f"{self.trove}/realms/{PARTICIPANT_REALM}/login-actions/action-token?"),
            "text": "password of your Trove account" in text and "<" not in text,
            "same link": len(text_links) == 1 and [html.unescape(link) for link in links] == text_links,
            "no secret": not any(value in part for value in (self.admin_login, self.broker_login, "fixture-server-secret")
                                 for part in (html_part, text)),
        }
        return all(checks.values()), json.dumps({name: passed for name, passed in checks.items() if not passed})

    def authorization(self, client, redirect, realm=RESEARCHER_REALM, **parameters):
        verifier = secrets.token_urlsafe(48)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        query = urllib.parse.urlencode({"client_id": client, "redirect_uri": redirect, "response_type": "code", "scope": "openid",
                                        "code_challenge": challenge, "code_challenge_method": "S256",
                                        "state": secrets.token_urlsafe(8), **parameters})
        return f"{self.trove}/realms/{realm}/protocol/openid-connect/auth?{query}", verifier

    def exchange(self, url, verifier, client, redirect, realm):
        """Exchange the authorization code; return the token response."""
        code = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)["code"][0]
        data = urllib.parse.urlencode({"grant_type": "authorization_code", "client_id": client, "code": code,
                                       "redirect_uri": redirect, "code_verifier": verifier}).encode()
        with urllib.request.urlopen(f"{self.trove}/realms/{realm}/protocol/openid-connect/token", data, timeout=30) as response:
            return json.load(response)

    def first_page(self, client, redirect, realm=RESEARCHER_REALM):
        return Browser().follow(self.authorization(client, redirect, realm)[0])

    def sign_in(self, browser, client, redirect, username, login, at=None, realm=RESEARCHER_REALM, **parameters):
        """Sign in with the password form that the authorization request leads to; return the tokens.

        With `at`, the authorization request must lead to a page or redirect that starts with it.
        """
        url, verifier = self.authorization(client, redirect, realm, **parameters)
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
        return self.exchange(url, verifier, client, redirect, realm)

    def provider_sign_in(self, name, browser=None, **parameters):
        """Sign in to the dashboard through the identity provider; return the access token claims."""
        tokens = self.sign_in(browser or Browser(), "trove-web", WEB_REDIRECT, name, f"fixture-{name}", at=self.upstream,
                              **parameters)
        return token_claims(tokens["access_token"])

    def account(self, username):
        """The researcher realm's account with a username."""
        account, = self.admin(f"users?username={urllib.parse.quote(username)}&exact=true")
        return account

    def account_api(self, token, body=None):
        """Read or update the signed-in account through Keycloak's account API; return the status and the body."""
        request = urllib.request.Request(f"{self.trove}/realms/{RESEARCHER_REALM}/account/", method="GET" if body is None else "POST",
                                         data=None if body is None else json.dumps(body).encode(),
                                         headers={"Authorization": f"Bearer {token}", "Accept": "application/json",
                                                  "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                text = response.read()
                return response.status, json.loads(text) if text else None
        except urllib.error.HTTPError as error:
            return error.code, error.read().decode(errors="replace")

    def attempt(self, name, function):
        try:
            passed, detail = function()
        except (RuntimeError, OSError, KeyError, ValueError, StopIteration) as error:
            passed, detail = False, f"{type(error).__name__}: {error}"
        self.record(name, passed, detail)

    def login_form(self, client, redirect, realm=RESEARCHER_REALM):
        url, page = self.first_page(client, redirect, realm)
        return "kc-form-login" in Page(page).forms and url.startswith(self.trove), url

    def direct_grant_issued(self, client, username, login, realm=RESEARCHER_REALM):
        """Whether the token endpoint issues tokens for a username and password."""
        data = urllib.parse.urlencode({"grant_type": "password", "client_id": client, "username": username,
                                       "password": login}).encode()
        try:
            with urllib.request.urlopen(f"{self.trove}/realms/{realm}/protocol/openid-connect/token", data, timeout=30) as response:
                return "access_token" in json.load(response)
        except urllib.error.HTTPError:
            return False

    def offers_form(self, action, form, realm=RESEARCHER_REALM, client="trove-web", redirect=WEB_REDIRECT):
        """Whether a realm shows the registration or password reset form to a client that starts it directly."""
        if action == "registration":
            query = urllib.parse.urlencode({"client_id": client, "response_type": "code", "scope": "openid", "redirect_uri": redirect})
            url = f"{self.trove}/realms/{realm}/protocol/openid-connect/registrations?{query}"
        else:
            url = f"{self.trove}/realms/{realm}/login-actions/{action}?client_id={urllib.parse.quote(client)}"
        return form in Page(Browser().follow(url)[1]).forms

    def registration_offered(self, client, redirect, realm):
        """Whether the sign-in page of a client links to Keycloak's registration."""
        url, page = self.first_page(client, redirect, realm)
        return any("/login-actions/registration" in link for link in Page(page).links), url

    def run(self):
        alias = self.provider["alias"]
        self.setup()

        self.record("import without an identity provider", self.import_realm(False))
        self.attempt("Keycloak reads the mounted trove theme as a login and an email theme", lambda: (
            all(THEME_NAME in {theme["name"] for theme in self.server_info()["themes"][kind]} for kind in ("login", "email")), ""))
        for realm in (PARTICIPANT_REALM, RESEARCHER_REALM):
            self.attempt(f"the realm {realm} names the trove login and email theme and keeps the default account console",
                         lambda realm=realm: self.themed(realm))
        for client, redirect, realm in (("trove-app", APP_REDIRECT, PARTICIPANT_REALM), ("trove-web", WEB_REDIRECT, RESEARCHER_REALM)):
            self.attempt(f"the {realm} sign-in page uses the stylesheets of the mounted theme",
                         lambda client=client, redirect=redirect, realm=realm: self.serves_theme(client, redirect, realm))
        self.attempt("a password reset email has the Trove layout in HTML, the same link in plain text and no secret",
                     self.themed_email)
        self.attempt("the researcher realm has no identity provider", lambda: (self.admin("identity-provider/instances") == [], ""))
        for client, redirect in RESEARCHER_CLIENTS.items():
            self.attempt(f"{client} shows the password form without an identity provider",
                         lambda client=client, redirect=redirect: self.login_form(client, redirect))
        self.attempt("the researcher realm offers no registration", lambda: (
            not self.registration_offered("trove-web", WEB_REDIRECT, RESEARCHER_REALM)[0], ""))

        # A local account and a group that an operator created before the provider was configured.
        local = ("local-researcher@example.org", "fixture-local-researcher")
        self.admin("users", "POST", {"username": local[0], "email": local[0], "emailVerified": True, "firstName": "Local",
                                     "lastName": "Researcher", "enabled": True,
                                     "credentials": [{"type": "password", "value": local[1], "temporary": False}]})
        self.admin("groups", "POST", {"name": "operator-group"})
        local_session = Browser()
        self.attempt("a local researcher account signs in to the dashboard without an identity provider", lambda: (
            api_claims(token_claims(self.sign_in(local_session, "trove-web", WEB_REDIRECT, *local)["access_token"]), "trove-web"),
            ""))
        self.attempt("admin-cli issues no token for a password in the researcher realm", lambda: (
            not self.direct_grant_issued("admin-cli", *local), ""))

        self.record("import with an identity provider", self.import_realm(True))
        self.record("import with an identity provider again", self.import_realm(True))
        self.attempt("the researcher realm has the identity provider", lambda: (
            [item["alias"] for item in self.admin("identity-provider/instances")] == [alias], ""))
        self.attempt("the participant realm has no identity provider", lambda: (
            self.admin("identity-provider/instances", realm=PARTICIPANT_REALM) == [], ""))
        self.attempt("a group that the realm does not define stays after the import", lambda: (
            "operator-group" in [group["name"] for group in self.admin("groups")], ""))
        self.attempt("no required action lets an account set a password", lambda: (
            self.admin("authentication/required-actions/UPDATE_PASSWORD")["enabled"] is False, ""))
        self.attempt("the import disables the built-in verification action", lambda: (
            self.admin("authentication/required-actions/VERIFY_EMAIL")["enabled"] is False, ""))
        self.attempt("account linking (idp_link) is disabled", lambda: (
            self.admin("authentication/required-actions/idp_link")["enabled"] is False, ""))
        self.attempt("registration and password reset are refused, while the participant realm offers both", lambda: (
            not self.offers_form("registration", "kc-register-form")
            and not self.offers_form("reset-credentials", "kc-reset-password-form")
            and self.offers_form("registration", "kc-register-form", PARTICIPANT_REALM, "trove-app", APP_REDIRECT)
            and self.offers_form("reset-credentials", "kc-reset-password-form", PARTICIPANT_REALM, "trove-app", APP_REDIRECT),
            ""))
        self.attempt("admin-cli still issues no token for a password", lambda: (not self.direct_grant_issued("admin-cli", *local), ""))

        def local_session_continues():
            url, _ = local_session.follow(self.authorization("trove-web", WEB_REDIRECT)[0], until=WEB_REDIRECT)
            return url.startswith(WEB_REDIRECT), url.split("?")[0]
        self.attempt("an existing session of a local account continues after the provider is configured",
                     local_session_continues)

        def linking_refusals():
            """Keycloak's logged refusals of the client-initiated link endpoint."""
            logs = self.docker("logs", f"{self.name}-trove", check=False)
            return len(re.findall(r'type="CLIENT_INITIATED_ACCOUNT_LINKING_ERROR".*error="not_allowed"', logs.stdout + logs.stderr))

        def legacy_link_refused():
            # The client-initiated link endpoint, older than the idp_link action, links nothing for a local session:
            # Keycloak 26.8 refuses it outright and logs the refusal. A link would redirect to the provider instead and
            # log no refusal, so the check fails if the endpoint starts linking again.
            before = linking_refusals()
            tokens = self.sign_in(local_session, "trove-web", WEB_REDIRECT, *local)
            session = token_claims(tokens["access_token"])["sid"]
            nonce = secrets.token_urlsafe(16)
            digest = hashlib.sha256((nonce + session + "trove-web" + alias).encode()).digest()
            query = urllib.parse.urlencode({"client_id": "trove-web", "redirect_uri": WEB_REDIRECT, "nonce": nonce,
                                            "hash": base64.urlsafe_b64encode(digest).rstrip(b"=").decode()})
            url, _ = local_session.follow(f"{self.trove}/realms/{RESEARCHER_REALM}/broker/{alias}/link?{query}", until=self.upstream)
            user, = self.admin(f"users?username={urllib.parse.quote(local[0])}&exact=true")
            refused = linking_refusals() - before
            return (not url.startswith(self.upstream) and refused == 1
                    and self.admin(f"users/{user['id']}/federated-identity") == []), f"{url.split('?')[0]} refusals={refused}"
        self.attempt("the client-initiated link endpoint links no local account to the provider", legacy_link_refused)

        def deleting_the_account_ends_its_session():
            user, = self.admin(f"users?username={urllib.parse.quote(local[0])}&exact=true")
            self.admin(f"users/{user['id']}", "DELETE")
            url, _ = local_session.follow(self.authorization("trove-web", WEB_REDIRECT)[0], until=WEB_REDIRECT)
            return url.startswith(self.upstream), url.split("?")[0]
        self.attempt("deleting the local account ends its session, and the next sign-in goes to the provider",
                     deleting_the_account_ends_its_session)

        def redirects(client, redirect):
            url, page = self.first_page(client, redirect)
            # The page is the identity provider's sign-in page, so the realm showed no password form.
            return url.startswith(self.upstream) and "kc-form-login" in Page(page).forms, url
        for client, redirect in {**RESEARCHER_CLIENTS, "account-console": f"{self.trove}/realms/{RESEARCHER_REALM}/account/"}.items():
            self.attempt(f"the {client} sign-in goes to the identity provider without a password form",
                         lambda client=client, redirect=redirect: redirects(client, redirect))

        def participant_page():
            url, page = self.first_page("trove-app", APP_REDIRECT, PARTICIPANT_REALM)
            parsed = Page(page)
            return ("kc-form-login" in parsed.forms and not any("/broker/" in link for link in parsed.links)
                    and any("/login-actions/registration" in link for link in parsed.links)), url
        self.attempt("the participant app keeps the password form and registration and offers no identity provider",
                     participant_page)

        def participant_token():
            # A participant account with the administrator's email address; each realm holds its own accounts.
            self.admin("users", "POST", {"username": f"{ADMINISTRATOR}@example.edu", "email": f"{ADMINISTRATOR}@example.edu",
                                         "emailVerified": True, "firstName": "Local", "lastName": "Example", "enabled": True,
                                         "credentials": [{"type": "password", "value": "fixture-local", "temporary": False}]},
                       realm=PARTICIPANT_REALM)
            tokens = self.sign_in(Browser(), "trove-app", APP_REDIRECT, f"{ADMINISTRATOR}@example.edu", "fixture-local",
                                  realm=PARTICIPANT_REALM)
            claims = token_claims(tokens["access_token"])
            # The realm's default role is the composite that grants trove-participant.
            roles = sorted(set(claims.get("roles", [])) - {"default-roles-trove"})
            return (roles == ["trove-participant"] and claims["iss"] == f"{self.trove}/realms/{PARTICIPANT_REALM}"
                    and api_claims(claims, "trove-app")), str(roles)
        self.attempt("a participant app token comes from the participant realm and holds only trove-participant",
                     participant_token)
        # The same request that the researcher realm refuses succeeds with Keycloak's default admin-cli.
        self.attempt("admin-cli of the participant realm keeps its password grant", lambda: (
            self.direct_grant_issued("admin-cli", f"{ADMINISTRATOR}@example.edu", "fixture-local", PARTICIPANT_REALM), ""))

        def administrator():
            claims = self.provider_sign_in(ADMINISTRATOR)
            roles = claims.get("roles", [])
            detail = json.dumps({"roles": roles, "issuer": claims.get("iss")})
            return (PLATFORM_ADMIN_ROLE in roles and "trove-participant" not in roles
                    and claims["iss"] == f"{self.trove}/realms/{RESEARCHER_REALM}" and api_claims(claims, "trove-web")), detail
        self.attempt(f"a listed identity, also with a participant account of the same email address, receives "
                     f"{PLATFORM_ADMIN_ROLE} from the researcher realm", administrator)

        def named_identity():
            claims = self.provider_sign_in(ADMINISTRATOR)
            released = {key: claims.get(key) for key in ("preferred_username", "email_verified", "given_name", "family_name", "name")}
            return released == {"preferred_username": ADMINISTRATOR, "email_verified": True, "given_name": ADMINISTRATOR.title(),
                                "family_name": "Example", "name": f"{ADMINISTRATOR.title()} Example"}, json.dumps(released)
        self.attempt("a researcher token carries the identity claim, the verified email address and the provider's names",
                     named_identity)

        def first_sign_in_collides(username, email):
            # A local account of the researcher realm with the same username or email address as the provider's account:
            # the first sign-in fails in the researcher realm, after the provider's sign-in, and links nothing.
            self.admin("users", "POST", {"username": username, "email": email, "emailVerified": True, "firstName": "Local",
                                         "lastName": "Example", "enabled": True})
            local_account = self.account(username)
            try:
                try:
                    claims = self.provider_sign_in(OUTSIDER)
                    return False, f"signed in as {claims.get('preferred_username')!r}"
                except RuntimeError as error:
                    detail = str(error)
                links = self.admin(f"users/{local_account['id']}/federated-identity")
                created = [user for user in self.admin(f"users?search={urllib.parse.quote(OUTSIDER)}") if user["id"] != local_account["id"]]
                return (detail.startswith(f"No authorization code: {self.trove}/realms/{RESEARCHER_REALM}/")
                        and links == [] and created == []), f"{len(links)} {len(created)} {detail[:300]}"
            finally:
                self.admin(f"users/{local_account['id']}", "DELETE")
        self.attempt("a first sign-in fails and links nothing when a researcher account has the same email address",
                     lambda: first_sign_in_collides("colliding-email", f"{OUTSIDER}@example.edu"))
        self.attempt("a first sign-in fails and links nothing when a researcher account has the same username",
                     lambda: first_sign_in_collides(OUTSIDER, "colliding-username@example.org"))

        def outsider():
            claims = self.provider_sign_in(OUTSIDER)
            roles = claims.get("roles", [])
            return PLATFORM_ADMIN_ROLE not in roles, str(roles)
        self.attempt(f"an unlisted identity does not receive {PLATFORM_ADMIN_ROLE}", outsider)

        def signs_in_twice(name, verified, renamed=None):
            # Each sign-in starts at the provider and updates the account (syncMode FORCE). A verification or profile
            # step would stop it before the authorization code. With renamed, the provider releases that account name
            # at the second sign-in, which the same account then holds in lowercase.
            details, identity = [], None
            for account_name in (name, renamed or name):
                if account_name != name:
                    self.rename_upstream(name, account_name)
                claims = self.provider_sign_in(name)
                account = self.account(account_name.lower())
                links = [(link["identityProvider"], link["userId"]) for link in self.admin(f"users/{account['id']}/federated-identity")]
                identity = identity or (account["id"], links)
                details.append({"id": account["id"], "links": links, "username": account["username"],
                                "verified": account["emailVerified"], "actions": account.get("requiredActions"),
                                "claims": {key: claims.get(key) for key in ("preferred_username", "email_verified", "name")}})
                if not (api_claims(claims, "trove-web") and (account["id"], links) == identity and len(links) == 1
                        and account["username"] == account_name.lower() and account["emailVerified"] is verified
                        and not account.get("requiredActions") and claims.get("preferred_username") == account_name.lower()
                        and claims.get("email_verified") is verified
                        and not {"given_name", "family_name", "name"} & set(claims)):
                    return False, json.dumps(details)
            return True, ""
        self.attempt("an account whose provider releases no email_verified claim and no name signs in twice without a "
                     "verification step, with a verified email address and the identity claim as username, also after "
                     "the provider renames it", lambda: signs_in_twice(RESEARCHER, True, RENAMED))
        self.attempt("an account whose provider states an unverified email address signs in twice without a verification step",
                     lambda: signs_in_twice(UNVERIFIED, False))

        def stored_verification_skipped():
            # An account can hold the action from before verifyEmail was off; the disabled built-in action skips it.
            account = self.account(UNVERIFIED)
            self.admin(f"users/{account['id']}", "PUT", {**account, "requiredActions": ["VERIFY_EMAIL"], "emailVerified": False})
            claims = self.provider_sign_in(UNVERIFIED)
            account = self.account(UNVERIFIED)
            return (api_claims(claims, "trove-web") and account["requiredActions"] == ["VERIFY_EMAIL"]
                    and account["emailVerified"] is False), json.dumps(account.get("requiredActions"))
        self.attempt("an account with a stored verification action and an unverified email address signs in without a "
                     "verification step", stored_verification_skipped)

        def unclaimed_refused():
            # The username mapper has no fallback: without the identity claim, the first sign-in fails in the researcher
            # realm, after the provider's sign-in, and creates no account.
            try:
                claims = self.provider_sign_in(UNCLAIMED)
                return False, f"signed in as {claims.get('preferred_username')!r}"
            except RuntimeError as error:
                detail = str(error)
            created = self.admin(f"users?email={urllib.parse.quote(UNCLAIMED)}%40example.edu&exact=true")
            return (detail.startswith(f"No authorization code: {self.trove}/realms/{RESEARCHER_REALM}/")
                    and created == []), f"{len(created)} {detail[:300]}"
        self.attempt("the first sign-in of an account without the identity claim fails in the researcher realm and creates "
                     "no account", unclaimed_refused)

        def claim_disappears():
            # A later sign-in without the claim keeps the account and its link and empties its username; the next sign-in
            # with the claim sets the username again.
            def links(account):
                return [(link["identityProvider"], link["userId"]) for link in self.admin(f"users/{account['id']}/federated-identity")]
            account = self.account(RENAMED.lower())
            identity = (account["id"], links(account))
            details, restored = [], True
            try:
                for account_name in (None, RENAMED):
                    restored = False
                    self.rename_upstream(RESEARCHER, account_name)
                    restored = account_name is not None
                    claims = self.provider_sign_in(RESEARCHER)
                    account = self.admin(f"users/{identity[0]}")
                    expected = "" if account_name is None else account_name.lower()
                    details.append({"username": account["username"], "claim": claims.get("preferred_username"),
                                    "links": links(account)})
                    if not ((account["id"], links(account)) == identity and len(identity[1]) == 1
                            and account["username"] == expected and claims.get("preferred_username") == expected):
                        return False, json.dumps(details)
                return True, ""
            finally:
                if not restored:
                    # Restore the name for the later checks.
                    self.rename_upstream(RESEARCHER, RENAMED)
                    with contextlib.suppress(RuntimeError, OSError):
                        self.provider_sign_in(RESEARCHER)
        self.attempt("a later sign-in without the identity claim keeps the account with an empty username, and the next "
                     "sign-in with the claim sets it again", claim_disappears)

        def username_change_refused():
            browser = Browser()
            self.provider_sign_in(RESEARCHER, browser)
            # The session continues for the account console, whose token the account API accepts.
            console = f"{self.trove}/realms/{RESEARCHER_REALM}/account/"
            token = self.sign_in(browser, "account-console", console, RESEARCHER, "")["access_token"]
            status, representation = self.account_api(token)
            if status != 200:
                return False, f"{status} {str(representation)[:300]}"
            unchanged, _ = self.account_api(token, representation)
            changed, body = self.account_api(token, {**representation, "username": "someone-else"})
            return (unchanged == 204 and changed == 400 and "username" in str(body)
                    and self.account(RENAMED.lower())["username"] == RENAMED.lower()), f"{unchanged} {changed} {str(body)[:300]}"
        self.attempt("the account API refuses a username change and accepts the unchanged account", username_change_refused)

        def granted_role_removed():
            # An operator grants the role in the console; the mapper removes it at the next sign-in through the provider.
            account = self.account(OUTSIDER)
            role = self.admin(f"roles/{PLATFORM_ADMIN_ROLE}")
            self.admin(f"users/{account['id']}/role-mappings/realm", "POST", [role])
            claims = self.provider_sign_in(OUTSIDER)
            stored = [item["name"] for item in self.admin(f"users/{account['id']}/role-mappings/realm")]
            return (PLATFORM_ADMIN_ROLE not in claims.get("roles", []) and PLATFORM_ADMIN_ROLE not in stored
                    and api_claims(claims, "trove-web")), json.dumps({"token": claims.get("roles"), "stored": stored})
        self.attempt(f"the next sign-in of an unlisted identity removes {PLATFORM_ADMIN_ROLE} that an operator granted",
                     granted_role_removed)

        def no_offline_tokens():
            # A client without the offline_access scope either refuses the request as an invalid scope or issues an
            # ordinary refresh token, which ends with the session.
            details = {}
            # Keycloak creates the account console itself, with the offline_access scope.
            clients = {**RESEARCHER_CLIENTS, "argocd": WEB_URL + "/argo/auth/callback",
                       "account-console": f"{self.trove}/realms/{RESEARCHER_REALM}/account/"}
            for client, redirect in clients.items():
                url, _ = Browser().follow(self.authorization(client, redirect, scope="openid offline_access")[0], until=redirect)
                if url.startswith(redirect):
                    details[client] = urllib.parse.parse_qs(urllib.parse.urlparse(url).query).get("error", ["code"])[0]
                    continue
                try:
                    tokens = self.sign_in(Browser(), client, redirect, ADMINISTRATOR, f"fixture-{ADMINISTRATOR}", at=self.upstream,
                                          scope="openid offline_access")
                except urllib.error.HTTPError as error:
                    body = error.read().decode(errors="replace")
                    details[client] = "not allowed" if error.code == 400 and "offline" in body.lower() else f"HTTP {error.code}"
                    continue
                refresh = tokens.get("refresh_token")
                details[client] = token_claims(refresh).get("typ") if refresh else "no refresh token"
            # Without the offline_access role, a client with the scope refuses the code exchange or omits the offline token.
            return all(result in ("invalid_scope", "Refresh", "no refresh token", "not allowed") for result in details.values()), json.dumps(details)
        self.attempt("no researcher client issues an offline token", no_offline_tokens)

        def email_change_refused():
            # The provider owns the email address: the account API refuses a change by the account holder.
            browser = Browser()
            self.provider_sign_in(OUTSIDER, browser)
            # The session continues for the account console, whose token the account API accepts.
            console = f"{self.trove}/realms/{RESEARCHER_REALM}/account/"
            token = self.sign_in(browser, "account-console", console, OUTSIDER, "")["access_token"]
            status, representation = self.account_api(token)
            if status != 200:
                return False, f"{status} {str(representation)[:300]}"
            unchanged, _ = self.account_api(token, representation)
            changed, body = self.account_api(token, {**representation, "email": "someone-else@example.edu"})
            return (unchanged == 204 and changed == 400 and "email" in str(body)
                    and self.account(OUTSIDER)["email"] == f"{OUTSIDER}@example.edu"), f"{unchanged} {changed} {str(body)[:300]}"
        self.attempt("the account API refuses an email change and accepts the unchanged account", email_change_refused)

        def provider_accounts_only():
            users = [user for user in self.admin("users") if not user["username"].startswith("service-account-")]
            linked = [self.admin(f"users/{user['id']}/federated-identity") for user in users]
            expected = [RENAMED.lower() if name == RESEARCHER else name for name in UPSTREAM_USERS if name != UNCLAIMED]
            return (sorted(user["username"] for user in users) == sorted(expected)
                    and all([link["identityProvider"] for link in links] == [alias] for links in linked)), str(len(users))
        self.attempt("every account of the researcher realm comes from the identity provider", provider_accounts_only)

        self.record("import without an identity provider after one", self.import_realm(False))
        self.attempt("the import removes the identity provider", lambda: (self.admin("identity-provider/instances") == [], ""))
        self.attempt("the import restores the built-in browser flow", lambda: (
            self.admin("")["browserFlow"] == "browser", self.admin("")["browserFlow"]))

        def remaining_flows():
            aliases = {flow["alias"] for flow in self.admin("authentication/flows")}
            remaining = sorted({"trove-researcher-sign-in", "trove-identity-provider-first-sign-in"} & aliases)
            return remaining == ["trove-identity-provider-first-sign-in"], str(remaining)
        self.attempt("the import removes the sign-in flow and keeps the unused first sign-in flow", remaining_flows)
        self.attempt("update-password is enabled again for local accounts", lambda: (
            self.admin("authentication/required-actions/UPDATE_PASSWORD")["enabled"] is True, ""))
        for client, redirect in RESEARCHER_CLIENTS.items():
            self.attempt(f"{client} shows the password form again",
                         lambda client=client, redirect=redirect: self.login_form(client, redirect))

        # A new site that sets the provider before its first synchronization creates the realm with it.
        self.attempt("the researcher realm is deleted", lambda: (self.admin("", "DELETE") is None, ""))
        self.record("import that creates the researcher realm with an identity provider", self.import_realm(True))

        def created_realm_signs_in():
            claims = self.provider_sign_in(ADMINISTRATOR)
            browser = self.admin("")["browserFlow"]
            return (browser == self.settings["RESEARCHER_SIGN_IN_FLOW"] and PLATFORM_ADMIN_ROLE in claims.get("roles", [])
                    and api_claims(claims, "trove-web")), browser
        self.attempt("the created realm signs in through the identity provider", created_realm_signs_in)
        self.attempt("the created researcher realm names the trove login and email theme", lambda: self.themed(RESEARCHER_REALM))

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
