#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Require green checks on one commit and an approval boundary before a job may use release credentials."""

import argparse
import json
from pathlib import Path
import sys


class PendingChecks(ValueError):
    """The result can still change, so the caller may ask again."""


def required_checks(pages: object) -> set[str]:
    """The check names that the rules of the default branch require, from every page of the paginated answer."""
    if not isinstance(pages, list) or not all(isinstance(page, list) for page in pages):
        raise ValueError("Branch rules must be a list of pages")
    rules = [rule for page in pages for rule in page]
    checks = [check for rule in rules if rule["type"] == "required_status_checks" for check in rule["parameters"]["required_status_checks"]]
    # The gate accepts GitHub Actions runs by name, so a check bound to another integration cannot be verified here.
    if any(check.get("integration_id") is not None for check in checks):
        raise ValueError("A required check is bound to an integration, which the release gate does not verify")
    names = {check["context"] for check in checks}
    if not names:
        raise ValueError("The branch rules require no checks")
    return names


def verify_checks(names: set[str], pages: object, commit: str) -> None:
    """A later run of the same check replaces an earlier one, as on GitHub."""
    if not isinstance(pages, list):
        raise ValueError("Check runs must be a list of pages")
    runs = [run for page in pages for run in page["check_runs"]]
    # A page can repeat a run when the list changes during pagination, and the repeat hides another run.
    if {page["total_count"] for page in pages} != {len(runs)} or len({run["id"] for run in runs}) != len(runs):
        raise PendingChecks("The list of check runs is incomplete")
    latest: dict[str, dict[str, object]] = {}
    for run in runs:
        if run["head_sha"] != commit:
            raise ValueError("Check runs belong to another commit")
        if run["app"]["slug"] == "github-actions" and (run["name"] not in latest or run["id"] > latest[run["name"]]["id"]):
            latest[run["name"]] = run
    conclusions = {name: latest.get(name, {}).get("conclusion") for name in names}
    failed = sorted(name for name, conclusion in conclusions.items() if conclusion not in (None, "success"))
    if failed:
        raise ValueError("Required checks without success on this commit: " + ", ".join(failed))
    pending = sorted(name for name, conclusion in conclusions.items() if conclusion is None)
    if pending:
        raise PendingChecks("Required checks that have not finished: " + ", ".join(pending))


def verify_environment(environment: object, policies: object, name: str) -> None:
    """GitHub creates a missing environment without protection, so its protection is checked first."""
    if not isinstance(environment, dict) or environment.get("name") != name:
        raise ValueError(f"Environment {name} is missing")
    reviewers = [entry for rule in environment["protection_rules"] if rule["type"] == "required_reviewers" for entry in rule["reviewers"]]
    # JSON true is an int in Python, so it is excluded explicitly.
    if not reviewers or not all(type(entry["reviewer"]["id"]) is int for entry in reviewers):
        raise ValueError(f"Environment {name} has no required reviewer")
    if environment.get("can_admins_bypass") is not False:
        raise ValueError(f"Environment {name} lets administrators bypass its protection")
    if (environment.get("deployment_branch_policy") or {}).get("custom_branch_policies") is not True:
        raise ValueError(f"Environment {name} does not select its branches")
    # The count also covers policies on further pages.
    if not isinstance(policies, dict) or policies["total_count"] != 1 \
            or [(policy["type"], policy["name"]) for policy in policies["branch_policies"]] != [("branch", "main")]:
        raise ValueError(f"Environment {name} must accept the branch main and nothing else")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--rules", type=Path, required=True)
    parser.add_argument("--checks", type=Path, required=True)
    parser.add_argument("--environment-name", required=True)
    parser.add_argument("--environment", type=Path, required=True)
    parser.add_argument("--branch-policies", type=Path, required=True)
    arguments = parser.parse_args()
    try:
        names = required_checks(json.loads(arguments.rules.read_text()))
        policies = json.loads(arguments.branch_policies.read_text())
        verify_environment(json.loads(arguments.environment.read_text()), policies, arguments.environment_name)
        verify_checks(names, json.loads(arguments.checks.read_text()), arguments.commit)
    except PendingChecks as error:
        print(f"Release gate waits: {error}")
        return 3
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(f"Release gate failed: {error}", file=sys.stderr)
        return 1
    print("Required checks passed: " + ", ".join(sorted(names)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
