#!/usr/bin/env python3
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Run the collection capacity workloads and record their measurements with the host that produced them."""

from __future__ import annotations

import argparse
from collections.abc import Iterable
from dataclasses import dataclass
import json
import os
from pathlib import Path
import platform
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[2]
MEASUREMENT_NOTES = {
    "databaseAndWALBytesAtCapacity": "Includes the SQLite shared-memory file as well as the database and WAL."
}


@dataclass(frozen=True)
class Workload:
    name: str
    package: str
    test: str
    environment: dict[str, str]
    marker: str
    description: str


WORKLOADS = {
    "large-backlog": Workload(
        name="large-backlog",
        package="TroveAPI",
        test="CollectionBacklogWorkloadTests/pendingHistoryAbove64MiBCoexistsWithLiveCaptureAndRecoversReceiptsAfterRestart",
        environment={"TROVE_TEST_LARGE_BACKLOG": "1"},
        marker="TROVE_BACKLOG_WORKLOAD ",
        description=(
            "Pending HealthKit history above 64 MiB beside live capture in the client journal, "
            "recovered after reopening and drained through the generated client against a synthetic peer"
        ),
    ),
    **{
        f"{shape}-maximum": Workload(
            name=f"{shape}-maximum",
            package="TroveAPI",
            test="EventMaximaWorkloadTests/oneRequestAtTheLargestSettingsDeliversEveryRecord",
            environment={"TROVE_TEST_EVENT_MAXIMUM": shape},
            marker="TROVE_EVENT_MAXIMUM_WORKLOAD ",
            description=f"{content} in one request at the largest record, Bundle, envelope and batch settings",
        )
        for shape, content in (("record", "One 16 MiB record"), ("batch", "Sixteen 1 MiB records"))
    },
}


def report(output: Iterable[str], marker: str) -> dict:
    """The one JSON report a workload prints; a skipped or repeated workload fails."""
    lines = [line[len(marker):] for line in output if line.startswith(marker)]
    if len(lines) != 1:
        raise ValueError(f"Expected exactly one {marker.strip()} report, found {len(lines)}")
    value = json.loads(lines[0])
    if not isinstance(value, dict) or not value:
        raise ValueError(f"The {marker.strip()} report is not a JSON object")
    return value


def build_system() -> list[str]:
    # Swift 6.4 SwiftBuild includes Apple-only conditional dependencies on Linux; match scripts/check.
    return ["--build-system", "swiftbuild" if platform.system() == "Darwin" else "native"]


def test_command(workload: Workload) -> list[str]:
    return [
        "swift", "test", "--package-path", workload.package, *build_system(), "--force-resolved-versions",
        "--jobs", "4", "--no-parallel", "--filter", workload.test,
    ]


def command_output(arguments: list[str]) -> str:
    try:
        return subprocess.run(arguments, cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return "unavailable"


def host() -> dict:
    """The facts needed to compare runs: operating system, processor, memory, toolchain and source."""
    facts = {
        "system": platform.system(),
        "machine": platform.machine(),
        "logicalProcessors": os.cpu_count(),
        "swift": command_output(["swift", "--version"]).splitlines()[0],
        "commit": command_output(["git", "rev-parse", "HEAD"]),
        "uncommittedChanges": uncommitted_changes(),
        "buildConfiguration": "debug",
    }
    if platform.system() == "Darwin":
        facts.update(
            model=command_output(["sysctl", "-n", "hw.model"]),
            processor=command_output(["sysctl", "-n", "machdep.cpu.brand_string"]),
            memoryBytes=int(command_output(["sysctl", "-n", "hw.memsize"])),
            operatingSystem=f"macOS {platform.mac_ver()[0]} ({command_output(['sw_vers', '-buildVersion'])})",
        )
    else:
        facts.update(
            processor=linux_field(Path("/proc/cpuinfo"), "model name"),
            memoryBytes=int(linux_field(Path("/proc/meminfo"), "MemTotal").split()[0]) * 1024,
            operatingSystem=os_release(Path("/etc/os-release")),
        )
    return facts


def uncommitted_changes() -> bool | None:
    status = command_output(["git", "status", "--porcelain"])
    return None if status == "unavailable" else status != ""


def linux_field(path: Path, name: str) -> str:
    for line in path.read_text().splitlines():
        key, _, value = line.partition(":")
        if key.strip() == name:
            return value.strip()
    raise ValueError(f"{path} has no {name}")


def os_release(path: Path) -> str:
    for line in path.read_text().splitlines():
        if line.startswith("PRETTY_NAME="):
            return line.partition("=")[2].strip('"')
    raise ValueError(f"{path} has no PRETTY_NAME")


def run(workload: Workload, log: Path) -> dict:
    environment = os.environ | workload.environment
    with log.open("x", encoding="utf-8") as output, subprocess.Popen(
        test_command(workload), cwd=ROOT, env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, encoding="utf-8", errors="replace",
    ) as process:
        assert process.stdout is not None
        for line in process.stdout:
            output.write(line)
            output.flush()
            print(line, end="", flush=True)
        status = process.wait()
    if status != 0:
        raise RuntimeError(f"{workload.name} failed with exit status {status}; see {log}")
    with log.open(encoding="utf-8", errors="replace") as output:
        return report(output, workload.marker)


def markdown(results: dict) -> str:
    facts = results["host"]
    lines = [
        "# Collection Capacity",
        "",
        f"Host: {facts.get('model', facts['machine'])}, {facts['processor']}, {facts['logicalProcessors']} logical processors, "
        f"{facts['memoryBytes']:,} bytes of memory, {facts['operatingSystem']}.",
        f"Toolchain: {facts['swift']}, {facts['buildConfiguration']} build. Source: `{facts['commit']}`"
        + {True: " with uncommitted changes.", False: ".", None: "; working tree state unavailable."}[facts["uncommittedChanges"]],
    ]
    for name, measurement in results["workloads"].items():
        lines += ["", f"## {name}", "", WORKLOADS[name].description + ".", "", "| Measurement | Value |", "| --- | ---: |"]
        for key in sorted(measurement):
            value = measurement[key]
            shown = f"{value:,.1f}" if isinstance(value, float) else f"{value:,}" if isinstance(value, int) else str(value)
            lines.append(f"| `{key}` | {shown} |")
    if notes := results.get("measurementNotes"):
        lines.extend(["", *(f"- `{key}`. {note}" for key, note in notes.items())])
    return "\n".join(lines) + "\n"


def main(arguments: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workload", action="append", choices=sorted(WORKLOADS), help="Workloads to run; all by default.")
    parser.add_argument("--output", type=Path, default=Path("collection-capacity.json"), help="JSON result; Markdown is written beside it.")
    options = parser.parse_args(arguments)
    if options.output.is_symlink():
        parser.error(f"Output cannot be a symbolic link: {options.output}")
    output = options.output.resolve()
    if output.suffix != ".json":
        parser.error("--output must end in .json")
    summary = output.with_suffix(".md")
    logs = {name: output.with_name(f"{output.stem}-{name}.log") for name in options.workload or sorted(WORKLOADS)}
    for artifact in (output, summary, *logs.values()):
        if artifact.exists() or artifact.is_symlink():
            parser.error(f"Output already exists: {artifact}. Choose a fresh --output path.")
    output.parent.mkdir(parents=True, exist_ok=True)
    results = {"schemaVersion": 1, "host": host(), "measurementNotes": MEASUREMENT_NOTES, "workloads": {}}
    for name, log in logs.items():
        results["workloads"][name] = run(WORKLOADS[name], log)
    with output.open("x", encoding="utf-8") as stream:
        stream.write(json.dumps(results, indent=2, sort_keys=True) + "\n")
    with summary.open("x", encoding="utf-8") as stream:
        stream.write(markdown(results))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
