#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Divide the server test suites among CI jobs and merge the line coverage those jobs report."""

from collections import defaultdict
from pathlib import Path
import argparse
import re
import sys


# Seconds that the slowest suites took against the real services. They only balance the shards: every
# listed suite is assigned with or without an entry, and an outdated entry cannot leave a test out.
SUITE_SECONDS = {
    "TroveServerTests.DatabaseRuntimePrivilegesTests": 581,
    "TroveServerTests.StudyExportGrantPagingTests": 276,
    "TroveServerTests.AuthIntegrationTests": 224,
    "TroveServerTests.StudyExportPrivilegesTests": 219,
    "TroveServerTests.QuestionnaireResponseValidationTests": 212,
    "TroveServerTests.AuditScopeTests": 192,
    "TroveServerTests.ReceiverRevisionCorpusTests": 171,
    "TroveServerTests.AuthoringJobTests": 105,
    "TroveServerTests.FrozenCaptureIntegrityTests": 93,
    "TroveServerTests.OutboundTransportTests": 90,
    "TroveServerTests.StudyExportBrowserDownloadTests": 89,
    "TroveServerTests.StudyDataBoundaryTests": 82,
    "TroveServerTests.ClinicalRecordAttachmentTests": 77,
    "TroveServerTests.HostedAuthoringFlowTests": 68,
    "TroveServerTests.ClinicalCapacityTests": 67,
    "TroveServerTests.HostedCandidateAdministrationTests": 65,
    "TroveServerTests.StudyExportCaptureSchemaTests": 64,
    "TroveServerTests.StudyDataWalkTests": 62,
    "TroveServerTests.InferenceConnectionServiceTests": 62,
}
DEFAULT_SUITE_SECONDS = 9
# The first shard also runs the offline validator resource checks and the recovered artifact query checks.
FIRST_SHARD_SECONDS = 400

# A line of `swift test list`, such as `TroveServerTests.AuditScopeTests/adminAllowedActions()`.
TEST = re.compile(r"([A-Za-z_]\w*\.[A-Za-z_]\w*(?:/[A-Za-z_]\w*)*)/[A-Za-z_]\w*\([^/]*\)")


def listed_suites(path: Path) -> set[str]:
    suites = set()
    for line in path.read_text().splitlines():
        match = TEST.fullmatch(line)
        # XCTest methods and ambiguous names have another form, which the shard filter would not select.
        if match is None:
            raise ValueError(f"Unsupported test identity, put the test in a suite or rename the overload: {line}")
        suites.add(match[1])
    return suites


def assign(suites: set[str], shards: int) -> list[list[str]]:
    """Assign every suite to exactly one shard, longest first to the shard with the least work."""
    if not 1 <= shards <= len(suites):
        raise ValueError("Every shard needs at least one suite")
    load = [FIRST_SHARD_SECONDS if index == 0 and shards > 1 else 0 for index in range(shards)]
    plan: list[list[str]] = [[] for _ in range(shards)]
    for suite in sorted(suites, key=lambda suite: (-SUITE_SECONDS.get(suite, DEFAULT_SUITE_SECONDS), suite)):
        shard = load.index(min(load))
        plan[shard].append(suite)
        load[shard] += SUITE_SECONDS.get(suite, DEFAULT_SUITE_SECONDS)
    if not all(plan):
        raise ValueError("Every shard needs at least one suite")
    return plan


def suite_filter(suites: list[str]) -> str:
    """Return the `--filter` pattern that selects the tests of these suites, without their nested suites."""
    return "^(?:" + "|".join(map(re.escape, suites)) + r")/\w+\("


def merge_coverage(paths: list[Path]) -> str:
    """Add up the line counts of LCOV reports that were measured with the same binary."""
    counts: defaultdict[str, defaultdict[int, int]] = defaultdict(lambda: defaultdict(int))
    for path in paths:
        source: str | None = None
        for record in path.read_text().splitlines():
            if record.startswith("SF:"):
                source = record[3:]
                counts[source]
            elif record.startswith("DA:"):
                if source is None:
                    raise ValueError(f"{path}: a line count has no source file")
                line, count = record[3:].split(",")[:2]
                counts[source][int(line)] += int(count)
            elif record == "end_of_record":
                source = None
    report = []
    for source, lines in sorted(counts.items()):
        report.append(f"SF:{source}")
        report.extend(f"DA:{line},{count}" for line, count in sorted(lines.items()))
        report.append(f"LF:{len(lines)}")
        report.append(f"LH:{sum(count > 0 for count in lines.values())}")
        report.append("end_of_record")
    return "\n".join(report) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    filter_command = commands.add_parser("filter", help="print the test filter of one shard")
    filter_command.add_argument("tests", type=Path)
    filter_command.add_argument("--shard", type=int, required=True)
    filter_command.add_argument("--shards", type=int, required=True)
    merge_command = commands.add_parser("merge-coverage", help="print the merged line coverage")
    merge_command.add_argument("reports", type=Path, nargs="+")
    arguments = parser.parse_args()
    try:
        if arguments.command == "filter":
            if not 1 <= arguments.shard <= arguments.shards:
                raise ValueError("The shard must be between one and the number of shards")
            plan = assign(listed_suites(arguments.tests), arguments.shards)
            print(suite_filter(plan[arguments.shard - 1]))
        else:
            sys.stdout.write(merge_coverage(arguments.reports))
    except (OSError, ValueError) as error:
        print(f"Server test shards failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
