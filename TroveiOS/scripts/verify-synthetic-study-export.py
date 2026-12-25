# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Verify two CLI downloads of the single-study fixture against its expected archive contents."""

import argparse
import filecmp
import hashlib
import json
import tarfile
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def read_archive(path, questionnaire):
    files = []
    manifest = None
    records = {"Task": [], "QuestionnaireResponse": [], "Observation": []}
    definitions = []
    with tarfile.open(path, mode="r|") as archive:
        for member in archive:
            require(member.isfile() and manifest is None, "Expected regular files with manifest.json last")
            data = archive.extractfile(member).read()
            if member.name == "manifest.json":
                manifest = json.loads(data)
                continue
            files.append({"path": member.name, "byteCount": len(data), "sha256": sha256(data)})
            if member.name.startswith("definitions/") and member.name.split("/")[-1].startswith("questionnaire-"):
                definitions.append(data)
            for resource_type in records:
                if member.name.startswith(f"data/{resource_type}/") and member.name.endswith(".ndjson"):
                    records[resource_type].extend(json.loads(line) for line in data.splitlines())
    require(manifest is not None and manifest["formatVersion"] == 1, "Missing or unsupported archive manifest")
    require(manifest["files"] == files, "Archive file index, ordering or checksums differ")
    paths = {entry["path"] for entry in files}
    required = {"codebook.json", "clinical-membership.ndjson", "omission-counts.ndjson"}
    require(len(paths) == len(files) and required <= paths, "Invalid archive file set")
    require(definitions == [questionnaire], "The archive did not retain the exact published questionnaire")
    return manifest["capture"], records


def check_study(records):
    tasks = records["Task"]
    responses = records["QuestionnaireResponse"]
    require(sorted(response["language"] for response in responses) == ["de", "en-US"], "Expected one German and one English response")
    completed = [task for task in tasks if task["status"] == "completed"]
    require(len(completed) == len(responses), "Expected one completed task per response")
    for response in responses:
        require(response["resourceType"] == "QuestionnaireResponse", "Unexpected response resource type")
        reference = f"QuestionnaireResponse/{response['id']}/_history/{response['meta']['versionId']}"
        referencing = [task for task in completed
                       if any(output.get("valueReference", {}).get("reference") == reference for output in task["output"])]
        require(len(referencing) == 1, "A completed task did not reference its response")
        answers = {item["linkId"]: item["answer"] for item in response["item"]}
        require(list(answers) == ["visited", "drink"] and [answer["valueBoolean"] for answer in answers["visited"]] == [True]
                and answers["drink"][0]["valueCoding"]["code"] == "coffee",
                "The response does not match the submitted answers")

    expected = {"8867-4": ("/min", 73), "29463-7": ("kg", 72.5)}
    remaining = {"8867-4": 2, "29463-7": 1}
    observations = records["Observation"]
    require(len(observations) == sum(remaining.values()), "Expected two native heart-rate records and one Withings body-weight record")
    for observation in observations:
        require(observation["resourceType"] == "Observation", "Unexpected observation resource type")
        codes = {coding["code"] for coding in observation["code"]["coding"]}
        matches = codes & expected.keys()
        require(len(matches) == 1, "Missing, duplicate or ambiguous observation code")
        code = matches.pop()
        require(remaining[code] > 0, "Unexpected duplicate observation")
        remaining[code] -= 1
        unit, value = expected[code]
        quantity = observation["valueQuantity"]
        require((quantity["code"], quantity["value"]) == (unit, value), "Observation unit or value differs")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("archive", type=Path)
    parser.add_argument("replay", type=Path)
    parser.add_argument("questionnaire", type=Path)
    args = parser.parse_args()
    try:
        receipt = json.loads(args.receipt.read_bytes())
        with args.archive.open("rb") as archive:
            digest = hashlib.file_digest(archive, "sha256").hexdigest()
        require(receipt["status"] == "ready" and receipt["byteCount"] == args.archive.stat().st_size
                and receipt["sha256"] == digest, "Archive does not match the verified CLI receipt")
        require(filecmp.cmp(args.archive, args.replay, shallow=False), "The replay archive bytes differ")
        capture, records = read_archive(args.archive, args.questionnaire.read_bytes())
        require(all(capture[key] == receipt[key] for key in ("id", "studyId", "scope")), "Capture identity or scope differs")
        check_study(records)
    except (ValueError, OSError, KeyError, IndexError, tarfile.TarError) as error:
        parser.exit(1, f"Export verification failed: {error}\n")
    print("Verified the frozen archive, German and English tasks and responses, native heart rate, Withings body weight, and exact replay.")


if __name__ == "__main__":
    main()
