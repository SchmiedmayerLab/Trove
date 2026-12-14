#!/bin/bash
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

# Authors the bilingual Word fixture through a running development stack with this
# directory's Compose overlay and the validator overlay: the server stores the document,
# the restricted worker extracts it, the pinned validator reviews the candidate and the
# built CLI submits and applies it. Run from the repository root with the CLI path
# as the first argument, or with trove on PATH.
set -euo pipefail
trove="${1:-trove}"
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8180}"
SERVER_URL="${SERVER_URL:-http://127.0.0.1:8080/api/v0}"
REALM="${KEYCLOAK_REALM:-trove}"
DEV_CLIENT="${KEYCLOAK_DEV_CLIENT:-trove-dev-cli}"
DEV_USER="${KEYCLOAK_DEV_USER:-leland@example.com}"
DEV_PASSWORD="${KEYCLOAK_DEV_PASSWORD:-password123}"
fixtures=TroveAPI/Tests/Fixtures/Authoring
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fingerprint="${AUTHORING_EXTRACTOR_SHA256:-}"
if [[ -z "$fingerprint" ]]; then
    fingerprint="$(cd TroveInfrastructure/docker && COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml:../validator/compose.yaml:../authoring/compose.yaml}" \
        docker compose exec -T authoring-worker cat /worker/extractor-sha256)"
fi
[[ "$fingerprint" =~ ^[0-9a-f]{64}$ ]]
if command -v sha256sum >/dev/null; then
    source_digest="$(sha256sum "$fixtures/weekly.docx" | cut -d ' ' -f 1)"
else
    source_digest="$(shasum -a 256 "$fixtures/weekly.docx" | cut -d ' ' -f 1)"
fi

token="$(printf '%s' "$DEV_PASSWORD" | curl --fail --silent --show-error --request POST \
    "$KEYCLOAK_URL/realms/$REALM/protocol/openid-connect/token" \
    --data-urlencode grant_type=password --data-urlencode "client_id=$DEV_CLIENT" \
    --data-urlencode "username=$DEV_USER" --data-urlencode 'password@-' | jq --exit-status --raw-output '.access_token')"

authorized_curl() {
    printf 'Authorization: Bearer %s\n' "$token" | curl --header @- "$@"
}

call() {
    local method="$1" path="$2" output="$3"
    shift 3
    authorized_curl --fail-with-body --silent --show-error --request "$method" \
        --header 'Content-Type: application/json' --output "$output" "$@" "$SERVER_URL$path"
}

revision() {
    call GET "/studies/$study" "$work/study.json"
    jq --exit-status --raw-output '.draftRevision' "$work/study.json"
}

authoring() {
    printf '%s\n' "$token" | "$trove" authoring "$1" "$job" --study "$study" \
        --server "$SERVER_URL" --allow-insecure-loopback --token-stdin "${@:2}"
}

call GET /groups "$work/groups.json"
group="$(jq --exit-status --raw-output '.[0].id' "$work/groups.json")"
jq --null-input '{title: "Authoring verification", sourceLanguage: "en-US", icon: "doc"}' > "$work/create.json"
call POST "/groups/$group/studies" "$work/created.json" --data-binary "@$work/create.json"
study="$(jq --exit-status --raw-output '.id' "$work/created.json")"

jq '.instrument | .name = "Placeholder"
    | .data.questionnaire |= (fromjson | .title = "Unreviewed placeholder" | tojson)' \
    "$fixtures/weekly.json" > "$work/component.json"
call POST "/studies/$study/components/questionnaire" "$work/component-created.json" \
    --header "If-Match: \"$(revision)\"" --data-binary "@$work/component.json"
component="$(jq --exit-status --raw-output '.id' "$work/component-created.json")"
jq --exit-status --slurpfile proposal "$fixtures/weekly.json" \
    '.data.questionnaire != $proposal[0].instrument.data.questionnaire' "$work/component-created.json" > /dev/null

base="$(revision)"
jq --null-input --arg source "$(base64 < "$fixtures/weekly.docx" | tr -d '\n')" --arg request "$(uuidgen)" \
    '{requestId: ($request | ascii_downcase), format: "docx", sourceBase64: $source}' > "$work/source.json"
call POST "/studies/$study/authoring-jobs" "$work/job.json" --header "If-Match: \"$base\"" --data-binary "@$work/source.json"
job="$(jq --exit-status --raw-output '.id' "$work/job.json")"

call POST "/studies/$study/authoring-jobs/$job/extraction" "$work/extracted.json"
jq --exit-status --slurpfile expected "$fixtures/weekly.passages.json" \
    --arg extractor "sha256:$fingerprint" --arg digest "$source_digest" \
    '.status == "extracted" and .passages == $expected[0]
     and .extractorIdentity == $extractor and .sourceDigest == $digest' "$work/extracted.json" > /dev/null
echo "ok: the restricted worker extracted the reviewed bilingual passages"

jq --arg id "$component" '.componentId = $id' "$fixtures/weekly.json" > "$work/proposal.json"
authoring candidate --file "$work/proposal.json" > "$work/reviewed.json"
if ! jq --exit-status --slurpfile proposal "$work/proposal.json" \
    '.candidate.validation == "valid"
     and (.candidate.evidence | length) == ($proposal[0].scenarios | length)
     and all(.candidate.evidence[]; .status == "valid" and .behaviorMatched)' \
    "$work/reviewed.json" > /dev/null; then
    jq '.candidate | {validation, diagnostics, evidence}' "$work/reviewed.json" >&2
    echo "FAIL: the candidate did not pass the pinned validator and scenario review" >&2
    exit 1
fi
echo "ok: the candidate passed the pinned validator, paired responses and branch expectations"

review_sha256="$(jq --exit-status --raw-output '.reviewSHA256 | select(test("^[0-9a-f]{64}$"))' "$work/reviewed.json")"
questionnaire_digest="$(jq --exit-status --raw-output '.candidate.questionnaireDigest | select(test("^[0-9a-f]{64}$"))' "$work/reviewed.json")"
authoring apply --revision "$base" --digest "$questionnaire_digest" --review-sha256 "$review_sha256" > "$work/applied.json"
applied_revision="$(revision)"
[[ "$applied_revision" != "$base" ]]
call GET "/studies/$study/components/questionnaire/$component" "$work/stored-component.json"
jq --exit-status --slurpfile proposal "$work/proposal.json" --slurpfile applied "$work/applied.json" \
    --arg component "$component" --arg digest "$questionnaire_digest" \
    '$proposal[0].instrument as $expected
     | all(., $applied[0]; .id == $component and .sha256 == $digest
       and .name == $expected.name and .data == $expected.data
       and .administrationLanguages == $expected.administrationLanguages)' "$work/stored-component.json" > /dev/null
status=0
authoring apply --revision "$base" --digest "$questionnaire_digest" --review-sha256 "$review_sha256" \
    > "$work/stale-output.json" 2> "$work/stale-error.json" || status=$?
[[ "$status" == 12 && ! -s "$work/stale-output.json" ]]
jq --exit-status '.error.code == "conflict" and .error.httpStatus == 412' "$work/stale-error.json" > /dev/null
[[ "$(revision)" == "$applied_revision" ]]
call GET "/studies/$study/authoring-jobs/$job" "$work/final.json"
jq --exit-status --arg revision "$applied_revision" \
    --arg extractor "sha256:$fingerprint" --arg digest "$source_digest" \
    '.appliedRevision == $revision and .extractorIdentity == $extractor and .sourceDigest == $digest' "$work/final.json" > /dev/null
echo "ok: the reviewed candidate applied once at its revision and a stale apply returned 412"
