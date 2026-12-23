#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Reject missing, failed or unexpectedly skipped Build and Test jobs."""

from enum import StrEnum
import json
import re
import sys


class Result(StrEnum):
    SUCCESS = "success"
    FAILURE = "failure"
    CANCELLED = "cancelled"
    SKIPPED = "skipped"


COMPONENTS = {
    "api": "api",
    "server": "server",
    "web": "web",
    "ios": "ios",
    "ios_ui": "ios-ui",
    "infrastructure": "infrastructure",
}
SELECTORS = {*COMPONENTS, "devstack", "participant", "candidate"}
JOBS = {"changes", *COMPONENTS.values(), "api-macos", "dev-stack", "native-line-coverage", "coverage", "secret-scan", "vulnerability-scan"}
# A requested source commit runs on GitHub-hosted runners only; these jobs use self-hosted macOS runners.
SELF_HOSTED = {"api-macos", "ios", "ios-ui", "native-line-coverage", "coverage"}


def object_fields(value: object, label: str) -> dict[str, object]:
    if not isinstance(value, dict) or any(not isinstance(key, str) for key in value):
        raise ValueError(f"{label} must be an object with string keys")
    return dict(value)


def verify(value: object) -> list[str]:
    jobs = object_fields(value, "Job results")
    if jobs.keys() != JOBS:
        raise ValueError("Job inventory does not match the Build and Test gate")
    results: dict[str, Result] = {}
    for name in sorted(JOBS):
        raw = object_fields(jobs[name], name).get("result")
        if not isinstance(raw, str):
            raise ValueError(f"{name}: missing or invalid result")
        try:
            results[name] = Result(raw)
        except ValueError as error:
            raise ValueError(f"{name}: unsupported result") from error

    if results["changes"] != Result.SUCCESS:
        raise ValueError("Component detection did not succeed")
    outputs = object_fields(object_fields(jobs["changes"], "changes").get("outputs"), "Selectors")
    revision = outputs.pop("revision", "")
    if outputs.keys() != SELECTORS:
        raise ValueError("Selector inventory does not match the Build and Test gate")
    selected: dict[str, bool] = {}
    for name in sorted(SELECTORS):
        raw = outputs[name]
        if not isinstance(raw, str) or raw not in ("true", "false"):
            raise ValueError(f"{name}: selector must be the string true or false")
        selected[name] = raw == "true"
    candidate = selected.pop("candidate")
    if not isinstance(revision, str) or (re.fullmatch(r"[0-9a-f]{40}", revision) is not None) != candidate:
        raise ValueError("A requested source revision must be a full commit SHA")
    if candidate and any(selected[name] for name in ("participant", "ios", "ios_ui")):
        raise ValueError("A requested source revision selected a self-hosted job")

    required = {"changes", "secret-scan", "vulnerability-scan", *(job for selector, job in COMPONENTS.items() if selected[selector])}
    if not candidate and (selected["api"] or selected["participant"]):
        # The macOS job runs the Apple-only API tests and the participant package tests.
        required.add("api-macos")
    if any(selected[name] for name in ("server", "web", "infrastructure", "devstack")):
        required.add("dev-stack")
    if selected["ios"] or selected["ios_ui"]:
        required.add("native-line-coverage")
    if not candidate and required & {"api", "server", "web", "ios", "ios-ui", "dev-stack"}:
        required.add("coverage")

    for name, result in results.items():
        if result in (Result.FAILURE, Result.CANCELLED):
            raise ValueError(f"{name}: {result.value}")
        if candidate and name in SELF_HOSTED and result != Result.SKIPPED:
            raise ValueError(f"{name}: ran for a requested source revision")
        if name in required and result != Result.SUCCESS:
            raise ValueError(f"{name}: selected job did not succeed ({result.value})")
    return sorted(required)


def main() -> int:
    try:
        required = verify(json.load(sys.stdin))
    except (ValueError, TypeError) as error:
        print(f"CI verification failed: {error}", file=sys.stderr)
        return 1
    print("Required jobs passed: " + ", ".join(required))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
