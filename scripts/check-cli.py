#!/usr/bin/env python3
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Exercise the built CLI against the local CI stack and its disposable realm."""

import argparse
import base64
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import html
import io
import json
import os
from pathlib import Path
import pty
import re
from secrets import token_bytes, token_urlsafe
import subprocess
import sys
import tarfile
import tempfile
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener
from uuid import UUID, uuid4
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[1]
SERVER = "http://127.0.0.1:8080/api/v0"
KEYCLOAK = "http://127.0.0.1:8180"
GROUP = "Schmiedmayer Lab"
BILINGUAL = ROOT / "TroveAPI/Tests/Fixtures/MultilingualQuestionnaires/bilingual-de.json"
CONSENT = '<toggle id="agree" expected-value="true">I agree.</toggle>'
PROFILE = "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-heart-rate"


class RefuseRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def run(binary, args, *, credential=b"", expected=0, error=None):
    result = subprocess.run(
        [binary, *args], input=credential, capture_output=True, timeout=150, check=False
    )
    # Subprocess diagnostics may contain supplied arguments. Never echo them.
    if result.returncode != expected:
        raise SystemExit(f"{' '.join(args[:2])}: unexpected CLI exit {result.returncode}, expected {expected}")
    if error is not None:
        if result.stdout or json.loads(result.stderr) != {"error": error}:
            raise SystemExit("Unexpected CLI error document or nonempty stdout")
    elif result.stderr:
        raise SystemExit("Unexpected CLI diagnostics")
    return result.stdout


def check_terminal_download(binary, args):
    """The archive's bytes must never reach a terminal."""
    controller, terminal = pty.openpty()
    try:
        result = subprocess.run(
            [binary, *args], stdin=subprocess.DEVNULL, stdout=terminal, stderr=subprocess.PIPE, timeout=150, check=False
        )
    finally:
        os.close(terminal)
        os.close(controller)
    if result.returncode != 64 or json.loads(result.stderr) != {"error": {"code": "terminal_output"}}:
        raise SystemExit("export download: expected a refusal to write to a terminal")


def request(http, url, *, token=None, method="GET", body=None, headers=None, expected=200):
    headers = dict(headers or {})
    if token:
        headers["Authorization"] = "Bearer " + token
    if isinstance(body, (dict, list)):
        headers["Content-Type"] = "application/json"
        body = json.dumps(body).encode()
    try:
        response = http.open(Request(url, data=body, headers=headers, method=method), timeout=150)
    except HTTPError as error:
        response = error
    with response:
        statuses = expected if isinstance(expected, tuple) else (expected,)
        if response.code not in statuses:
            raise SystemExit(f"{method} {urlsplit(url).path}: expected HTTP {expected}, received {response.code}")
        return response.headers, response.read() if response.code != 404 else b""


def login_token(http, username, password, *, realm="trove", client="trove-dev-cli"):
    form = urlencode(dict(grant_type="password", client_id=client, username=username, password=password))
    _, body = request(http, f"{KEYCLOAK}/realms/{realm}/protocol/openid-connect/token", method="POST",
                      body=form.encode(), headers={"Content-Type": "application/x-www-form-urlencoded"})
    return json.loads(body)["access_token"]


def delegated_token(http, username, password):
    """Sign in to the draft-editor client, which accepts only the authorization code flow."""
    callback = "http://127.0.0.1:8765/oauth/callback"
    verifier = token_urlsafe(32)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
    flow = f"{KEYCLOAK}/realms/trove/protocol/openid-connect"
    headers, page = request(http, flow + "/auth?" + urlencode({
        "client_id": "trove-draft-editor", "redirect_uri": callback, "response_type": "code", "scope": "openid",
        "state": uuid4().hex, "code_challenge": challenge, "code_challenge_method": "S256",
    }))
    form = re.search(r'action="([^"]+/login-actions/authenticate[^"]*)"', page.decode())
    if form is None:
        raise SystemExit("The draft-editor sign-in did not return the login form")
    action = urlsplit(html.unescape(form[1]))
    cookies = "; ".join(value.split(";", 1)[0] for value in headers.get_all("Set-Cookie", []))
    headers, _ = request(http, f"{KEYCLOAK}{action.path}?{action.query}", method="POST", expected=302,
                         body=urlencode({"username": username, "password": password}).encode(),
                         headers={"Content-Type": "application/x-www-form-urlencoded", "Cookie": cookies})
    if not headers["Location"].startswith(callback + "?"):
        raise SystemExit("The draft-editor sign-in did not return to its registered callback")
    [code] = parse_qs(urlsplit(headers["Location"]).query)["code"]
    _, body = request(http, flow + "/token", method="POST", headers={"Content-Type": "application/x-www-form-urlencoded"},
                      body=urlencode({"grant_type": "authorization_code", "client_id": "trove-draft-editor", "code": code,
                                      "redirect_uri": callback, "code_verifier": verifier}).encode())
    return json.loads(body)["access_token"]


@contextmanager
def reader_token(http):
    # Use the disposable realm's bootstrap fixture, leaving existing users and clients alone.
    env = dict(line.split("=", 1) for line in (ROOT / "TroveInfrastructure/docker/.env.example").read_text().splitlines()
               if line and not line.startswith("#") and "=" in line)

    def admin_token():
        return login_token(http, env["KEYCLOAK_ADMIN_USERNAME"], env["KEYCLOAK_ADMIN_PASSWORD"],
                           realm="master", client="admin-cli")

    admin = admin_token()
    realm = KEYCLOAK + "/admin/realms/trove"
    username = f"cli-smoke-{uuid4().hex}@example.com"
    password = token_urlsafe(32)
    headers, _ = request(http, realm + "/users", token=admin, method="POST", expected=201, body={
        "username": username, "email": username, "enabled": True, "emailVerified": True,
        "firstName": "Synthetic", "lastName": "Reader",
        "credentials": [{"type": "password", "value": password, "temporary": False}],
        "groups": [f"/{GROUP}/{role}" for role in ("admin", "principal-investigator", "audit-reader", "data-reader")],
    })
    user = realm + "/users/" + str(UUID(urlsplit(headers["Location"]).path.rsplit("/", 1)[-1]))
    try:
        _, role = request(http, realm + "/roles/trove-researcher", token=admin)
        request(http, user + "/role-mappings/realm", token=admin, method="POST",
                body=[json.loads(role)], expected=204)
        yield login_token(http, username, password)
    finally:
        request(http, user, token=admin_token(), method="DELETE", expected=204)


def check_audit(cli, api, study, token, author):
    path = f"/studies/{study}/audit-events"
    # The first read adds its own disclosure event. Compare at a fixed boundary.
    first = json.loads(cli("study", "audit", study, "--limit", "1", credential=token))
    if first["studyId"] != study or len(first["records"]) != 1 or first.get("nextBefore") != first["records"][0]["id"]:
        raise SystemExit("CLI study audit did not return a usable first cursor")
    before = first["nextBefore"]
    page = json.loads(cli("study", "audit", study, "--limit", "100", "--before", before, credential=token))
    direct = api(path + "?" + urlencode({"limit": 100, "before": before}), credential=token)
    if (page != direct or page["studyId"] != study or not page["records"] or page.get("nextBefore") is not None
            or any(record["id"] == before for record in page["records"])):
        raise SystemExit("CLI and direct study audit did not return the same nonempty continuation")
    created = page["records"][-1]
    payload = author.split(".")[1]
    claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
    if (created["action"] != "study.draft.created" or created["targetId"] != study or created["outcome"] != "succeeded"
            or created["actor"] != {"issuer": claims["iss"], "subject": claims["sub"]}
            or created.get("initiator") is not None):
        raise SystemExit("Study creation audit did not retain the verified author")


def create_ready_study(cli, group, directory, title, requirements=()):
    """Create a study with a consent and the facts a publication needs, and return its draft."""
    path = Path(directory) / "ready-study.json"
    path.write_text(json.dumps({"title": title, "sourceLanguage": "en", "icon": "heart"}))
    draft = json.loads(cli("study", "create", "--group", group, "--file", str(path)))
    path.write_text(json.dumps({
        "collectionRequirements": requirements,
        "consent": {"en-US": {"title": "Synthetic Consent", "content": CONSENT}},
        "readinessFacts": {
            "content": {"en": {
                "aims": "Verify study collection.",
                "population": "Adults using the participant app.",
                "procedures": "Collect two sample measurements.",
                "burden": "Two minutes.",
                "retention": "Delete measurements after the exercise.",
                "withdrawal": "Participants may withdraw in the app.",
                "concernRoute": "Contact the study coordinator.",
                "coverage": "The coordinator answers within two working days.",
                "coEnrollment": "Participants may join other studies.",
            }},
            "contacts": [{"name": "Study Coordinator", "role": "Coordinator", "email": "study@example.org"}],
        },
    }))
    return json.loads(cli("study", "edit", draft["id"], "--revision", draft["draftRevision"], "--file", str(path)))


def validate_publishable_study(cli, group, directory):
    draft = create_ready_study(cli, group, directory, "CLI collection parity", [{
        "profile": PROFILE, "sourceKind": "participant-app", "sourceTypeIdentifier": "HKQuantityTypeIdentifierHeartRate",
    }])
    study, revision = draft["id"], draft["draftRevision"]
    report = json.loads(cli("study", "validate", study, "--revision", revision))
    manifest = ROOT / "TroveInfrastructure/validator/manifest.json"
    validator = "sha256:" + hashlib.sha256(manifest.read_bytes()).hexdigest()
    if (report["draftRevision"] != revision or report["status"] != "valid" or report["blockers"]
            or report["questionnaires"] != [] or report["candidate"]["publicationRevision"] != 1
            or report["candidate"]["validatorIdentity"] != validator):
        raise SystemExit("Valid consent-only draft did not produce a publication candidate for its exact revision")
    return study, revision, str(UUID(report["candidate"]["id"]))


def enroll(api, study, participant):
    if api("/participant/profile", credential=participant, expected=(200, 404)) is None:
        api("/participant/profile", credential=participant, method="POST", expected=201, body={
            "firstName": "Alice", "lastName": "Participant", "gender": "preferNotToState",
            "dateOfBirth": "1990-01-01", "region": "US", "language": "en-US", "phoneNumber": "+16505550123",
        })
    return api(f"/participant/studies/{study}/enrollments", credential=participant,
               method="POST", body={}, expected=201)["id"]


def accept_consent(api, path, participant, review):
    """Accept the reviewed consent presentation of the enrollment at `path`."""
    boundary = "cli-smoke-" + uuid4().hex
    fields = (("presentation", json.dumps(review["presentation"]).encode(), "application/json"),
              ("reviewedRevision", b"1", "application/json"),
              ("consentData", b'{"toggles":{"agree":true}}', "application/json"),
              ("consentPDF", b"%PDF-1.4 Synthetic CLI smoke consent evidence", "application/pdf"))
    multipart = b"".join(
        f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\nContent-Type: {mime}\r\n\r\n'.encode()
        + content + b"\r\n" for name, content, mime in fields
    ) + f"--{boundary}--\r\n".encode()
    return api(path + "/consents", credential=participant, method="POST", body=multipart, expected=201, headers={
        "Content-Type": "multipart/form-data; boundary=" + boundary,
        "Idempotency-Key": str(uuid4()), "If-Match": review["enrollmentETag"],
    })


def publish_bilingual_study(cli, group, directory):
    """Publish a study with a questionnaire in two languages and return what check_publication compares."""
    draft = create_ready_study(cli, group, directory, "CLI bilingual publication")
    study = draft["id"]
    path = Path(directory) / "bilingual-study.json"
    # The FHIR Validator refuses a response that answers an example.org canonical.
    questionnaire = BILINGUAL.read_text(encoding="utf-8").replace("https://example.org/", "https://questionnaires.trove.test/")
    path.write_text(questionnaire, encoding="utf-8")
    component = json.loads(cli("questionnaire", "import", "--study", study, "--revision", draft["draftRevision"], "--file", str(path),
                               "--name", "Wellbeing", "--administration-language", "en-US", "--administration-language", "de"))
    for language in component["administrationLanguages"]:
        cli("study", "approve-language", study, "--component", component["id"], "--sha256", component["sha256"], "--language", language)
    path.write_text(json.dumps({
        "scheduleDefinition": {"type": "once", "pattern": {"type": "event", "event": {"type": "enrollment"}}},
        "completionPolicy": "anytime", "notification": False,
    }))
    revision = json.loads(cli("study", "get", study))["draftRevision"]
    cli("study", "schedule", "add", study, "--component", component["id"], "--revision", revision, "--file", str(path))
    revision = json.loads(cli("study", "get", study))["draftRevision"]
    candidate = json.loads(cli("study", "validate", study, "--revision", revision))["candidate"]
    publication = json.loads(cli("study", "publish", study, "--revision", revision, "--validation", candidate["id"]))
    return {"publication": publication, "draftRevision": revision, "bundleSha256": candidate["bundleSha256"],
            "questionnaire": questionnaire, "consent": CONSENT}


def check_publication(cli, api, http, participant, reader, recorded):
    """Compare a recorded publication with what the server returns, collects and exports."""
    publication = recorded["publication"]
    study = publication["studyId"]
    [instrument] = publication["instruments"]
    questionnaire = recorded["questionnaire"].encode()
    draft = json.loads(cli("study", "get", study))
    if (draft["draftRevision"] != recorded["draftRevision"]
            or [value["content"] for value in draft["consent"].values()] != [recorded["consent"]]):
        raise SystemExit("The draft revision or consent changed after the publication")
    if (cli("questionnaire", "export", "--study", study, "--component", instrument["componentId"]) != questionnaire
            or hashlib.sha256(questionnaire).hexdigest() != instrument["sha256"]):
        raise SystemExit("The stored questionnaire changed after the publication")
    # The candidate ID identifies the request, so a retry must not publish again.
    retry = json.loads(cli("study", "publish", study, "--revision", recorded["draftRevision"],
                           "--validation", publication["id"]))
    if retry != publication or api(f"/studies/{study}/published") != [publication]:
        raise SystemExit("A repeated publication request did not return the original publication")

    enrollment = f"/participant/enrollments/{enroll(api, study, participant)}"
    [locale] = draft["consent"]
    presentation = api(enrollment + "/consent-presentation?" + urlencode({"locale": locale}), credential=participant)
    # The study collects no measurements and has no enrollment period, so the server adds only the front matter.
    front_matter = f"---\ntitle: {draft['consent'][locale]['title']}\nversion: 1.0.0\n---\n"
    if presentation["markdown"] != front_matter + recorded["consent"]:
        raise SystemExit("The published consent differs from the authored text")
    _, archive = request(http, f"{SERVER}/participant/studies/{study}/{publication['revision']}/bundle", token=participant)
    if hashlib.sha256(archive).hexdigest() != recorded["bundleSha256"]:
        raise SystemExit("The published archive differs from the reviewed candidate")
    with ZipFile(io.BytesIO(archive)) as bundle:
        prefix = f"/questionnaire/{instrument['componentId'].lower()}+"
        published = {bundle.read(name) for name in bundle.namelist() if prefix in name}
    if published != {questionnaire}:
        raise SystemExit("The published archive does not hold the authored questionnaire")

    accept_consent(api, enrollment, participant, presentation)
    answers = answer_in_german(api, enrollment, participant, instrument["sha256"])
    check_export(cli, api, reader, publication, questionnaire, answers)


def answer_in_german(api, enrollment, participant, digest):
    """Complete the assigned questionnaire in German and return what the export must hold of the response."""
    [task] = api(enrollment + "/tasks", credential=participant)["items"]
    if task["sha256"] != digest or task["administrationLanguages"] != ["en-US", "de"]:
        raise SystemExit("The assigned task does not name the published questionnaire")
    # The assignment time comes from the server, so a clock difference to this host cannot refuse the session.
    started = task["assignedAt"]
    path = f"/participant/tasks/{task['id']}"
    session = api(path + "/session", credential=participant, method="POST", headers={"If-Match": f'"{task["version"]}"'},
                  body={"id": str(uuid4()), "language": "de", "startedAt": started})
    coffee = {"system": "urn:oid:2.25.249846150839427180313926152102489201273", "code": "coffee", "display": "Coffee"}
    answers = {
        "questionnaire": task["questionnaireCanonical"], "language": "de", "authored": started,
        "item": [{"linkId": "visited", "answer": [{"valueBoolean": True}]},
                 {"linkId": "drink", "answer": [{"valueCoding": coffee}]}],
    }
    response = json.dumps(answers | {
        "resourceType": "QuestionnaireResponse", "status": "completed",
        "meta": {"profile": ["https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire-response"]},
        "extension": [{
            "url": "http://hl7.org/fhir/StructureDefinition/questionnaireresponse-completionMode",
            "valueCodeableConcept": {"coding": [{
                "system": "http://terminology.hl7.org/CodeSystem/v3-ParticipationMode", "code": "ELECTRONIC",
            }]},
        }],
        "identifier": {"system": "https://responses.trove.test/id", "value": str(uuid4())},
        "subject": {"type": "Patient", "identifier": session["subjectIdentifier"]},
    }).encode()
    receipt = api(path + "/completion", credential=participant, method="POST", body=response, headers={
        "Content-Type": "application/octet-stream", "Idempotency-Key": str(uuid4()), "If-Match": f'"{session["id"]}"',
    })
    if (receipt["language"], receipt["questionnaireSHA256"], receipt["responseSHA256"]) != (
            "de", digest, hashlib.sha256(response).hexdigest()):
        raise SystemExit("The receipt does not identify the German response to the published questionnaire")
    return answers


def check_export(cli, api, reader, publication, questionnaire, answers):
    """Compare the study export with the published questionnaire and the accepted response."""
    study = publication["studyId"]
    export = json.loads(cli("export", "create", "--study", study, "--request-id", str(uuid4()), "--queue-only",
                            credential=reader))["id"]
    # The CLI polls every ten seconds while a worker prepares the archive. This request prepares it at once.
    api(f"/studies/{study}/exports/{export}/execution?background=false", credential=reader, method="POST")
    archive = cli("export", "download", export, "--study", study, credential=reader)
    with tarfile.open(fileobj=io.BytesIO(archive)) as files:
        members = {member.name: files.extractfile(member).read() for member in files if member.isfile()}
    [instrument] = publication["instruments"]
    name = f"/questionnaire-{publication['revision']}-{instrument['componentId'].lower()}.json"
    if [data for path, data in members.items() if path.endswith(name)] != [questionnaire]:
        raise SystemExit("The export does not hold the published questionnaire unchanged")
    responses = [json.loads(line) for path, data in members.items() if path.startswith("data/QuestionnaireResponse/")
                 for line in data.splitlines()]
    if [{key: response[key] for key in answers} for response in responses] != [answers]:
        raise SystemExit("The export does not hold the German response")


def admit_measurements(cli, api, study, revision, candidate, participant, assets):
    publication = json.loads(cli("study", "publish", study, "--revision", revision, "--validation", candidate))
    if UUID(publication["id"]) != UUID(candidate) or publication["studyId"] != study or publication["revision"] != 1:
        raise SystemExit("Study publication did not match the reviewed CLI candidate")
    path = f"/participant/enrollments/{enroll(api, study, participant)}"
    review = api(path + "/consent-presentation?locale=en-US", credential=participant)
    consent = accept_consent(api, path, participant, review)
    installation = str(uuid4())
    secret = base64.b64encode(token_bytes(32)).decode()
    registration = api("/participant/sources", credential=participant, method="POST", body={
        "registrationID": installation, "repositoryKind": "healthkit", "credentialBase64": secret,
    })
    identity = api(f"/participant/source-installations/{installation}/identity", credential=participant,
                   method="POST", body={"credentialBase64": secret})
    events = set()
    measurements = set()
    for _ in range(2):
        effective_at = datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        fixture = subprocess.run([
            sys.executable, "-B", str(ROOT / "TroveInfrastructure/validator/rekey_fixture.py"),
            "--assets", str(assets), "--recovered-identity-stdin", "--native-record-id", str(uuid4()),
            "--fixture", str(ROOT / "TroveServer/Tests/TroveServerTests/Resources/ImmutablePointEvent.json"),
            "--effective-at", effective_at, "--sequence", "0",
        ], input=json.dumps(identity).encode(), capture_output=True, timeout=30, check=False)
        if fixture.returncode:
            raise SystemExit("Pinned synthetic heart-rate fixture could not be keyed to the test source")
        outputs = [entry for entry in json.loads(fixture.stdout)["entry"]
                   if entry["resource"]["resourceType"] == "Observation"]
        if len(outputs) != 1:
            raise SystemExit("Synthetic heart-rate fixture must contain one Observation")
        observation = outputs[0]["resource"]
        measurements.add(measurement(observation))
        receipt = api(f'/participant/sources/{registration["source"]["id"]}/events', credential=participant,
                      method="POST", headers={"Trove-Source-Installation-ID": installation,
                                               "Trove-Source-Credential": secret}, body={
            "eventBase64": base64.b64encode(fixture.stdout).decode(),
            "targets": [{"consentId": consent["id"], "outputFullUrls": [outputs[0]["fullUrl"]]}],
        })
        if receipt["payloadSHA256"] != hashlib.sha256(fixture.stdout).hexdigest():
            raise SystemExit("Clinical admission did not acknowledge the exact synthetic fixture")
        events.add(UUID(receipt["eventId"]))
    if len(events) != 2 or len(measurements) != 2:
        raise SystemExit("Expected two independent synthetic heart-rate records")
    return measurements


def measurement(observation):
    instant = datetime.fromisoformat(observation["effectiveDateTime"].replace("Z", "+00:00"))
    return instant, observation["valueQuantity"]["value"]


def check_data(cli, study, token, measurements):
    before = None
    observed = set()
    for page_number in range(2):
        paging = ["--before", before] if before else []
        page = json.loads(cli("study", "data", study, "--limit", "1", *paging, credential=token))
        if page["studyId"] != study or page["versions"] != "current" or len(page["records"]) != 1:
            raise SystemExit("Study data did not return one authorized current record per page")
        record = page["records"][0]
        bundle = json.loads(base64.b64decode(record["bundleBase64"], validate=True))
        references = {entry["fullUrl"]: entry["resource"] for entry in bundle["entry"]}
        outputs = record["outputs"]
        if (bundle["resourceType"] != "Bundle" or bundle["type"] != "collection" or len(outputs) != 1
                or outputs[0]["isCurrent"] is not True or PROFILE not in outputs[0]["sourceProfiles"]):
            raise SystemExit("Study data lost the derived Bundle or its current heart-rate lineage")
        observation = references[outputs[0]["fullUrl"]]
        if observation["resourceType"] != "Observation":
            raise SystemExit("Study data output does not reference a derived Observation")
        observed.add(measurement(observation))
        before = page.get("nextBefore")
        if (page_number == 0) != (before is not None):
            raise SystemExit("Study data returned an unexpected cursor boundary")
        if before is not None:
            UUID(before)
    if observed != measurements:
        raise SystemExit("Study data cursor did not deliver both admitted heart-rate measurements")


def check_delegation(cli, study, group, delegated, directory):
    """A delegated client performs only what its grant allows, and only while the grant is active."""
    forbidden = {"expected": 11, "error": {"code": "forbidden", "httpStatus": 403}}
    grant = json.loads(cli("delegation", "create", "--study", study, "--client", "trove-draft-editor",
                           "--preset", "inspectStudy", "--expires-in-minutes", "10"))
    if UUID(grant["studyId"]) != UUID(study) or grant["operations"] != ["inspect"] or grant.get("revokedAt") is not None:
        raise SystemExit("Delegation create did not return the requested grant")
    listed = json.loads(cli("delegation", "list", "--study", study))
    if grant["id"] not in [item["id"] for item in listed["items"]]:
        raise SystemExit("Delegation list did not include the new grant")

    draft = json.loads(cli("study", "get", study))
    if json.loads(cli("study", "get", study, "--delegation", grant["id"], credential=delegated)) != draft:
        raise SystemExit("The delegated client and the researcher read different drafts")
    cli("study", "get", study, credential=delegated, **forbidden)
    patch = Path(directory) / "delegated.json"
    patch.write_text(json.dumps({"icon": "star"}))
    cli("study", "edit", study, "--delegation", grant["id"], "--revision", draft["draftRevision"],
        "--file", str(patch), credential=delegated, **forbidden)
    for arguments in (
        ("study", "participants", study), ("study", "tasks", study), ("study", "data", study), ("study", "omissions", study),
        ("study", "audit", study), ("study", "lifecycle", study),
        ("study", "recording", study, str(uuid4()), "--output", str(Path(directory) / "delegated-recording")),
        ("study", "publish", study, "--revision", draft["draftRevision"], "--validation", str(uuid4())),
        ("delegation", "list", "--study", study),
        ("inference", "routes", "--group", group), ("inference", "get", str(uuid4()), "--group", group),
    ):
        cli(*arguments, credential=delegated, **forbidden)

    revoked = json.loads(cli("delegation", "revoke", grant["id"], "--study", study))
    if revoked["id"] != grant["id"] or not revoked["revokedAt"]:
        raise SystemExit("Delegation revoke did not record the revocation")
    cli("study", "get", study, "--delegation", grant["id"], credential=delegated, **forbidden)
    if json.loads(cli("study", "get", study)) != draft:
        raise SystemExit("A refused delegated command changed the draft")

    grant = json.loads(cli("delegation", "create", "--study", study, "--client", "trove-draft-editor",
                           "--preset", "editStudyDraft", "--expires-in-minutes", "10"))
    edit = ["study", "edit", study, "--delegation", grant["id"], "--file", str(patch), "--revision"]
    edited = json.loads(cli(*edit, draft["draftRevision"], credential=delegated))
    if edited["icon"] != "star" or edited["draftRevision"] == draft["draftRevision"] or json.loads(cli("study", "get", study)) != edited:
        raise SystemExit("The allowed delegated edit did not change the draft")
    cli("delegation", "revoke", grant["id"], "--study", study)
    cli(*edit, edited["draftRevision"], credential=delegated, **forbidden)


def check_language_approval(cli, study, component, digest):
    before = json.loads(cli("study", "get", study))
    approval = json.loads(cli("study", "approve-language", study, "--component", component, "--sha256", digest, "--language", "de"))
    if (approval["sha256"], approval["language"], approval.get("revokedAt")) != (digest, "de", None):
        raise SystemExit("Language approval did not name the reviewed resource and language")
    revoked = json.loads(cli("study", "revoke-language-approval", study, "--component", component, "--approval", approval["id"]))
    if revoked["id"] != approval["id"] or not revoked["revokedAt"]:
        raise SystemExit("Language approval was not revoked")
    if json.loads(cli("study", "get", study))["draftRevision"] != before["draftRevision"]:
        raise SystemExit("A language approval changed the draft revision")


def check_study_reads(cli, study, reader, enrollments, directory):
    participants = json.loads(cli("study", "participants", study, credential=reader))
    if UUID(participants["studyId"]) != UUID(study) or len(participants["items"]) != enrollments:
        raise SystemExit("Study participants did not return every enrollment")
    tasks = json.loads(cli("study", "tasks", study, credential=reader))
    if UUID(tasks["studyId"]) != UUID(study) or tasks["items"] != []:
        raise SystemExit("A study without schedules returned task assignments")
    omissions = json.loads(cli("study", "omissions", study, credential=reader))
    if UUID(omissions["studyId"]) != UUID(study) or (omissions["total"], omissions["counts"], omissions["omissions"]) != (0, [], []):
        raise SystemExit("A study without omitted records returned omissions")
    output = Path(directory) / "recording"
    cli("study", "recording", study, str(uuid4()), "--output", str(output), credential=reader,
        expected=1, error={"code": "http_error", "httpStatus": 404})
    if output.exists():
        raise SystemExit("A refused recording download left an output file")


def check_lifecycle(cli, study):
    """Pause and resume a published study, repeating the first command as a client does after a lost answer."""
    state = json.loads(cli("study", "lifecycle", study))["state"]
    if state["execution"] != "active":
        raise SystemExit("A newly published study is not active")
    pause = ["study", "transition", study, "pause", "--state-tag", state["stateTag"], "--reason", "Synthetic pause",
             "--command-id", str(uuid4())]
    paused = json.loads(cli(*pause))
    if paused["state"]["execution"] != "paused" or json.loads(cli(*pause)) != paused:
        raise SystemExit("Repeating a lifecycle command did not return its original result")
    resume = ["study", "transition", study, "resume", "--reason", "Synthetic resumption", "--state-tag"]
    cli(*resume, state["stateTag"], "--command-id", str(uuid4()), expected=12, error={"code": "conflict", "httpStatus": 412})
    cli(*resume, paused["state"]["stateTag"], "--command-id", str(uuid4()))
    history = json.loads(cli("study", "lifecycle", study))
    if (history["state"]["execution"] != "active"
            or [transition["command"] for transition in history["transitions"]] != ["resume", "pause"]):
        raise SystemExit("The lifecycle history did not record the pause and the resumption")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    parser.add_argument("--stack", action="store_true")
    parser.add_argument("--publications", type=Path,
                        help="Only check the publications the browser tests recorded in this directory against the running stack")
    validation = parser.add_mutually_exclusive_group()
    validation.add_argument("--validator-assets", type=Path, help="Prepared validator assets for positive study data pagination")
    validation.add_argument("--without-validator", action="store_true", help="Use the native CI stack without a validator worker")
    args = parser.parse_args()
    if args.publications and (args.stack or args.validator_assets or args.without_validator):
        parser.error("--publications runs alone")
    if args.stack != bool(args.validator_assets or args.without_validator):
        parser.error("--stack requires exactly one of --validator-assets or --without-validator")
    if args.validator_assets and not (args.validator_assets / "grove-fhir/Scripts/exchange_protocol.py").is_file():
        parser.error("--validator-assets must point to the prepared validator assets directory")
    connect = ["--server", SERVER, "--allow-insecure-loopback", "--token-stdin"]
    study = str(uuid4())
    run(args.binary, ["study", "audit", "--help"])
    run(args.binary, ["delegation", "--help"])
    login = ["login", "--server", SERVER, "--allow-insecure-loopback",
             "--issuer", "http://127.0.0.1:8180/realms/trove"]
    if sys.platform == "darwin":
        run(args.binary, login, expected=64, error={"code": "interactive_terminal_required"})
    else:
        run(args.binary, login, expected=69, error={"code": "login_unsupported"})
    run(args.binary, ["study", "audit", "invalid-private-argument", *connect],
        expected=64, error={"code": "invalid_arguments"})
    run(args.binary, ["authoring", "--help"])
    for command in ("authoring", "job"):
        for operation in ("get", "cancel"):
            run(args.binary, [command, operation, "--help"])
            run(args.binary, [command, operation, study, *connect],
                expected=64, error={"code": "invalid_arguments"})
            run(args.binary, [command, operation, study, "--study", study, *connect],
                expected=64, error={"code": "invalid_credential"})
    run(args.binary, ["authoring", "apply", study, "--study", study, "--revision", study,
                      "--digest", "reviewed", *connect],
        expected=64, error={"code": "invalid_arguments"})
    run(args.binary, ["study", "audit", study, "--limit", "101", *connect],
        expected=64, error={"code": "invalid_arguments"})
    run(args.binary, ["study", "get", study, *connect], expected=64, error={"code": "invalid_credential"})
    check_terminal_download(args.binary, ["export", "download", study, "--study", study, *connect])
    if not (args.stack or args.publications):
        return

    # Only the CI development realm on numeric loopback receives the fixture login.
    http = build_opener(ProxyHandler({}), RefuseRedirects())
    realm = json.loads((ROOT / "TroveInfrastructure/docker/keycloak/realm.json").read_bytes())

    def fixture_token(username, sign_in=login_token):
        user = next(user for user in realm["users"] if user.get("username") == username)
        password = next(value["value"] for value in user["credentials"] if value["type"] == "password")
        return sign_in(http, username, password)

    token = fixture_token("leland@example.com")

    def api(path, *, credential=token, **options):
        _, body = request(http, SERVER + path, token=credential, **options)
        return json.loads(body) if body else None

    def cli(*arguments, credential=token, **options):
        return run(args.binary, [*arguments, *connect], credential=credential.encode(), **options)

    if args.publications:
        recorded = sorted(args.publications.glob("*.json"))
        if not recorded:
            raise SystemExit("The browser tests recorded no publication")
        with reader_token(http) as reader:
            for path in recorded:
                check_publication(cli, api, http, fixture_token("alice@example.com"), reader, json.loads(path.read_bytes()))
        print(f"ok: {len(recorded)} browser publications match, collect and export after the restart")
        return

    group = next(group["id"] for group in api("/groups") if group["name"] == GROUP)

    with tempfile.TemporaryDirectory() as directory:
        create = Path(directory) / "study.json"
        create.write_text(json.dumps({"title": "CLI parity", "sourceLanguage": "en", "icon": "heart"}))
        draft = json.loads(cli("study", "create", "--group", group, "--file", str(create)))
        study, revision = draft["id"], draft["draftRevision"]
        dashboard_draft = api(f"/studies/{study}")
        if json.loads(cli("study", "get", study)) != draft or dashboard_draft != draft:
            raise SystemExit("Created and retrieved drafts differ")
        operation = ["questionnaire", "import", "--study", study, "--revision", revision,
                     "--file", str(BILINGUAL), "--name", "Wellbeing",
                     "--administration-language", "en-US", "--administration-language", "de"]
        imported = json.loads(cli(*operation))
        component = imported["id"]
        if imported["administrationLanguages"] != ["en-US", "de"]:
            raise SystemExit("Questionnaire import did not admit the requested languages")
        cli(*operation, expected=12, error={"code": "conflict", "httpStatus": 412})
        if cli("questionnaire", "export", "--study", study, "--component", component) != BILINGUAL.read_bytes():
            raise SystemExit("The multilingual questionnaire changed during round-trip")
        check_language_approval(cli, study, component, hashlib.sha256(BILINGUAL.read_bytes()).hexdigest())
        current = json.loads(cli("study", "get", study))["draftRevision"]
        edited = Path(directory) / "edited.json"
        original = BILINGUAL.read_bytes()
        wording = "Waren Sie diese Woche in einem Café?".encode()
        if original.count(wording) != 1:
            raise SystemExit("Expected a unique German question in the shared fixture")
        edited.write_bytes(original.replace(wording, "Haben Sie diese Woche ein Café besucht?".encode()))
        replace = ["questionnaire", "import", "--study", study, "--component", component,
                   "--file", str(edited), "--name", "Wellbeing", "--revision"]
        cli(*replace, revision, expected=12, error={"code": "conflict", "httpStatus": 412})
        replaced = json.loads(cli(*replace, current))
        if replaced["id"] != component or replaced["administrationLanguages"] != imported["administrationLanguages"]:
            raise SystemExit("Replacing the questionnaire changed its component ID or administration languages")
        if cli("questionnaire", "export", "--study", study, "--component", component) != edited.read_bytes():
            raise SystemExit("The reviewed questionnaire edit did not round-trip")
        if args.without_validator:
            report = json.loads(cli("questionnaire", "validate", "--study", study, "--component", component, expected=4))
            if (report["status"] != "unavailable" or report["sha256"] != hashlib.sha256(edited.read_bytes()).hexdigest()
                    or not any(item["rule"] == "validator-unavailable" for item in report["diagnostics"])):
                raise SystemExit("Unavailable validation did not report the stored Questionnaire and validator finding")

        # An inactive Questionnaire is a definite Trove finding even without a worker.
        invalid = json.loads(edited.read_bytes())
        invalid["status"] = "draft"
        edited.write_text(json.dumps(invalid, ensure_ascii=False))
        current = json.loads(cli("study", "get", study))["draftRevision"]
        cli(*replace, current)
        revision = json.loads(cli("study", "get", study))["draftRevision"]
        report = json.loads(cli("questionnaire", "validate", "--study", study, "--component", component, expected=2))
        digest = hashlib.sha256(edited.read_bytes()).hexdigest()
        if (report["status"] != "invalid" or report["componentId"] != component or report["draftRevision"] != revision
                or report["sha256"] != digest or report["language"] != "en-US" or report["translationLanguages"] != ["de"]
                or not any(item["source"] == "trove" and item["severity"] == "error"
                           and item["rule"] == "status-active" and item["path"] == "Questionnaire.status"
                           for item in report["diagnostics"])):
            raise SystemExit("Invalid Questionnaire report did not identify the exact stored draft and blocking rule")
        report = json.loads(cli("study", "validate", study, "--revision", revision, expected=2))
        administration = [{"language": language, "translationComplete": True, "approved": False}
                          for language in imported["administrationLanguages"]]
        if (report["status"] != "invalid" or report["draftRevision"] != revision or report.get("candidate") is not None
                or report["questionnaires"] != [{"componentId": component, "status": "invalid", "sha256": digest,
                                                  "language": "en-US", "translationLanguages": ["de"],
                                                  "administrationLanguages": administration}]
                or not any(item["rule"] == "status-active" and item["componentId"] == component
                           for item in report["blockers"])):
            raise SystemExit("Invalid study report did not identify the blocking questionnaire or withheld candidate")
        updated = json.loads(cli(*replace, revision, "--administration-language", "en-US"))
        if updated["id"] != component or updated["administrationLanguages"] != ["en-US"]:
            raise SystemExit("Replacing the questionnaire did not apply the explicit administration language change")
        collection_study, collection_revision, candidate = validate_publishable_study(cli, group, directory)

        # This realm grants administration without clinical or audit-reader capability.
        cli("study", "audit", study, "--limit", "1", expected=11, error={"code": "forbidden", "httpStatus": 403})
        cli("study", "data", collection_study, "--limit", "1", expected=11, error={"code": "forbidden", "httpStatus": 403})
        run(args.binary, ["study", "get", study, *connect], credential=b"invalid",
            expected=10, error={"code": "unauthenticated", "httpStatus": 401})
        check_delegation(cli, study, group, fixture_token("leland@example.com", delegated_token), directory)
        with reader_token(http) as reader:
            check_audit(cli, api, study, reader, token)
            if args.validator_assets:
                measurements = admit_measurements(cli, api, collection_study, collection_revision,
                                                  candidate, fixture_token("alice@example.com"), args.validator_assets)
                check_data(cli, collection_study, reader, measurements)
                check_study_reads(cli, collection_study, reader, 1, directory)
                check_lifecycle(cli, collection_study)
                check_publication(cli, api, http, fixture_token("alice@example.com"), reader,
                                  publish_bilingual_study(cli, group, directory))
            else:
                check_study_reads(cli, collection_study, reader, 0, directory)
                print("SKIP: positive study data pagination requires a full-validator stack and --validator-assets")


if __name__ == "__main__":
    main()
