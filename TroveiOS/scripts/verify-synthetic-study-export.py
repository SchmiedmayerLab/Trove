# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Verify two CLI downloads of the single-study fixture against its expected archive contents."""

import argparse
from collections import Counter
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


def read_archive(path, questionnaires):
    files = []
    manifest = None
    records = {"Task": [], "QuestionnaireResponse": [], "Observation": [], "ClinicalMembership": []}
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
            if member.name == "clinical-membership.ndjson":
                records["ClinicalMembership"].extend(json.loads(line) for line in data.splitlines())
            for resource_type in ("Task", "QuestionnaireResponse", "Observation"):
                if member.name.startswith(f"data/{resource_type}/") and member.name.endswith(".ndjson"):
                    records[resource_type].extend(json.loads(line) for line in data.splitlines())
    require(manifest is not None and manifest["formatVersion"] == 1, "Missing or unsupported archive manifest")
    require(manifest["files"] == files, "Archive file index, ordering or checksums differ")
    paths = {entry["path"] for entry in files}
    required = {"codebook.json", "clinical-membership.ndjson", "omission-counts.ndjson"}
    require(len(paths) == len(files) and required <= paths, "Invalid archive file set")
    require(sorted(definitions) == sorted(questionnaires), "The archive did not retain the exact published questionnaires")
    return manifest["capture"], records


def check_home_vitals(response):
    require(response["language"] == "en-US", "Expected the Home Vitals response in en-US")
    items = response["item"]
    require([item["linkId"] for item in items] == ["body-weight", "blood-pressure"], "Unexpected Home Vitals items")
    measurements = items[1]["item"]
    require([item["linkId"] for item in measurements] == ["systolic", "diastolic"], "Expected both pressures in one group")
    for item, unit, value in [(items[0], "kg", 72.5), (measurements[0], "mm[Hg]", 118), (measurements[1], "mm[Hg]", 76)]:
        quantities = [answer["valueQuantity"] for answer in item["answer"]]
        require([(quantity["system"], quantity["code"], quantity["value"]) for quantity in quantities]
                == [("http://unitsofmeasure.org", unit, value)], "Unexpected Home Vitals answer")


def response_reference(receipt_id, version):
    return f"QuestionnaireResponse/{receipt_id}/_history/{version}"


def check_task_links(completed, responses, accepted_completions):
    links = {}
    for task in completed:
        task_id = task["id"]
        require(task_id not in links, "Duplicate completed task")
        outputs = task.get("output", [])
        require(len(outputs) == 1, "Each completed task must have exactly one response link")
        reference = outputs[0].get("valueReference", {}).get("reference")
        require(isinstance(reference, str), "A completed task has no response reference")
        links[task_id] = reference

    exported = [response_reference(response["id"], response["meta"]["versionId"]) for response in responses]
    require(len(set(exported)) == len(exported) and sorted(links.values()) == sorted(exported),
            "Completed task links do not match the exported response versions")
    if accepted_completions is not None:
        expected = {item["taskId"]: response_reference(item["receiptId"], item["version"])
                    for item in accepted_completions}
        require(len(expected) == len(accepted_completions) and links == expected,
                "Completed task links do not match the accepted occurrence and receipt versions")


def check_home_vitals_receipt(response, accepted_completions):
    receipts = [receipt for receipt in accepted_completions if receipt.get("homeVitals") is True]
    require(len(receipts) == 1, "Expected one independently identified Home Vitals receipt")
    receipt = receipts[0]
    require(response["id"] == receipt["receiptId"] and response["meta"]["versionId"] == str(receipt["version"]),
            "Home Vitals response differs from its accepted receipt version")
    system, participant = receipt["subjectSystem"], receipt["subjectId"]
    require(isinstance(system, str) and system and isinstance(participant, str) and participant
            and response["subject"] == {"type": "Patient", "identifier": {"system": system, "value": participant}},
            "Home Vitals response does not identify its accepted participant")


def check_study(records, home_vitals=None, accepted_completions=None, *, home_vitals_receipt_only=False):
    require(not home_vitals_receipt_only or home_vitals is not None, "Receipt-only scope requires Home Vitals")
    require(home_vitals is None or accepted_completions is not None, "Home Vitals verification requires accepted completions")
    tasks = records["Task"]
    responses = records["QuestionnaireResponse"]
    home_responses = [response for response in responses if home_vitals and response["questionnaire"] == home_vitals]
    require(len(home_responses) == int(home_vitals is not None), "Unexpected number of Home Vitals responses")
    bilingual = [response for response in responses if response not in home_responses]
    require(sorted(response["language"] for response in bilingual) == ["de", "en-US"], "Expected one German and one English response")
    completed = [task for task in tasks if task["status"] == "completed"]
    require(len(completed) == len(responses), "Expected one completed task per response")
    check_task_links(completed, responses, accepted_completions)
    for response in responses:
        require(response["resourceType"] == "QuestionnaireResponse", "Unexpected response resource type")
        if response in home_responses:
            check_home_vitals_receipt(response, accepted_completions)
            check_home_vitals(response)
            continue
        answers = {item["linkId"]: item["answer"] for item in response["item"]}
        require(list(answers) == ["visited", "drink"] and [answer["valueBoolean"] for answer in answers["visited"]] == [True]
                and answers["drink"][0]["valueCoding"]["code"] == "coffee",
                "The response does not match the submitted answers")

    observation_source = None if home_vitals_receipt_only else next(iter(home_responses), None)
    check_observations(records["Observation"], observation_source)


def check_observations(observations, home_response=None):
    loinc = "http://loinc.org"
    ucum = "http://unitsofmeasure.org"
    expected = Counter({("8867-4", False): 2, ("29463-7", False): 1})
    if home_response is not None:
        expected.update({("29463-7", True): 1, ("85354-9", True): 1})
        home_reference = response_reference(home_response["id"], home_response["meta"]["versionId"])
    seen = Counter()
    ids = set()

    def measurement_code(resource):
        codes = [coding["code"] for coding in resource["code"]["coding"] if coding["system"] == loinc]
        require(len(codes) == 1, "Expected one primary LOINC observation code")
        return codes[0]

    def quantity(resource):
        value = resource["valueQuantity"]
        require(value["system"] == ucum, "Expected a coded UCUM observation quantity")
        return value["code"], value["value"]

    for observation in observations:
        require(observation["resourceType"] == "Observation", "Unexpected observation resource type")
        identifier = observation["id"]
        require(isinstance(identifier, str) and identifier and identifier not in ids, "Missing or duplicate Observation ID")
        ids.add(identifier)
        code = measurement_code(observation)
        references = [link for link in observation.get("derivedFrom", []) if link.get("type") == "QuestionnaireResponse"
                      or link.get("reference", "").startswith("QuestionnaireResponse/")]
        is_task = bool(references)
        if is_task:
            require(home_response is not None and len(references) == 1 and references[0].get("reference") == home_reference
                    and "identifier" not in references[0], "Observation lineage does not match the exact Home Vitals response version")
            require(observation["subject"] == home_response["subject"], "Observation and Home Vitals response subjects differ")
        seen[code, is_task] += 1
        require(seen[code, is_task] <= expected[code, is_task], "Unexpected observation code, origin or count")
        if code == "85354-9":
            components = [(measurement_code(component), quantity(component)) for component in observation["component"]]
            require(not any(key.startswith("value") for key in observation) and sorted(components) == [
                ("8462-4", ("mm[Hg]", 76)), ("8480-6", ("mm[Hg]", 118))
            ], "Expected one blood-pressure panel with both exact component quantities")
        else:
            require(not observation.get("component"), "Expected a standalone scalar Observation")
            require(quantity(observation) == {"8867-4": ("/min", 73), "29463-7": ("kg", 72.5)}[code],
                    "Observation unit or value differs")
    require(seen == expected, "The expected native, Withings or Home Vitals observations are missing")


def check_source_versions(records, expected):
    require(isinstance(expected, dict) and set(expected) == {"healthkit", "withings"},
            "Expected independent HealthKit and Withings source versions")
    healthkit, withings = expected["healthkit"], expected["withings"]
    require(isinstance(healthkit, list) and isinstance(withings, list) and len(healthkit) == 2 and len(withings) == 1
            and len(set(healthkit + withings)) == 3, "Expected three distinct intake versions from HealthKit and Withings")
    versions = {}
    for member in records["ClinicalMembership"]:
        resource = member["resource"]
        if resource.startswith("Observation/"):
            require(resource not in versions, "Duplicate Observation membership")
            versions[resource] = member["version"]
    observations = records["Observation"]
    require(set(versions) == {f"Observation/{row['id']}" for row in observations} and len(set(versions.values())) == len(versions),
            "Frozen membership does not identify each Observation exactly once")
    code_by_source = {"8867-4": healthkit, "29463-7": withings}
    actual = {code: [] for code in code_by_source}
    for row in observations:
        if not row.get("derivedFrom"):
            for coding in row["code"]["coding"]:
                code = coding["code"]
                if coding["system"] == "http://loinc.org" and code in actual:
                    actual[code].append(versions[f"Observation/{row['id']}"])
    require(all(sorted(actual[code]) == sorted(versions) for code, versions in code_by_source.items()),
            "Native heart rate or Withings weight differs from the authorized intake versions")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("archive", type=Path)
    parser.add_argument("replay", type=Path)
    parser.add_argument("questionnaire", type=Path)
    parser.add_argument("--home-vitals", type=Path)
    parser.add_argument("--home-vitals-receipt-only", action="store_true",
                        help="Verify Home Vitals receipt and answers without derived clinical observations")
    parser.add_argument("--accepted-completions", type=Path)
    parser.add_argument("--source-versions", type=Path)
    args = parser.parse_args()
    if args.home_vitals_receipt_only and args.home_vitals is None:
        parser.error("--home-vitals-receipt-only requires --home-vitals")
    try:
        receipt = json.loads(args.receipt.read_bytes())
        with args.archive.open("rb") as archive:
            digest = hashlib.file_digest(archive, "sha256").hexdigest()
        require(receipt["status"] == "ready" and receipt["byteCount"] == args.archive.stat().st_size
                and receipt["sha256"] == digest, "Archive does not match the verified CLI receipt")
        require(filecmp.cmp(args.archive, args.replay, shallow=False), "The replay archive bytes differ")
        questionnaires = [args.questionnaire.read_bytes()]
        home_vitals = None
        if args.home_vitals is not None:
            home_bytes = args.home_vitals.read_bytes()
            questionnaires.append(home_bytes)
            instrument = json.loads(home_bytes)
            home_vitals = f"{instrument['url']}|{instrument['version']}"
        capture, records = read_archive(args.archive, questionnaires)
        require(all(capture[key] == receipt[key] for key in ("id", "studyId", "scope")), "Capture identity or scope differs")
        accepted = json.loads(args.accepted_completions.read_bytes()) if args.accepted_completions is not None else None
        if args.accepted_completions is not None:
            require(isinstance(accepted, list), "Expected an array of accepted completions")
        check_study(records, home_vitals, accepted, home_vitals_receipt_only=args.home_vitals_receipt_only)
        if home_vitals is not None:
            require(args.source_versions is not None, "Home Vitals verification requires independent intake versions")
        if args.source_versions is not None:
            check_source_versions(records, json.loads(args.source_versions.read_bytes()))
    except (ValueError, OSError, KeyError, IndexError, TypeError, tarfile.TarError) as error:
        parser.exit(1, f"Export verification failed: {error}\n")
    home_vitals_result = ""
    if home_vitals is not None:
        home_vitals_result = ", the Home Vitals receipt" if args.home_vitals_receipt_only else ", Home Vitals weight and blood pressure"
    print(f"Verified the frozen archive, German and English tasks and responses, native heart rate, Withings body weight"
          f"{home_vitals_result}, and exact replay.")


if __name__ == "__main__":
    main()
