"""One offline, digest-bound Grove FHIR validation operation."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import argparse
import hashlib
import http.client
import http.server
import importlib
import json
import os
from pathlib import Path
import re
import resource as process_limits
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from decimal import Decimal

MAX_BODY = 16 * 1024 * 1024
MAX_DEPTH = 64
MAX_OUTCOME = 8 * 1024 * 1024
# Questionnaire replies carry diagnostics; event replies stay below 2 KiB.
MAX_REPLY = 256 * 1024
MAX_DIAGNOSTICS = 100
TIMEOUT = 120
ASSETS = Path(os.environ.get("VALIDATOR_ASSETS", "/opt/validator"))
PRIVATE_TERMINOLOGY_MOUNT = Path("/run/trove-terminology")
# Opening this mode requires the exact pinned Java server and pair isolation proof.
PRIVATE_TERMINOLOGY_REVIEWED = False
TX_HOST, TX_PORT, TX_PATH = "127.0.0.1", 3000, "/tx/r4"
TX_URL = f"http://{TX_HOST}:{TX_PORT}{TX_PATH}"
TX_CONTROLS = (("http://loinc.org", "2.83", "29463-7"), ("http://unitsofmeasure.org", "2.2", "kg"))
UCUM_SHA256 = "dfccea1b5dc284245ebae97edd1dc03c45864da4e87df55bc9851797b4fd0b61"
TX_SERVICE_INPUTS = frozenset({
    "service-config.json", "service-library.yml", "service-packages.json", "default-edition-policy.json", "startup-recipe.json"
})
TX_UNAVAILABLE = re.compile(
    r"\bterminology\b.{0,120}\b(?:could not be reached|connection refused|timed out|request failed|HTTP 5\d\d)\b"
    r"|\b(?:failed to connect|could not connect|connection refused)\b.{0,120}\bterminology\b",
    re.IGNORECASE,
)
TASK_EXCHANGE_PURPOSE = "task-observation-exchange"
TASK_EXCHANGE_ROUTE = "/validate/" + TASK_EXCHANGE_PURPOSE
ROUTES = ("/validate", "/validate/questionnaire", "/validate/questionnaire-response",
          "/validate/questionnaire-response-structure", TASK_EXCHANGE_ROUTE)
# The response route's exact framing; the server embeds both documents byte for byte.
PAIR_PREFIX = '{"resourceType":"Bundle","type":"collection","entry":[{"resource":'
PAIR_INFIX = '},{"resource":'
PAIR_SUFFIX = '}]}'
FILE_EXTENSION = "http://hl7.org/fhir/StructureDefinition/operationoutcome-file"
# The companion rules use error and warning; any other severity counts as an error.
GROVE_SEVERITIES = {"error": "error", "warning": "warning", "information": "information"}
VALIDATION_LOCK = threading.Lock()
QUESTIONNAIRE_PROFILE = "https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire"
RESPONSE_PROFILE = "https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire-response"
TRANSLATION = "http://hl7.org/fhir/StructureDefinition/translation"
MESSAGE_ID = "http://hl7.org/fhir/StructureDefinition/operationoutcome-message-id"
TX_ISSUE_TYPE = "http://hl7.org/fhir/tools/CodeSystem/tx-issue-type"
# Private-mode official findings can include catalog text even in a structural
# message. Only fixed messages, recognized rule IDs and bounded paths leave Java.
PRIVATE_STRUCTURAL_MESSAGES = {
    "Inv_Failed": "A FHIR constraint failed at this element.",
    "Extension_EXT_Unknown_NotHere": "This extension is not available for this element.",
    "Questionnaire_QR_Item_Missing": "A required questionnaire response item is missing.",
    "Validation_VAL_Profile_Minimum": "This element has fewer entries than its profile requires.",
    "Validation_VAL_Profile_Maximum": "This element has more entries than its profile allows.",
}
PRIVATE_FINDING_PATH = re.compile(
    r"Questionnaire(?:Response)?(?:\.(?:item|answer|initial|answerOption|extension|modifierExtension|coding|code|"
    r"type|text|linkId|value|valueCoding|valueQuantity|system|display|status|language|questionnaire|enableWhen|"
    r"answerValueSet|meta|profile|identifier|subject|author|source|reference)(?:\[[0-9]{1,5}\])?"
    r"(?:\.ofType\((?:Coding|Quantity)\))?)*"
)
# Official message identifiers (validator 7.0.6, `-tx n/a`, no network) stating that a check did not run: the
# Questionnaire a response names, an enableWhen condition, a profile the resource declares or depends on, slicing
# cardinality, or a code's membership in a value set or answer options. A code from a code system outside the
# offline package set is reported as information unless a value set check depends on it.
# `Terminology_TX_NoValid_15` is not listed: the validator reports it for the language code of every translation.
NOT_EVALUATED = frozenset({
    "Questionnaire_QR_Q_None",
    "Questionnaire_QR_Q_NotFound",
    "Questionnaire_QR_Item_EnableWhen_Uncheckable",
    "QUESTIONNAIRE_QR_ITEM_BADOPTION_CS",
    "Validation_VAL_Profile_Unknown",
    "VALIDATION_VAL_PROFILE_UNKNOWN_ERROR",
    "VALIDATION_VAL_PROFILE_UNKNOWN_ERROR_NETWORK",
    "VALIDATION_VAL_PROFILE_UNKNOWN_NOT_POLICY",
    "VALIDATION_VAL_GLOBAL_PROFILE_UNKNOWN",
    "VALIDATION_VAL_PROFILE_DEPENDS_NOT_RESOLVED",
    "Validation_VAL_Profile_NoCheckMin_one",
    "Validation_VAL_Profile_NoCheckMin_other",
    "Validation_VAL_Profile_NoCheckMax_one",
    "Validation_VAL_Profile_NoCheckMax_other",
    "Reference_REF_CantResolveProfile",
    "TERMINOLOGY_TX_NOSVC_BOUND_REQ",
    "Terminology_TX_Binding_NoServer",
    "Terminology_TX_Binding_CantCheck",
    "Terminology_TX_ValueSet_NotFound",
    "Error_validating_code_running_without_terminology_services",
    "Unable_to_resolve_value_Set_",
    "UNABLE_TO_CHECK_IF_THE_PROVIDED_CODES_ARE_IN_THE_VALUE_SET_",
    "UNABLE_TO_CHECK_IF_THE_PROVIDED_CODES_ARE_IN_THE_VALUE_SET_CS",
    "UNABLE_TO_CHECK_IF_THE_PROVIDED_CODES_ARE_IN_THE_VALUE_SET_VS",
})
# The structure route validates a response without its Questionnaire, which the engine cannot resolve. The server
# checks the response against the exact published Questionnaire bytes with Grove's pair rules.
PAIR_ONLY = frozenset({"Questionnaire_QR_Q_NotFound"})


def bound_child_output():
    process_limits.setrlimit(process_limits.RLIMIT_FSIZE, (16 * 1024 * 1024, 16 * 1024 * 1024))


def outcome_has_valid_issues(outcome):
    issues = outcome.get("issue")
    return isinstance(issues, list) and bool(issues) and all(
        isinstance(issue, dict) and issue.get("severity") in ("fatal", "error", "warning", "information")
        for issue in issues
    )


class InvalidJSON(ValueError):
    """A serialization outside the bounded input contract."""


def strict_json(raw, maximum=MAX_BODY):
    if not raw or len(raw) > maximum or raw.startswith(b"\xef\xbb\xbf"):
        raise InvalidJSON()
    text = raw.decode("utf-8", errors="strict")
    depth = 0
    quoted = escaped = False
    for character in text:
        if quoted:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                quoted = False
        elif character == '"':
            quoted = True
        elif character in "[{":
            depth += 1
            if depth > MAX_DEPTH:
                raise InvalidJSON()
        elif character in "]}":
            depth -= 1

    def pairs(values):
        result = {}
        for key, value in values:
            if key in result:
                raise InvalidJSON()
            result[key] = value
        return result

    def constant(_):
        raise InvalidJSON()

    def number(value):
        result = Decimal(value)
        if not result.is_finite() or abs(result.adjusted()) > 308:
            raise InvalidJSON()
        return result

    result = json.loads(text, object_pairs_hook=pairs, parse_float=number, parse_constant=constant)

    def strings(value):
        if isinstance(value, str):
            value.encode("utf-8", errors="strict")
        elif isinstance(value, dict):
            for key, item in value.items():
                strings(key)
                strings(item)
        elif isinstance(value, list):
            for item in value:
                strings(item)

    strings(result)
    return result


def diagnostic(severity, source, rule, path, message, language=None):
    """One bounded finding. Paths and messages can quote submitted content, never process output."""
    result = {
        "severity": severity,
        "source": source,
        "rule": str(rule)[:200],
        "path": str(path)[:500],
        "message": str(message)[:1000],
    }
    if isinstance(language, str) and language:
        result["language"] = language[:100]
    return result


def path_steps(path):
    """`Questionnaire.item[0].value.ofType(Coding)` as [("item", 0), ("valueCoding", None)], without the resource type."""
    steps = []
    for part in path.replace(".ofType(", "ofType(").split(".")[1:]:
        name, _, index = part.partition("[")
        name, _, choice = name.partition("ofType(")
        if choice:
            if not choice.endswith(")") or not choice[:-1].isalnum():
                return None
            name += choice[0].upper() + choice[1:-1]
        if not name or (index and not index[:-1].isdigit()):
            return None
        steps.append((name, int(index[:-1]) if index else None))
    return steps


def translation_language(resource, path):
    """The `lang` of the translation extension a FHIRPath points into, if any.

    A primitive's extensions are serialized under `_name`, where a step continues past a primitive value.
    """
    steps = path_steps(path) if isinstance(path, str) else None
    node = resource
    for name, index in steps or ():
        if not isinstance(node, dict):
            return None
        value = node.get(name)
        if not isinstance(value, (dict, list)):
            value = node.get("_" + name)
        if index is not None:
            value = value[index] if isinstance(value, list) and index < len(value) else None
        node = value
        if isinstance(node, dict) and node.get("url") == TRANSLATION:
            parts = node.get("extension")
            languages = [part.get("valueCode") for part in parts if isinstance(part, dict) and part.get("url") == "lang"] \
                if isinstance(parts, list) else []
            return languages[0] if len(languages) == 1 and isinstance(languages[0], str) else None
    return None


def issue_diagnostic(issue, resources):
    """Map one official issue. `resources` maps a FHIRPath prefix to (resource type, resource)."""
    identifiers = [extension.get("valueCode") or extension.get("valueString") for extension in issue.get("extension", [])
                   if isinstance(extension, dict) and extension.get("url") == MESSAGE_ID]
    rule = identifiers[0] if identifiers and isinstance(identifiers[0], str) else issue.get("code") or "unknown"
    paths = [value for field in ("expression", "location") for value in (issue.get(field) or []) if isinstance(value, str)]
    path = paths[0] if paths else ""
    resource = None
    for prefix, (resource_type, value) in resources.items():
        if path == prefix or path.startswith(prefix + ".") or path.startswith(prefix + "/*"):
            remainder = path[len(prefix):]
            if remainder.startswith("/*"):
                remainder = remainder.partition("*/")[2]
            path, resource = resource_type + remainder, value
            break
    details = issue.get("details")
    message = issue.get("diagnostics") or (details.get("text") if isinstance(details, dict) else None) or rule
    severity = "error" if issue["severity"] in ("fatal", "error") else issue["severity"]
    return diagnostic(severity, "fhir", rule, path, message, translation_language(resource, path) if resource else None)


def private_issue_diagnostic(issue, resources):
    ids = [entry.get("valueCode") or entry.get("valueString") for entry in issue.get("extension", [])
           if entry.get("url") == MESSAGE_ID]
    terminology = (issue.get("code") == "code-invalid"
                   or any(isinstance(rule, str) and rule.casefold().startswith(("terminology", "unknown-code")) for rule in ids)
                   or any(coding.get("system") == TX_ISSUE_TYPE for coding in issue.get("details", {}).get("coding", [])))
    if terminology:
        rule, message = "private-terminology", "A terminology check reported a finding at this element."
    elif len(ids) == 1 and isinstance(ids[0], str) and ids[0] in PRIVATE_STRUCTURAL_MESSAGES:
        rule, message = ids[0], PRIVATE_STRUCTURAL_MESSAGES[ids[0]]
    else:
        rule, message = "official-validation", "Official FHIR validation reported a finding."
    path = next((value for field in ("expression", "location") for value in
                 (issue[field] if isinstance(issue.get(field), list) else [])
                 if isinstance(value, str) and len(value) <= 500 and PRIVATE_FINDING_PATH.fullmatch(value)), "")
    # Report only the validated path grammar, and derive any language from the
    # submitted Questionnaire, as in the offline worker.
    return issue_diagnostic({"severity": issue["severity"], "code": rule,
                             "expression": [path] if path else [], "diagnostics": message}, resources)


def assessed(diagnostics, not_evaluated=False):
    if any(item["severity"] == "error" for item in diagnostics):
        return "invalid"
    return "incomplete" if not_evaluated else "valid"


def open_private_file(path):
    stream = os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb")
    if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
        stream.close()
        raise ValueError("Invalid private terminology input")
    return stream


class PrivateTerminology:
    """Readiness for the fixed terminology service and its immutable deployment inputs."""

    def __init__(self, directory, base_manifest_bytes):
        with open_private_file(directory / "manifest.json") as file:
            raw = file.read(4097)
        pin = strict_json(raw, maximum=4096)
        if not isinstance(pin, dict) or set(pin) != {
            "schemaVersion", "baseManifestSHA256", "loinc", "ucum", "serviceImage", "serviceInputs"
        }:
            raise ValueError("Invalid private terminology manifest")
        if (type(pin["schemaVersion"]) is not int or pin["schemaVersion"] != 1
                or pin["baseManifestSHA256"] != hashlib.sha256(base_manifest_bytes).hexdigest()
                or not isinstance(pin["serviceImage"], str)
                or not re.fullmatch(r"sha256:[a-f0-9]{64}", pin["serviceImage"])):
            raise ValueError("Invalid private terminology manifest")

        database = directory / "Loinc_2.83.db"
        if any(os.path.lexists(str(database) + suffix) for suffix in ("-wal", "-shm", "-journal")):
            raise ValueError("Private terminology requires a standalone database")
        for name, version, path in (
            ("loinc", "2.83", database), ("ucum", "2.2", directory / "ucum-essence.xml")
        ):
            edition = pin[name]
            if not isinstance(edition, dict) or set(edition) != {"version", "sha256"} or edition["version"] != version:
                raise ValueError("Invalid private terminology edition")
            with open_private_file(path) as file:
                if name == "loinc" and file.read(16) != b"SQLite format 3\0":
                    raise ValueError("Invalid private terminology database")
                file.seek(0)
                digest = hashlib.file_digest(file, "sha256").hexdigest()
                if file.tell() == 0 or digest != edition["sha256"] or (name == "ucum" and digest != UCUM_SHA256):
                    raise ValueError("Private terminology checksum mismatch")

        service_inputs = pin["serviceInputs"]
        if not isinstance(service_inputs, dict) or service_inputs.keys() != TX_SERVICE_INPUTS:
            raise ValueError("Invalid private terminology service inputs")
        for filename, expected_digest in service_inputs.items():
            with open_private_file(directory / filename) as file:
                contents = file.read(1024 * 1024 + 1)
            if not contents or len(contents) > 1024 * 1024 or hashlib.sha256(contents).hexdigest() != expected_digest:
                raise ValueError("Private terminology service input checksum mismatch")
            if filename == "default-edition-policy.json" and strict_json(contents) != {
                "unversioned": {system: version for system, version, _ in TX_CONTROLS}
            }:
                raise ValueError("Invalid private terminology default-edition policy")
        self.identity = "sha256:" + hashlib.sha256(raw).hexdigest()

    def require_ready(self):
        # The unversioned sentinel requests prove what Java's unversioned codings
        # will use. A versioned request alone cannot establish a default.
        started = time.monotonic()
        remaining, interval = signal.getitimer(signal.ITIMER_REAL)
        budget = min(remaining, 2) if remaining else 2
        signal.setitimer(signal.ITIMER_REAL, budget)
        try:
            for system, version, code in TX_CONTROLS:
                self.check_default(system, version, code)
        finally:
            restore = max(1e-6, remaining - (time.monotonic() - started)) if remaining else 0
            signal.setitimer(signal.ITIMER_REAL, restore, interval)

    @staticmethod
    def check_default(system, version, code):
        connection = http.client.HTTPConnection(TX_HOST, TX_PORT, timeout=2)
        try:
            request = {"resourceType": "Parameters", "parameter": [
                {"name": "url", "valueUri": system}, {"name": "code", "valueCode": code}
            ]}
            connection.request("POST", TX_PATH + "/CodeSystem/$validate-code", body=json.dumps(request),
                               headers={"Content-Type": "application/fhir+json", "Accept": "application/fhir+json"})
            response = connection.getresponse()
            if response.status != 200:
                raise ValueError("Private terminology service unavailable")
            result = strict_json(response.read(8193), maximum=8192)
        finally:
            connection.close()
        if (not isinstance(result, dict) or result.get("resourceType") != "Parameters"
                or not isinstance(result.get("parameter"), list)):
            raise ValueError("Invalid private terminology readiness result")
        expected = {"system": ("valueUri", system), "version": ("valueString", version),
                    "code": ("valueCode", code), "result": ("valueBoolean", True)}
        found = set()
        for parameter in result["parameter"]:
            if not isinstance(parameter, dict) or not isinstance(parameter.get("name"), str):
                raise ValueError("Invalid private terminology readiness result")
            name = parameter["name"]
            if name == "issues" or name in found:
                raise ValueError("Private terminology readiness evidence conflicts")
            if name == "message":
                if (set(parameter) != {"name", "valueString"}
                        or parameter["valueString"] not in ("Code is valid", "Code is valid.")):
                    raise ValueError("Private terminology readiness evidence conflicts")
            elif name in expected:
                key, value = expected[name]
                actual = parameter.get(key)
                if type(actual) is not type(value) or actual != value or set(parameter) != {"name", key}:
                    raise ValueError("Private terminology readiness evidence conflicts")
                found.add(name)
        if found != expected.keys():
            raise ValueError("Private terminology readiness evidence missing")


def private_checks_unavailable(outcome, ignored=frozenset()):
    skipped = NOT_EVALUATED - ignored
    for issue in outcome["issue"]:
        code = issue.get("code")
        if not isinstance(code, str) or code in {"exception", "incomplete", "not-supported", "timeout", "transient"} or code in skipped:
            return True
        extensions = issue.get("extension", [])
        details = issue.get("details", {})
        if not isinstance(extensions, list) or not isinstance(details, dict) or not isinstance(details.get("coding", []), list):
            return True
        for extension in extensions:
            if not isinstance(extension, dict):
                return True
            if extension.get("url") == MESSAGE_ID:
                ids = [extension[key] for key in ("valueCode", "valueString") if key in extension]
                if len(ids) != 1 or not isinstance(ids[0], str) or ids[0] in skipped:
                    return True
        for coding in details.get("coding", []):
            if not isinstance(coding, dict):
                return True
            if coding.get("system") == TX_ISSUE_TYPE:
                rule = coding.get("code")
                if not isinstance(rule, str) or rule in skipped or rule in {
                    "not-supported", "unknown-system", "unknown-version", "vs-invalid", "tx-fail", "timeout"
                }:
                    return True
        for message in (issue.get("diagnostics"), details.get("text")):
            if message is not None and (not isinstance(message, str) or TX_UNAVAILABLE.search(message)):
                return True
    return False


def elapsed_ms(started):
    return max(0, min(3_600_000, int((time.monotonic() - started) * 1000)))


def log_pair_stage(stage, outcome, started, child_ms=None):
    """Write fixed classifications and elapsed time, without request or JVM output."""
    line = f"Validator pair stage={stage} outcome={outcome} elapsed_ms={elapsed_ms(started)}"
    if child_ms is not None:
        line += f" child_ms={child_ms}"
    try:
        print(line, file=sys.stderr, flush=True)
    except (OSError, ValueError):
        pass


class Engine:
    """One loopback-only official engine; no client-selected routes or configuration."""

    def __init__(self, assets, manifest, home, terminology=None):
        self.assets, self.manifest, self.home = assets, manifest, home
        self.terminology = terminology
        self.process = None
        self.port = None
        if terminology is not None:
            self.settings = home / "terminology-fhir-settings.json"
            self.settings.write_text(json.dumps({
                "ssrfProtectionEnabled": True,
                # This removes default package registries, not the separate CI-build fallback.
                "ignoreDefaultPackageServers": True,
                "servers": [{"url": TX_URL, "type": "tx", "allowHttp": True, "allowPrivateNetwork": True}],
            }), encoding="utf-8")

    def command(self, inputs, output=None):
        command = ["java", "-Xmx1400m", "-Djava.net.preferIPv4Stack=true", f"-Duser.home={self.home}"]
        if self.terminology is not None:
            command.append("-Djava.net.useSystemProxies=false")
        command.extend(("-jar", str(self.assets / "validator_cli.jar"), *inputs, "-version", "4.0.1"))
        if self.terminology is None:
            command.extend(("-tx", "n/a", "-no-http-access"))
        else:
            command.extend(("-tx", TX_URL, "-fhir-settings", str(self.settings),
                            "-ecosystem", "n/a", "-disable-default-resource-fetcher"))
        if output is not None:
            command.extend(("-output", str(output)))
        for package in self.manifest["guides"]:
            command.extend(("-ig", str(self.assets / "packages" / package["file"])))
        return command

    def child_environment(self):
        # Preserve the legacy process environment. Private mode admits no inherited
        # JVM, proxy or package-cache overrides.
        return None if self.terminology is None else {"PATH": os.defpath, "LANG": "C.UTF-8"}

    @property
    def ready(self):
        return self.port is not None and self.process is not None and self.process.poll() is None

    def close(self):
        process = self.process
        self.port = None
        if process is not None:
            if process.poll() is None:
                try:
                    process.terminate()
                except ProcessLookupError:
                    pass
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
            self.process = None

    def start(self):
        self.close()
        if self.terminology is not None:
            self.terminology.require_ready()
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            self.port = reservation.getsockname()[1]
        command = self.command(("server", str(self.port)))
        try:
            self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                            stderr=subprocess.DEVNULL, preexec_fn=bound_child_output, env=self.child_environment())
            deadline = time.monotonic() + TIMEOUT
            while self.ready and time.monotonic() < deadline:
                connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=min(2, deadline - time.monotonic()))
                try:
                    # The official route is POST-only. This proves the loaded service
                    # is listening, not that any participant payload is valid.
                    connection.request("GET", "/validateResource")
                    response = connection.getresponse()
                    if response.status == 405 and response.read(64) == b"Method not allowed" and self.ready:
                        return
                except (OSError, http.client.HTTPException):
                    pass
                finally:
                    connection.close()
                time.sleep(0.1)
            raise ValueError("Engine initialization failed")
        except BaseException:
            self.close()
            raise

    def validate(self, raw):
        # Handler installs the alarm callback; use one absolute budget across
        # restart, request headers and body, not a renewable socket-read timeout.
        signal.alarm(TIMEOUT)
        try:
            if self.terminology is not None:
                self.terminology.require_ready()
            if not self.ready:
                self.start()
            connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=TIMEOUT)
            try:
                connection.request("POST", "/validateResource", body=raw,
                                   headers={"Content-Type": "application/fhir+json", "Accept": "application/fhir+json"})
                response = connection.getresponse()
                if response.status != 200:
                    raise ValueError("Engine response unavailable")
                outcome = strict_json(response.read(MAX_OUTCOME + 1), maximum=MAX_OUTCOME)
            finally:
                connection.close()
            if not isinstance(outcome, dict) or outcome.get("resourceType") != "OperationOutcome" or not outcome_has_valid_issues(outcome):
                raise ValueError("Engine outcome unavailable")
            if self.terminology is not None:
                self.terminology.require_ready()
            return outcome
        except BaseException:
            # Never reuse a hung, terminated or malformed-response engine. The
            # failed request returns unavailable; a later request may start afresh.
            self.close()
            raise
        finally:
            signal.alarm(0)


class Validator:
    terminology = None

    def __init__(self, assets=ASSETS):
        self.assets = assets
        manifest_bytes = (assets / "manifest.json").read_bytes()
        self.manifest = json.loads(manifest_bytes)
        self.identity = "sha256:" + hashlib.sha256(manifest_bytes).hexdigest()
        if hashlib.sha256(Path(__file__).read_bytes()).hexdigest() != self.manifest["workerSHA256"]:
            raise ValueError("Worker checksum mismatch")
        if "VALIDATOR_PRIVATE_TERMINOLOGY" in os.environ:
            if os.environ["VALIDATOR_PRIVATE_TERMINOLOGY"] != "1":
                raise ValueError("Invalid private terminology mode")
            if not PRIVATE_TERMINOLOGY_REVIEWED or self.manifest["validatorVersion"] != "7.0.6":
                raise ValueError("Private terminology activation requires Java isolation proof")
            self.terminology = PrivateTerminology(PRIVATE_TERMINOLOGY_MOUNT, manifest_bytes)
            self.identity = self.terminology.identity
        # Context preparation verifies every source, JAR and package against this manifest.
        # Runtime assets are immutable; requests cannot select packages, profiles or tools.
        self.home = Path(tempfile.mkdtemp(prefix="validator-home-"))
        try:
            self.engine = Engine(assets, self.manifest, self.home, self.terminology)
            shutil.copytree(assets / "cache", self.home / ".fhir" / "packages")
            sys.path.insert(0, str(assets / "grove-fhir"))
            from Scripts.producer_validation.context import ADAPTER_PACKAGE_PROFILES
            self.adapter_profiles = set().union(*ADAPTER_PACKAGE_PROFILES.values())
            self.questionnaire_rules = importlib.import_module("Scripts.validate-questionnaire").validate_questionnaire
            self.engine.start()
        except BaseException:
            if hasattr(self, "engine"):
                self.engine.close()
            shutil.rmtree(self.home)
            raise

    def healthy(self):
        if not self.engine.ready:
            return False
        if self.terminology is not None:
            try:
                self.terminology.require_ready()
            except (OSError, ValueError, http.client.HTTPException):
                return False
        return True

    def close(self):
        self.engine.close()
        shutil.rmtree(self.home)

    def route(self, path):
        """The one validation each fixed route performs; routes never select each other's checks."""
        return dict(zip(ROUTES, (self.validate, self.validate_questionnaire, self.validate_questionnaire_response,
                                 self.validate_response_structure, self.validate_task_observation_exchange)))[path]

    def respond(self, path, raw, deliver, restore=True):
        """Validate, deliver the result, then start a stopped engine before any other request runs.

        One validation at a time: the response route stops the shared engine, so no other validation may
        use it until it is started again. The HTTP server is single-threaded as well; this does not rely on it.
        The current result is delivered before the restart. A later request can wait for restoration.
        """
        with VALIDATION_LOCK:
            try:
                deliver(*self.route(path)(raw))
            finally:
                if restore and not self.engine.ready:
                    self.restart_engine(report_timing=path == ROUTES[2])

    def response(self, raw, valid=False, code=None):
        result = {
            "valid": valid,
            "sha256": hashlib.sha256(raw).hexdigest(),
            "contractRevision": self.manifest["contractRevision"],
            "validatorIdentity": self.identity,
        }
        if code:
            result["code"] = code
        return result

    def validate(self, raw):
        from Scripts.producer_validation.external_validator import reject_validator_errors
        from Scripts.producer_validation.diagnostics import ProducerValidationError
        try:
            resource = strict_json(raw)
        except (ValueError, UnicodeError, RecursionError):
            return 422, self.response(raw, code="invalid_json")
        try:
            self.check_exchange(resource, raw)
        except (ProducerValidationError, ValueError, TypeError, KeyError, AttributeError, RecursionError):
            return 422, self.response(raw, code="invalid_fhir")
        try:
            outcome = self.engine.validate(raw)
            if self.terminology is not None and private_checks_unavailable(outcome):
                raise ValueError("Required checks unavailable")
            try:
                reject_validator_errors(outcome, "event")
            except ProducerValidationError:
                return 422, self.response(raw, code="invalid_fhir")
            return 200, self.response(raw, valid=True)
        except (OSError, ValueError, http.client.HTTPException, subprocess.SubprocessError):
            return 503, self.response(raw, code="validator_unavailable")

    def check_exchange(self, resource, raw, active_only=False):
        from Scripts.canonical_json import loads_lossless
        from Scripts.producer_validation.context import EXCHANGE_BUNDLE_PROFILE, RETRACTION_BUNDLE_PROFILE
        from Scripts.producer_validation.exchange_bundle import validate_exchange_bundle, validate_resource_profile_claims
        from Scripts.producer_validation.diagnostics import ProducerValidationError

        allowed = (EXCHANGE_BUNDLE_PROFILE,) if active_only else (EXCHANGE_BUNDLE_PROFILE, RETRACTION_BUNDLE_PROFILE)
        profiles = resource.get("meta", {}).get("profile", []) if isinstance(resource, dict) else []
        if not isinstance(profiles, list) or not any(profile in allowed for profile in profiles):
            raise ProducerValidationError("exchange profile required")
        if active_only and RETRACTION_BUNDLE_PROFILE in profiles:
            raise ProducerValidationError("receipt exchange cannot retract")
        validate_resource_profile_claims(resource, "event", self.adapter_profiles)
        # The producer must see the original number tokens when checking content identities.
        validate_exchange_bundle(resource, "event", self.adapter_profiles, lossless_resource=loads_lossless(raw))

    def validate_task_observation_exchange(self, raw):
        """Validate the receipt worker's emitted Bundle in its published Questionnaire context."""
        def result(status, code=None):
            return status, dict(self.response(raw, valid=status == 200, code=code), purpose=TASK_EXCHANGE_PURPOSE)

        # Only the private worker can supply this admission result. Startup retains the production isolation gate.
        if self.terminology is None:
            return result(503, "validator_unavailable")

        from Scripts.producer_validation.external_validator import reject_validator_errors
        from Scripts.producer_validation.diagnostics import ProducerValidationError

        try:
            documents = pair_documents(raw)
            questionnaire, exchange = (strict_json(document) for document in documents)
        except (ValueError, TypeError, RecursionError):
            return result(422, "invalid_json")
        try:
            if not self.matches_task_exchange_context(questionnaire, exchange):
                return result(422, "invalid_fhir")
            self.check_exchange(exchange, documents[1], active_only=True)
        except (ProducerValidationError, ValueError, TypeError, KeyError, AttributeError, RecursionError):
            return result(422, "invalid_fhir")

        try:
            outcomes = self.pair_outcomes(documents)
            if any(private_checks_unavailable(outcome) for outcome in outcomes):
                return result(503, "validator_unavailable")
            for outcome in outcomes:
                reject_validator_errors(outcome, "task observation exchange")
        except ProducerValidationError:
            return result(422, "invalid_fhir")
        except (OSError, ValueError, TypeError, KeyError, RecursionError, http.client.HTTPException, subprocess.SubprocessError):
            return result(503, "validator_unavailable")
        return result(200)

    def matches_task_exchange_context(self, questionnaire, exchange):
        if (not self.claims(questionnaire, "Questionnaire", QUESTIONNAIRE_PROFILE)
                or not isinstance(exchange, dict) or exchange.get("resourceType") != "Bundle"
                or exchange.get("type") != "collection"):
            return False
        canonical, version = questionnaire.get("url"), questionnaire.get("version")
        if not all(isinstance(value, str) and value and "|" not in value and "#" not in value for value in (canonical, version)):
            return False
        contained = questionnaire.get("contained", [])
        if not isinstance(contained, list) or any(not isinstance(resource, dict)
                or resource.get("resourceType") == "Questionnaire" for resource in contained):
            return False
        entries = exchange.get("entry")
        if not isinstance(entries, list):
            return False
        responses = []
        for entry in entries:
            resource = entry.get("resource") if isinstance(entry, dict) else None
            if (not isinstance(resource, dict)
                    or resource.get("resourceType") not in ("Patient", "QuestionnaireResponse", "Device", "Observation", "Provenance")
                    or "contained" in resource):
                return False
            if resource["resourceType"] == "QuestionnaireResponse":
                responses.append(resource)
        return (len(responses) == 1 and self.claims(responses[0], "QuestionnaireResponse", RESPONSE_PROFILE)
                and responses[0].get("questionnaire") == f"{canonical}|{version}")

    def validate_response_structure(self, raw):
        """Validate one Grove QuestionnaireResponse with the reusable engine, without its Questionnaire.

        Admission of a participant's task response uses this route; its reply has the exchange route's shape and
        no diagnostics.
        """
        purpose = "questionnaire-response-structure"
        try:
            resource = strict_json(raw)
        except (ValueError, UnicodeError, RecursionError):
            return 422, dict(self.response(raw, code="invalid_json"), purpose=purpose)
        if not self.claims(resource, "QuestionnaireResponse", RESPONSE_PROFILE):
            return 422, dict(self.response(raw, code="invalid_fhir"), purpose=purpose)
        try:
            outcome = self.engine.validate(raw)
            if self.terminology is not None and private_checks_unavailable(outcome, PAIR_ONLY):
                raise ValueError("Required checks unavailable")
        except (OSError, ValueError, http.client.HTTPException, subprocess.SubprocessError):
            return 503, dict(self.response(raw, code="validator_unavailable"), purpose=purpose)
        findings = [item for item in (issue_diagnostic(issue, {}) for issue in outcome["issue"]) if item["rule"] not in PAIR_ONLY]
        if any(item["rule"] in NOT_EVALUATED for item in findings):
            # A check the engine could not run establishes neither validity nor a rejection of the answers, whatever
            # severity the engine gives it; the pair route reports the same findings as incomplete.
            return 503, dict(self.response(raw, code="validator_unavailable"), purpose=purpose)
        errors = [item for item in findings if item["severity"] == "error"]
        if errors:
            return 422, dict(self.response(raw, code="invalid_fhir"), purpose=purpose)
        return 200, dict(self.response(raw, valid=True), purpose=purpose)

    def report(self, raw, purpose, status, diagnostics=()):
        """An authoring result with its findings, errors first, bounded in count and size."""
        order = {"error": 0, "warning": 1, "information": 2}
        diagnostics = sorted(diagnostics, key=lambda item: order[item["severity"]])
        result = {
            "status": status,
            "sha256": hashlib.sha256(raw).hexdigest(),
            "contractRevision": self.manifest["contractRevision"],
            "validatorIdentity": self.identity,
            "purpose": purpose,
            "diagnostics": diagnostics[:MAX_DIAGNOSTICS],
        }
        while len(json.dumps(result, ensure_ascii=False).encode()) > MAX_REPLY - 64:
            result["diagnostics"].pop()
        if len(result["diagnostics"]) < len(diagnostics):
            result["omittedDiagnostics"] = len(diagnostics) - len(result["diagnostics"])
        return {"valid": 200, "unavailable": 503}.get(status, 422), result

    @staticmethod
    def claims(resource, resource_type, profile):
        profiles = resource.get("meta", {}).get("profile", []) if isinstance(resource, dict) else []
        return isinstance(resource, dict) and resource.get("resourceType") == resource_type \
            and isinstance(profiles, list) and profile in profiles

    def official(self, raw, resources):
        """Official findings, and whether any states that a check was skipped. Raises when unavailable."""
        outcome = self.engine.validate(raw)
        if self.terminology is not None and private_checks_unavailable(outcome):
            raise ValueError("Required checks unavailable")
        map_issue = issue_diagnostic if self.terminology is None else private_issue_diagnostic
        diagnostics = [map_issue(issue, resources) for issue in outcome["issue"]]
        return diagnostics, any(item["rule"] in NOT_EVALUATED for item in diagnostics)

    def validate_questionnaire(self, raw):
        """Validate authoring content without broadening the exchange admission route."""
        purpose = "questionnaire"
        try:
            resource = strict_json(raw)
        except (ValueError, UnicodeError, RecursionError):
            return self.report(raw, purpose, "invalid", [diagnostic(
                "error", "trove", "invalid-json", "", "The resource is not JSON within the validation limits.")])
        if not self.claims(resource, "Questionnaire", QUESTIONNAIRE_PROFILE):
            return self.report(raw, purpose, "invalid", [diagnostic(
                "error", "trove", "profile-required", "Questionnaire.meta.profile",
                "The resource must be a Questionnaire that claims the Grove Questionnaire profile.")])
        try:
            diagnostics = [diagnostic(GROVE_SEVERITIES.get(issue.severity, "error"), "grove", issue.rule, issue.path, issue.message,
                                      translation_language(resource, issue.path)) for issue in self.questionnaire_rules(resource)]
        except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
            diagnostics = [diagnostic("error", "grove", "questionnaire-rules", "Questionnaire",
                                      "The Grove Questionnaire rules cannot read this resource.")]
        try:
            official, not_evaluated = self.official(raw, {"Questionnaire": ("Questionnaire", resource)})
        except (OSError, ValueError, http.client.HTTPException, subprocess.SubprocessError):
            # A definite rule failure stays invalid; otherwise nothing establishes validity.
            return self.report(raw, purpose, "invalid" if assessed(diagnostics) == "invalid" else "unavailable", diagnostics)
        diagnostics += official
        return self.report(raw, purpose, assessed(diagnostics, not_evaluated), diagnostics)

    def validate_questionnaire_response(self, raw):
        """Validate one response against its exact Questionnaire with the official validator.

        The engine's single-resource route cannot resolve a study's Questionnaire, so one offline
        validator process loads both documents into its context. The input is a collection Bundle
        framed exactly as the server builds it, so each document's original bytes are validated.
        """
        purpose = "questionnaire-response"
        try:
            documents = pair_documents(raw)
            resources = [strict_json(document) for document in documents]
        except (ValueError, UnicodeError, RecursionError):
            return self.report(raw, purpose, "invalid", [diagnostic(
                "error", "trove", "pair-input", "", "The input must be a collection Bundle of a Grove Questionnaire and a "
                "Grove QuestionnaireResponse, framed exactly as documented.")])
        if not (self.claims(resources[0], "Questionnaire", QUESTIONNAIRE_PROFILE)
                and self.claims(resources[1], "QuestionnaireResponse", RESPONSE_PROFILE)):
            return self.report(raw, purpose, "invalid", [diagnostic(
                "error", "trove", "pair-input", "", "The input must be a collection Bundle of a Grove Questionnaire and a "
                "Grove QuestionnaireResponse, framed exactly as documented.")])
        try:
            outcomes = self.pair_outcomes(documents)
            if self.terminology is not None and any(private_checks_unavailable(outcome) for outcome in outcomes):
                raise ValueError("Required checks unavailable")
        except (OSError, ValueError, TypeError, KeyError, RecursionError, http.client.HTTPException, subprocess.SubprocessError):
            return self.report(raw, purpose, "unavailable")
        named = {"Questionnaire": ("Questionnaire", resources[0]), "QuestionnaireResponse": ("QuestionnaireResponse", resources[1])}
        map_issue = issue_diagnostic if self.terminology is None else private_issue_diagnostic
        diagnostics = [map_issue(issue, named) for outcome in outcomes for issue in outcome["issue"]]
        return self.report(raw, purpose, assessed(diagnostics, any(item["rule"] in NOT_EVALUATED for item in diagnostics)),
                           diagnostics)

    def pair_outcomes(self, documents):
        """One offline validator process over both documents; raises unless its outcomes are trustworthy.

        The reusable engine is stopped first so that both Java processes never share the memory limit;
        `respond` starts it again after the result is delivered.
        """
        started = time.monotonic()
        try:
            self.engine.close()
        except (OSError, subprocess.SubprocessError):
            log_pair_stage("stop-engine", "failed", started)
            raise
        return self.run_pair(documents)

    def restart_engine(self, report_timing=False):
        """Start the reusable engine; on failure the next request starts it, and `/health` reports it unready."""
        started = time.monotonic()
        outcome = "failed"
        try:
            self.engine.start()
            outcome = "ready"
        except (OSError, ValueError, http.client.HTTPException, subprocess.SubprocessError):
            pass
        finally:
            if report_timing:
                log_pair_stage("restore-engine", outcome, started)

    def run_pair(self, documents):
        started = time.monotonic()
        child_ms = None
        classification = "preparation-failed"
        try:
            if self.terminology is not None:
                self.terminology.require_ready()
            with tempfile.TemporaryDirectory(prefix="validator-pair-") as directory:
                paths = [Path(directory) / "1-questionnaire.json", Path(directory) / "2-response.json"]
                for path, document in zip(paths, documents):
                    path.write_bytes(document)
                output = Path(directory) / "outcome.json"
                command = self.engine.command(tuple(map(str, paths)), output)
                child_started = time.monotonic()
                classification = "child-launch-failed"
                try:
                    result = subprocess.run(
                        command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        preexec_fn=bound_child_output, timeout=TIMEOUT, check=False, env=self.engine.child_environment(),
                    )
                except subprocess.TimeoutExpired:
                    classification = "child-timeout"
                    raise
                finally:
                    child_ms = elapsed_ms(child_started)
                if result.returncode not in (0, 1):
                    classification = "child-signaled" if result.returncode < 0 else "child-exit-failed"
                    raise ValueError("Validator result unavailable")
                classification = "outcome-missing"
                if not output.is_file() or output.is_symlink():
                    raise ValueError("Validator result unavailable")
                classification = "outcome-rejected"
                with output.open("rb") as file:
                    value = strict_json(file.read(MAX_OUTCOME + 1), maximum=MAX_OUTCOME)
                entries = value.get("entry") if isinstance(value, dict) and value.get("resourceType") == "Bundle" else None
                if not isinstance(entries, list) or len(entries) != 2 or not all(isinstance(entry, dict) for entry in entries):
                    raise ValueError("Validator result unavailable")
                outcomes = [entry.get("resource") for entry in entries]
                if not all(
                    isinstance(outcome, dict) and outcome.get("resourceType") == "OperationOutcome"
                    and outcome_has_valid_issues(outcome)
                    and [extension.get("valueString") for extension in outcome.get("extension", [])
                         if isinstance(extension, dict) and extension.get("url") == FILE_EXTENSION] == [str(path)]
                    for outcome, path in zip(outcomes, paths)
                ):
                    raise ValueError("Validator result unavailable")
                errors = any(issue["severity"] in ("fatal", "error") for outcome in outcomes for issue in outcome["issue"])
                if result.returncode == 1 and not errors:
                    classification = "outcome-exit-mismatch"
                    raise ValueError("Validator result unavailable")
                if self.terminology is not None:
                    classification = "terminology-unavailable"
                    self.terminology.require_ready()
                classification = "temporary-files-cleanup-failed"
            classification = "outcomes-received"
            return outcomes
        finally:
            log_pair_stage("validate", classification, started, child_ms)


def pair_documents(raw):
    """The exact Questionnaire and response bytes of a pair Bundle, including surrounding whitespace; raises unless
    framed exactly."""
    strict_json(raw)
    text = raw.decode("utf-8", errors="strict")
    if not text.startswith(PAIR_PREFIX) or not text.endswith(PAIR_SUFFIX):
        raise ValueError("pair framing")
    decoder = json.JSONDecoder()
    whitespace = " \t\n\r"

    def document(start):
        _, end = decoder.raw_decode(text, len(text) - len(text[start:].lstrip(whitespace)))
        return len(text) - len(text[end:].lstrip(whitespace))

    middle = document(len(PAIR_PREFIX))
    if not text.startswith(PAIR_INFIX, middle):
        raise ValueError("pair framing")
    end = document(middle + len(PAIR_INFIX))
    if end != len(text) - len(PAIR_SUFFIX):
        raise ValueError("pair framing")
    return [text[len(PAIR_PREFIX):middle].encode(), text[middle + len(PAIR_INFIX):end].encode()]


class Handler(http.server.BaseHTTPRequestHandler):
    # Deliberately single-process/single-request: no unbounded threads or Java processes.
    protocol_version = "HTTP/1.0"

    def setup(self):
        super().setup()
        self.connection.settimeout(10)
        # This server is deliberately single-threaded. Bound the *whole* header/body
        # read, rather than letting a slow sender renew a socket timeout indefinitely.
        signal.signal(signal.SIGALRM, self.read_timeout)
        signal.alarm(10)

    @staticmethod
    def read_timeout(signum, frame):
        raise TimeoutError()

    def finish(self):
        signal.alarm(0)
        super().finish()

    def log_message(self, *args):
        pass

    def send_error(self, code, message=None, explain=None):
        self.send_result(code, {"code": "invalid_request"})

    def send_result(self, status, result):
        data = json.dumps(result, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def do_POST(self):
        lengths = self.headers.get_all("Content-Length", [])
        if self.path not in ROUTES or self.headers.get_all("Transfer-Encoding") or len(lengths) != 1:
            self.send_result(400, {"code": "invalid_request"})
            return
        if len(lengths[0]) > len(str(MAX_BODY)) or not lengths[0].isascii() or not lengths[0].isdigit() or not 0 < int(lengths[0]) <= MAX_BODY:
            self.send_result(413, {"code": "invalid_request"})
            return
        if self.headers.get_all("Content-Type") != ["application/fhir+json"]:
            self.send_result(415, {"code": "invalid_request"})
            return
        deadline = time.monotonic() + 10
        chunks = []
        remaining = int(lengths[0])
        while remaining:
            available = deadline - time.monotonic()
            if available <= 0:
                self.send_result(408, {"code": "invalid_request"})
                return
            self.connection.settimeout(available)
            chunk = self.rfile.read1(min(remaining, 65536))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        raw = b"".join(chunks)
        if len(raw) != int(lengths[0]):
            self.send_result(400, {"code": "invalid_request"})
            return
        signal.alarm(0)
        self.server.validator.respond(self.path, raw, self.send_result)

    def do_GET(self):
        ready = self.path == "/health" and self.server.validator.healthy()
        self.send_result((200 if ready else 503) if self.path == "/health" else 404, {"ready": ready})


class Server(http.server.HTTPServer):
    request_queue_size = 2

    def handle_error(self, request, client_address):
        # Never print arbitrary parser exceptions or request content to process logs.
        pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--stdin", action="store_true")
    purpose = parser.add_mutually_exclusive_group()
    purpose.add_argument("--questionnaire", action="store_true", help="validate a Questionnaire in stdin mode")
    purpose.add_argument("--questionnaire-response", action="store_true",
                         help="validate a Bundle of a Questionnaire and its QuestionnaireResponse in stdin mode")
    purpose.add_argument("--questionnaire-response-structure", action="store_true",
                         help="validate one QuestionnaireResponse without its Questionnaire in stdin mode")
    arguments = parser.parse_args()
    if (arguments.questionnaire or arguments.questionnaire_response or arguments.questionnaire_response_structure) \
            and not arguments.stdin:
        parser.error("--questionnaire, --questionnaire-response and --questionnaire-response-structure require --stdin")
    # Applies to stdin mode as well as the HTTP handler.
    signal.signal(signal.SIGALRM, Handler.read_timeout)
    try:
        validator = Validator()
    except Exception:
        print("Validator initialization failed.", file=sys.stderr)
        return 2
    try:
        if arguments.stdin:
            route = ROUTES[3] if arguments.questionnaire_response_structure else ROUTES[2] if arguments.questionnaire_response \
                else ROUTES[1] if arguments.questionnaire else ROUTES[0]
            replies = []
            validator.respond(route, sys.stdin.buffer.read(MAX_BODY + 1), lambda *reply: replies.append(reply), restore=False)
            status, result = replies[0]
            print(json.dumps(result, separators=(",", ":"), ensure_ascii=False))
            return 0 if status == 200 else 1 if status == 422 else 2
        with Server(("0.0.0.0", 8080), Handler) as server:
            server.validator = validator
            server.serve_forever()
    finally:
        validator.close()


if __name__ == "__main__":
    sys.exit(main())
