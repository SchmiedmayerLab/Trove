#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Require nonempty, successful execution in one or more Swift Testing xUnit reports."""

from pathlib import Path
import argparse
import json
import re
import sys
import xml.etree.ElementTree as ET


FULL_VALIDATOR_TESTS = {
    ("TroveServerTests.ClinicalRecordAttachmentTests", "recordWithAttachmentsPassesThePinnedFullValidator()"),
    ("TroveServerTests.ClinicalCapacityTests", "largerRecordPassesPinnedValidationWithRecomputedContentIdentity()"),
    ("TroveServerTests.RecordRepresentationConformanceTests", "fullValidatorAcceptsEnrollmentSnapshotsAndRepeatedRetractions()"),
    ("TroveServerTests.ClinicalEventBatchHTTPTests", "fullValidatorAdmitsAndReplaysAroundARejectedMember()"),
    ("TroveServerTests.ClientDeliveryRecoveryTests", "fullValidatorClientAndReceiverRecovery()"),
    ("TroveServerTests.RecordBundleRecoveryTests", "fullValidatorAcceptsPackedRecordsAndRetractions()"),
    ("TroveServerTests.ClinicalEventHTTPIntegrationTests", "oneEventTwoStudiesSafeRetriesWithdrawalAndApplicationRestart()"),
    ("TroveServerTests.ClinicalRetractionHTTPTests", "fullValidationRetractionInBothArrivalOrdersAndReceiptRecovery(retractionFirst:)"),
    ("TroveServerTests.FHIRClinicalDerivationTests", "pinnedPendingAndTargetKeepTheirReferenceSemantics()"),
    ("TroveServerTests.ReceiverRevisionCorpusTests", "completeRevisionSequenceAndRestart(index:)"),
    ("TroveServerTests.AuthoringJobTests", "bilingualCandidatePassesThePinnedValidatorAndApplies()"),
    ("TroveServerTests.MultilingualQuestionnaireValidationTests", "fullValidatorAcceptsBilingualQuestionnairesAndRejectsConflictingTranslations()"),
    ("TroveServerTests.QuestionnaireResponseValidationTests", "fullValidatorChecksResponsesAgainstTheirExactQuestionnaire()"),
    ("TroveServerTests.QuestionnaireResponseValidationTests", "fullValidatorChecksTaskResponseStructure()"),
    ("TroveServerTests.ProviderFixtureAdmissionTests", "officiallyValidatedStructuredProviderFixturesPassReceiverAdmission()"),
    ("TroveServerTests.SyntheticStudyScenarioTests", "bilingualStudyCollectsAndReplaysItsFrozenExport()"),
    ("TroveServerTests.HostedCandidateAdministrationTests", "reviewedHostedCandidateIsPublishedAndAdministered()"),
    # The real-store lane also starts the test directory.
    ("TroveServerTests.DirectoryLDAPTests", "findsPeopleByNamePrefixAndEmail(startTLS:)"),
    ("TroveServerTests.DirectoryLDAPTests", "returnsOnlyWhatIsAllowedAndDisclosed()"),
    ("TroveServerTests.DirectoryLDAPTests", "filterCharactersMatchOnlyThemselves()"),
    ("TroveServerTests.DirectoryLDAPTests", "limitsTheResults()"),
    ("TroveServerTests.DirectoryLDAPTests", "refusesAWrongPasswordAndAnUntrustedServer()"),
    ("TroveServerTests.DirectoryLDAPTests", "refusesACertificateForAnotherHostName()"),
}


def count(suite: ET.Element, name: str) -> int:
    value = suite.get(name)
    if value is None or re.fullmatch(r"[0-9]+", value) is None:
        raise ValueError(f"Missing or invalid {name} counter")
    return int(value)


def verify_suite(suite: ET.Element) -> tuple[int, int]:
    executed, skipped = count(suite, "tests"), count(suite, "skipped")
    if count(suite, "failures") or count(suite, "errors"):
        raise ValueError("The test report contains failures or errors")
    cases = list(suite)
    if any(case.tag != "testcase" for case in cases):
        raise ValueError("Unsupported test-suite content")
    if any(not case.get("classname") or not case.get("name") for case in cases):
        raise ValueError("A test case is missing its identity")
    if any(child.tag != "skipped" for case in cases for child in case):
        raise ValueError("The test report contains an unsuccessful or unsupported outcome")
    if any(len(case) > 1 for case in cases):
        raise ValueError("A test case contains multiple outcomes")
    observed_skips = sum(case.find("skipped") is not None for case in cases)
    # Swift Testing's tests counter excludes skipped tests and counts a
    # parameterized test once, not once per argument. Check the actual records.
    if skipped != observed_skips or executed != len(cases) - observed_skips:
        raise ValueError("Test counters do not match the recorded outcomes")
    if executed == 0:
        raise ValueError("No tests executed; empty and all-skipped selections cannot pass")
    return executed, skipped


def verify(path: Path | list[Path], expected_targets: set[str] | None = None, *, require_full_validator: bool = False,
           expected_tests: set[str] | None = None) -> tuple[int, int]:
    roots = [ET.parse(report).getroot() for report in ([path] if isinstance(path, Path) else path)]
    if any(root.tag != "testsuites" or not len(root) or any(suite.tag != "testsuite" for suite in root) for root in roots):
        raise ValueError("Expected Swift Testing results suites")
    suites = [suite for root in roots for suite in root]
    totals = [verify_suite(suite) for suite in suites]
    cases = [case for suite in suites for case in suite]
    identities = [(case.get("classname"), case.get("name")) for case in cases]
    if len(set(identities)) != len(identities):
        raise ValueError("Duplicate test identities across result suites")
    if expected_tests is not None and (difference := sorted(expected_tests ^ {f"{suite}.{name}" for suite, name in identities})):
        raise ValueError(f"The reports and the built tests differ in {len(difference)} tests: " + ", ".join(difference[:20]))
    if require_full_validator:
        executed = {(case.get("classname"), case.get("name")) for case in cases if case.find("skipped") is None}
        if missing := FULL_VALIDATOR_TESTS - executed:
            raise ValueError("Required full-validator tests missing or skipped: " + ", ".join(name for _, name in sorted(missing)))
    if expected_targets is not None:
        observed = {case.attrib["classname"].split(".", 1)[0] for case in cases}
        executed_targets = {case.attrib["classname"].split(".", 1)[0]
                            for case in cases if case.find("skipped") is None}
        if observed != expected_targets or executed_targets != expected_targets:
            raise ValueError("Every declared test target must execute; unexpected targets are not accepted")
    return sum(item[0] for item in totals), sum(item[1] for item in totals)


def package_targets(path: Path) -> tuple[str, set[str]]:
    package = json.loads(path.read_text())
    name = package["name"]
    targets = [target["name"] for target in package["targets"] if target["type"] == "test"]
    if (not targets or len(set(targets)) != len(targets)
            or any(not isinstance(value, str) or re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", value) is None
                   for value in [name, *targets])):
        raise ValueError("Invalid package or test-target names")
    return name, set(targets)


def coverage_objects(directory: Path, package: str, targets: set[str]) -> list[Path]:
    unified = directory / f"{package}PackageTests.xctest"
    separate = {directory / f"{target}.xctest" for target in targets}
    actual = set(directory.glob("*.xctest"))
    if actual == {unified}:
        bundles = [unified]
    elif actual == separate:
        bundles = sorted(separate)
    else:
        raise ValueError("Test bundles do not match the declared targets; missing or stale coverage inputs")
    objects = [bundle / "Contents/MacOS" / bundle.stem if bundle.is_dir() else bundle for bundle in bundles]
    if any(not binary.is_file() for binary in objects):
        raise ValueError("A declared test bundle has no coverage binary")
    return objects


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--package-description", type=Path)
    parser.add_argument("--binary-path", type=Path)
    parser.add_argument("--expected-tests", type=Path, help="`swift test list` output that the reports must match exactly")
    parser.add_argument("--require-full-validator", action="store_true")
    arguments = parser.parse_args()
    if arguments.binary_path and not arguments.package_description:
        parser.error("The binary path requires the package description")
    try:
        package, targets = package_targets(arguments.package_description) if arguments.package_description else (None, None)
        # The list separates nested suites and the test with slashes, the report uses periods.
        expected_tests = ({line.replace("/", ".") for line in arguments.expected_tests.read_text().splitlines()}
                          if arguments.expected_tests else None)
        executed, skipped = verify(arguments.reports, targets, require_full_validator=arguments.require_full_validator,
                                   expected_tests=expected_tests)
        if arguments.binary_path and package is not None and targets is not None:
            for binary in coverage_objects(arguments.binary_path, package, targets):
                print(binary)
    except (OSError, ET.ParseError, ValueError, KeyError, TypeError) as error:
        print(f"Swift test execution check failed: {error}", file=sys.stderr)
        return 1
    print(f"Swift Testing execution verified: {executed} executed, {skipped} skipped",
          file=sys.stderr if arguments.binary_path else sys.stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
