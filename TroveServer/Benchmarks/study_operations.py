#!/usr/bin/env python3
"""Status, study data and export latency on a uniquely owned disposable stack, idle and during uploads.

Uses the receiver, runtime database role, object store and full IG validator of the authenticated benchmark.
"""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import argparse
from concurrent.futures import ThreadPoolExecutor
import io
import json
import os
import platform
import threading
import time
import uuid

from authenticated import (BenchmarkCheckpoint, RequestTiming, bounded_integer, bounded_request_rate, check_upload_authority,
                           latency_summary, prepare_workload, request_groups, run_uploads, storage_snapshot, upload,
                           wait_for_arrival)
from frozen_export import PAGE_SIZE as INDEX_PAGE, verify_download, verify_index
from verify_process_restart import add_stack_arguments, request, require, run_verification

STATUS_PAGE = 25
DATA_PAGE = 100
READER = "study-operations@example.com"
READER_ROLES = ("researcher", "data-reader", "principal-investigator")
MINIMUM_LOADED_ROUNDS = 20
TAIL_SAMPLES = 100


class OperationsCheckpoint(BenchmarkCheckpoint):
    researchers = {READER: READER_ROLES}

    def __init__(self, args):
        super().__init__(args)
        self.observed = []

    def finish_phase(self):
        """The sampled maxima since the last call. Starts a new observation for the next phase."""
        self.observed.append(dict(self.memory))
        self.memory.update(dict.fromkeys(self.memory, 0))
        return self.observed[-1]

    def cleanup(self):
        # The summary of the stack covers the whole run.
        self.finish_phase()
        for name in self.memory:
            self.memory[name] = (sum if name.endswith("Samples") else max)(phase[name] for phase in self.observed)
        super().cleanup()


class Measurements:
    """Request durations and response sizes per operation."""

    def __init__(self):
        self.durations = {}
        self.sizes = {}

    def measure(self, operation, send):
        started = time.monotonic()
        body = send()
        self.durations.setdefault(operation, []).append((time.monotonic() - started) * 1000)
        self.sizes.setdefault(operation, []).append(len(body))
        return body

    def report(self):
        return {operation: {**latency_summary(samples), "requests": len(samples), "largestResponseBytes": max(self.sizes[operation])}
                for operation, samples in self.durations.items()}


def capture_request():
    return {"requestId": str(uuid.uuid4()), "versions": "current"}


def paged(fetch, *, page_size, items, cursor):
    """Read every page and require each one to respect its limit."""
    collected, position = [], None
    while True:
        page = json.loads(fetch(position))
        require(len(page[items]) <= page_size, f"A page of {items} exceeds its limit")
        collected += page[items]
        following = page.get(cursor)
        if following is None:
            return collected
        require(len(page[items]) == page_size and following != position, f"The cursor of {items} does not advance")
        position = following


def read_study(stack, token, study, measurements):
    """Every status and data page, then one export from capture to the verified archive."""
    base = f"{stack.api}/studies/{study}"

    def fetch(operation, path, method="GET", body=None):
        return measurements.measure(operation, lambda: request(base + path, method, body, token))

    participants = paged(
        lambda after: fetch("status page", f"/participants?limit={STATUS_PAGE}" + (f"&after={after}" if after else "")),
        page_size=STATUS_PAGE, items="items", cursor="nextAfter")
    require(len({item["enrollmentId"] for item in participants}) == len(participants) == stack.args.participants,
            "The status pages do not list every enrollment once")
    records = paged(
        lambda before: fetch("data page", f"/data?limit={DATA_PAGE}" + (f"&before={before}" if before else "")),
        page_size=DATA_PAGE, items="records", cursor="nextBefore")
    created = json.loads(fetch("export creation", "/exports", "POST", capture_request()))
    export = f'/exports/{created["id"]}'
    manifest = json.loads(fetch("export execution", export + "/execution?background=false", "POST"))
    require(manifest["status"] == "ready" and manifest["recordCount"] == created["outputCount"],
            "The export does not hold the records it captured")
    verify_index(lambda offset: json.loads(fetch("export index page", f"{export}/records?offset={offset}&limit={INDEX_PAGE}")),
                 created["id"], manifest["recordCount"])
    verify_download(io.BytesIO(fetch("export download", export + "/download")), manifest)
    return len(records), manifest["recordCount"]


def ready_export(stack, token, study):
    base = f"{stack.api}/studies/{study}/exports"
    export = json.loads(request(base, "POST", capture_request(), token))["id"]
    request(f"{base}/{export}/execution?background=false", "POST", token=token)
    return export


def check_page_limits(stack, token, study):
    base = f"{stack.api}/studies/{study}"
    export = ready_export(stack, token, study)
    for path in (f"/participants?limit={STATUS_PAGE + 1}", f"/data?limit={DATA_PAGE + 1}", f"/exports/{export}/records?limit={INDEX_PAGE + 1}"):
        request(base + path, token=token, expected=400)


class RefusedExports:
    """Exports of one study that a role check or a failed audit must refuse without releasing content."""

    def __init__(self, stack, reader, study, denied):
        self.stack, self.reader, self.denied = stack, reader, denied
        self.study = str(uuid.UUID(study))
        self.base = f"{stack.api}/studies/{study}/exports"
        self.captured = json.loads(request(self.base, "POST", capture_request(), reader))["id"]
        self.ready = ready_export(stack, reader, study)
        self.retained = self.state()
        self.rounds = 0
        # Every export audit of this study now fails; uploads and the other study write their audits as before.
        stack.sql(f"""CREATE TRIGGER benchmark_reject_export_audit BEFORE INSERT ON audit_events FOR EACH ROW
            WHEN (NEW.study_id = '{self.study}' AND NEW.action LIKE 'study.export.%')
            EXECUTE FUNCTION trove_reject_audit_mutation();""")

    def state(self):
        return self.stack.sql(f"""SELECT (SELECT count(*) FROM study_export_jobs WHERE study_id='{self.study}'),
            (SELECT count(*) FROM study_export_files f JOIN study_export_jobs j ON j.id=f.id WHERE j.study_id='{self.study}'),
            (SELECT count(*) FROM audit_events WHERE study_id='{self.study}' AND action LIKE 'study.export.%');""")

    def attempt(self):
        for token, status in [(token, 403) for token in self.denied] + [(self.reader, 500)]:
            for path, method, body in (("", "POST", capture_request()),
                                       (f"/{self.captured}/execution?background=false", "POST", None),
                                       (f"/{self.ready}/download", "GET", None)):
                problem = json.loads(request(self.base + path, method, body, token, expected=status))
                require(problem["status"] == status and not {"id", "outputCount", "records"}.intersection(problem),
                        "A refused export released content")
        self.rounds += 1

    def verify(self):
        require(self.state() == self.retained, "A refused export left a job, a file or an audit record")
        return {"rounds": self.rounds, "deniedRequests": 3 * len(self.denied) * self.rounds, "auditFailures": 3 * self.rounds}


def exercise(stack):
    args = stack.args
    stack.backend(1)
    researcher, studies, _, workloads = prepare_workload(stack)
    check_upload_authority(stack, workloads, researcher)
    reader = stack.token(READER)
    study, refused_study = studies
    groups = request_groups(len(workloads), args.events, 1)
    before, during = groups[:len(groups) // 2], groups[len(groups) // 2:]
    cancelled = threading.Event()

    def send_all(selected):
        started = time.monotonic()

        def submit(group, scheduled):
            dispatched = wait_for_arrival(started + scheduled, cancelled) - started
            upload(stack, workloads[group[0]], group[1])
            return RequestTiming(scheduled, dispatched, time.monotonic() - started)

        cancelled.clear()
        return run_uploads(submit, selected, concurrency=args.concurrency, rate=args.request_rate, cancelled=cancelled)

    stack.finish_phase()
    phases = {"uploads alone": {"uploads": send_all(before), "memory": stack.finish_phase()}}

    idle = Measurements()
    rounds = 0
    while rounds < args.rounds or not stack.memory["backendSamples"]:
        records, exported = read_study(stack, reader, study, idle)
        require(records == exported == len(before), "Status, data and export disagree about the accepted records")
        rounds += 1
    phases["reads alone"] = {"rounds": rounds, "reads": idle, "memory": stack.finish_phase()}
    check_page_limits(stack, reader, study)

    refused = RefusedExports(stack, reader, refused_study, [researcher, workloads[0]["token"]])
    stack.finish_phase()
    loaded = Measurements()
    rounds = 0
    with ThreadPoolExecutor(max_workers=1) as background:
        uploads = background.submit(send_all, during)
        try:
            while not uploads.done():
                records, exported = read_study(stack, reader, study, loaded)
                require(len(before) <= records <= exported <= len(groups), "A read lost an accepted record")
                refused.attempt()
                rounds += 1
        except BaseException:
            cancelled.set()
            raise
        timings = uploads.result()
    require(rounds >= MINIMUM_LOADED_ROUNDS, "Too few reads overlapped the uploads; raise --events or lower --request-rate")
    phases["reads during uploads"] = {"rounds": rounds, "reads": loaded, "uploads": timings, "memory": stack.finish_phase()}

    rows = storage_snapshot(stack)["rows"]
    require(rows["events"] == len(groups) and rows["grants"] == 2 * len(groups), "An upload was lost or duplicated")
    report = {name: summarize(phase) for name, phase in phases.items()}
    require(all(phase["memory"]["backendSamples"] > 0 for phase in report.values()), "A phase has no memory sample")
    stack.summary.update(
        passed=True, refusedExports=refused.verify(), phases=report,
        workload={"version": 1, "enrollments": len(workloads), "events": len(groups), "recordsBeforeReads": len(before),
                  "requestRate": args.request_rate, "concurrency": args.concurrency},
        host={"platform": platform.platform(), "machine": platform.machine(), "logicalCPUCount": os.cpu_count()})
    (stack.evidence / "study-operations.md").write_text(markdown(report))


def summarize(phase):
    result = {"memory": phase["memory"], "operations": phase["reads"].report() if "reads" in phase else {}}
    if "rounds" in phase:
        result["rounds"] = phase["rounds"]
    if "uploads" in phase:
        samples = [timing.request_milliseconds for timing in phase["uploads"]]
        result["operations"]["event upload"] = {**latency_summary(samples), "requests": len(samples)}
    return result


def markdown(report):
    lines = ["| Phase | Operation | Requests | p50 ms | p95 ms | p99 ms | Maximum ms | Largest response bytes | Server memory MiB |",
             "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for name, phase in report.items():
        memory = phase["memory"]["backendSampledMaxRSSBytes"] / 1024**2
        for operation, values in phase["operations"].items():
            size = f'{values["largestResponseBytes"]:,}' if "largestResponseBytes" in values else ""
            # The 99th percentile of fewer samples is their maximum.
            times = [f'{values[f"p{percentile}Milliseconds"]:.1f}' for percentile in (50, 95, 99)]
            if values["requests"] < TAIL_SAMPLES:
                times[2] = ""
            times.append(f'{max(values["samplesMilliseconds"]):.1f}')
            lines.append(f'| {name} | {operation} | {values["requests"]} | {" | ".join(times)} | {size} | {memory:.0f} |')
    return "\n".join(lines) + "\n"


def even_events(value):
    number = bounded_integer(2, 64)(value)
    if number % 2:
        raise argparse.ArgumentTypeError("Expected an even number; half of the events are uploaded before the reads")
    return number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_stack_arguments(parser)
    parser.add_argument("--participants", type=bounded_integer(STATUS_PAGE + 1, 32), default=STATUS_PAGE + 1,
                        help="Enrollments per study; at least one more than a status page holds")
    parser.add_argument("--events", type=even_events, default=16, help="Events per participant, half of them uploaded during the reads")
    parser.add_argument("--rounds", type=bounded_integer(1, 200), default=30, help="Rounds of reads without uploads")
    parser.add_argument("--concurrency", type=bounded_integer(1, 4), default=2)
    parser.add_argument("--request-rate", type=bounded_request_rate, default=2, help="Intended uploads per second")
    args = parser.parse_args()
    args.batch_size, args.capacity = 1, False
    os.umask(0o077)
    stack = OperationsCheckpoint(args)
    run_verification(stack, lambda: exercise(stack))
    print("PASS: status, data and export reads kept their limits, refused exports released nothing and every upload was accepted.")


if __name__ == "__main__":
    main()
