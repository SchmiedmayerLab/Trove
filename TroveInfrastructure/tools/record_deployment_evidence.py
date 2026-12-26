# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Write the deployment evidence record of an environment (../evidence/record.schema.json).

    python3 tools/record_deployment_evidence.py --environment dev --candidate candidate.json \\
      --release-check digests --approvals approvals.json --checks index.tsv \\
      --configuration "site configuration=site.json" --entries entries.json --output evidence/aws-dev.json

--candidate      The published candidate's candidate.json. Its entry is verified when --release-check
                 names a passed check that compared the running commit and digests with it.
--approvals      GitHub's answer to repos/OWNER/NAME/actions/runs/RUN/approvals. Only the environment
                 and the state are recorded; who approved stays in GitHub. It can be repeated.
--checks         The results of the verification, one tab-separated line per check: time in UTC,
                 OK or another result, name, what it shows, output file and the SHA-256 of that
                 file. A later line of a name replaces an earlier one, and only OK is a pass.
--configuration  A purpose and a reviewed configuration file; only the file's digest is recorded.
--entries        Every other entry: {"region": {"value": "...", "checks": ["..."]}}. An entry with
                 checks is verified, one with "attestedBy" attested, and one with "planned": true
                 planned. An entry that is left out is unknown.

A record is refused when a named check did not pass, when it does not follow the schema and when it
contains an account ID, an ARN, an address or a resource ID.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import set_aws_revision  # noqa: E402

SCHEMA = Path(__file__).resolve().parents[1] / "evidence/record.schema.json"
DERIVED = ("release", "configuration", "approvals")
IDENTIFIERS = {
    "an ARN": r"\barn:",
    "an account ID": r"(?<![0-9A-Za-z])[0-9]{12}(?![0-9A-Za-z])",
    "an IPv4 address": r"(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9.])",
    "an IPv6 address": r"(?<![0-9A-Za-z:])(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}(?![0-9A-Za-z:])|[0-9a-fA-F]{1,4}::",
    "an email address": r"[^\s@]+@[^\s@]+\.[a-z]{2,}\b",
    "a resource ID": r"\b[a-z]{1,10}-[0-9a-f]{8}(?:[0-9a-f]{9})?\b|\b(?:AKIA|ASIA|AROA|AIDA)[0-9A-Z]{12,}\b",
}


class Refused(Exception):
    pass


def require(condition: object, message: str) -> None:
    if not condition:
        raise Refused(message)


def validate(value: object, schema: dict, root: dict, path: str = "record") -> None:
    """Check a value against the JSON Schema keywords that the record's schema uses; any other keyword is an error."""
    kinds = {"object": dict, "array": list, "string": str, "null": type(None)}
    for keyword, rule in schema.items():
        if keyword == "$ref":
            validate(value, root["$defs"][rule.removeprefix("#/$defs/")], root, path)
        elif keyword == "type":
            require(isinstance(value, kinds[rule]), f"{path} is not of type {rule}.")
        elif keyword == "const":
            require(type(value) is type(rule) and value == rule, f"{path} is not {rule!r}.")
        elif keyword == "enum":
            require(value in rule, f"{path} is none of {json.dumps(rule)}.")
        elif keyword == "pattern":
            require(not isinstance(value, str) or re.search(rule, value), f"{path} does not match {rule}.")
        elif keyword == "required":
            require(all(name in value for name in rule), f"{path} lacks {', '.join(sorted(set(rule) - set(value)))}.")
        elif keyword == "minProperties" or keyword == "minItems":
            require(len(value) >= rule, f"{path} is empty.")
        elif keyword == "properties":
            for name in set(rule) & set(value):
                validate(value[name], rule[name], root, f"{path}.{name}")
        elif keyword == "additionalProperties":
            for name in sorted(set(value) - set(schema.get("properties", {}))):
                require(rule is not False, f"{path} has the undefined field {name}.")
                validate(value[name], rule, root, f"{path}.{name}")
        elif keyword == "items":
            for index, item in enumerate(value):
                validate(item, rule, root, f"{path}[{index}]")
        elif keyword == "oneOf":
            failures = []
            for option in rule:
                try:
                    validate(value, option, root, path)
                except Refused as error:
                    failures.append(str(error))
            require(len(failures) == len(rule) - 1, f"{path} matches {len(rule) - len(failures)} of {len(rule)} forms: {' '.join(failures)}")
        elif keyword not in ("$schema", "$defs", "title", "description"):
            raise ValueError(f"The schema uses the unsupported keyword {keyword}")


def identifiers(value: object, path: str = "record") -> list[str]:
    """Name each place that contains an account ID, an ARN, an address or a resource ID, without repeating it."""
    if isinstance(value, dict):
        # A GitHub run ID may have as many digits as an account ID; the release entry is derived from the candidate.
        return [found for name, item in value.items() if (path, name) != ("record.entries.release.value", "run")
                for found in [*identifiers(name, f"{path} (field name)"), *identifiers(item, f"{path}.{name}")]]
    if isinstance(value, list):
        return [found for index, item in enumerate(value) for found in identifiers(item, f"{path}[{index}]")]
    # An image reference joins its repository and digest with the same sign as an email address.
    text = re.sub(r"@sha256:[0-9a-f]{64}\b", "", value) if isinstance(value, str) else ""
    return [f"{path} contains {name}" for name, pattern in IDENTIFIERS.items() if re.search(pattern, text)]


def check_results(path: Path) -> dict[str, dict[str, str]]:
    results = {}
    for line in path.read_text().splitlines():
        fields = line.split("\t")
        require(len(fields) >= 6, "A check result has fewer than six columns.")
        results[fields[2]] = {"checkedAt": fields[0], "result": fields[1], "sha256": fields[5]}
    return results


def record(environment: str, candidate: dict, release_check: str | None, approvals: list[Path], results: dict[str, dict[str, str]],
           configuration: dict[str, Path], entries: dict) -> dict:
    schema = json.loads(SCHEMA.read_text())
    names = list(schema["properties"]["entries"]["properties"])
    unknown = sorted(set(entries) - set(names) | set(entries) & set(DERIVED))
    require(not unknown, f"The entries file must not contain {', '.join(unknown)}.")

    def verified(value: object, checks: list[str]) -> dict:
        for name in checks:
            require(name in results, f"There is no result of the check {name}.")
            require(results[name]["result"] == "OK", f"The check {name} did not pass: {results[name]['result']}.")
        return {"status": "verified", "value": value,
                "checks": [{"name": name, **{key: results[name][key] for key in ("checkedAt", "sha256")}} for name in checks]}

    revision, digests, identity = set_aws_revision.candidate_values(candidate)
    release = {"commit": revision, "run": candidate["run"], "attempt": candidate["attempt"],
               **{name: f"{repository}@{digests[name]}" for name, (_, repository) in set_aws_revision.CANDIDATE.items()},
               "validatorIdentity": identity}
    filled = {"release": verified(release, [release_check]) if release_check else {"status": "planned", "value": release}}
    if configuration:
        filled["configuration"] = {"status": "attested", "attestedBy": "operator", "value": {
            purpose: "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest() for purpose, path in configuration.items()}}
    states = {}
    for path in approvals:
        for approval in json.loads(path.read_text()):
            for item in approval["environments"]:
                states[item["name"]] = approval["state"]
    if states:
        filled["approvals"] = {"status": "attested", "attestedBy": "GitHub, from the required reviewers of each environment", "value": states}
    for name, entry in entries.items():
        kinds = [key for key in ("checks", "attestedBy", "planned") if key in entry]
        require(set(entry) == {"value", *kinds} and len(kinds) == 1, f"The entry {name} needs a value and one of checks, attestedBy and planned.")
        if kinds == ["checks"]:
            filled[name] = verified(entry["value"], entry["checks"])
        elif kinds == ["attestedBy"]:
            filled[name] = {"status": "attested", **entry}
        else:
            require(entry["planned"] is True, f"The entry {name} is planned or it is not.")
            filled[name] = {"status": "planned", "value": entry["value"]}
    result = {"schemaVersion": 1, "environment": environment,
              "entries": {name: filled.get(name, {"status": "unknown", "value": None}) for name in names}}
    check(result)
    return result


def check(value: object) -> None:
    schema = json.loads(SCHEMA.read_text())
    validate(value, schema, schema)
    found = identifiers(value)
    require(not found, "; ".join(found) + ".")


def purpose_and_path(value: str) -> tuple[str, Path]:
    purpose, separator, path = value.partition("=")
    if not separator or not purpose or not path:
        raise argparse.ArgumentTypeError("expected PURPOSE=FILE")
    return purpose, Path(path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--release-check")
    parser.add_argument("--approvals", type=Path, action="append", default=[])
    parser.add_argument("--checks", type=Path, required=True)
    parser.add_argument("--configuration", type=purpose_and_path, action="append", default=[])
    parser.add_argument("--entries", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        result = record(args.environment, json.loads(args.candidate.read_text()), args.release_check, args.approvals,
                        check_results(args.checks), dict(args.configuration), json.loads(args.entries.read_text()))
        args.output.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n")
    except (Refused, OSError, KeyError, TypeError, ValueError, argparse.ArgumentTypeError) as error:
        print(f"No record was written: {error}", file=sys.stderr)
        return 1
    counts = {status: sum(entry["status"] == status for entry in result["entries"].values())
              for status in ("verified", "attested", "planned", "unknown")}
    print(f"Wrote {args.output}: " + ", ".join(f"{count} {status}" for status, count in counts.items()) + ".")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
