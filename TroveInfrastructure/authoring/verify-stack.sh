#!/bin/bash
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

# Authors the bilingual Word fixture and checks the corresponding PDF extraction
# through a running development stack with this directory's Compose and validator
# overlays. The CLI creates and extracts both jobs, then submits and applies the
# Word candidate. Run from the repository root with the CLI path
# as the first argument, or with trove on PATH. Append --token-stdin to
# use an already issued fixture token with the isolated test server.
set -euo pipefail
trove="${1:-trove}"
auth="${2:-}"
if [[ $# -gt 2 || ( -n "$auth" && "$auth" != --token-stdin ) ]]; then
    echo "Usage: $0 [CLI [--token-stdin]]" >&2
    exit 2
fi
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8180}"
SERVER_URL="${SERVER_URL:-http://127.0.0.1:8080/api/v0}"
REALM="${KEYCLOAK_REALM:-trove}"
DEV_CLIENT="${KEYCLOAK_DEV_CLIENT:-trove-dev-cli}"
DEV_USER="${KEYCLOAK_DEV_USER:-leland@example.com}"
authoring_dev_password="${KEYCLOAK_DEV_PASSWORD:-password123}"
export -n authoring_dev_password
unset KEYCLOAK_DEV_PASSWORD
fixtures=TroveAPI/Tests/Fixtures/Authoring
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fingerprint="${AUTHORING_EXTRACTOR_SHA256:-}"
if [[ -z "$fingerprint" ]]; then
    fingerprint="$(cd TroveInfrastructure/docker && COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml:../validator/compose.yaml:../authoring/compose.yaml}" \
        docker compose exec -T authoring-worker cat /worker/extractor-sha256)"
fi
[[ "$fingerprint" =~ ^[0-9a-f]{64}$ ]]
sha256() {
    if command -v sha256sum >/dev/null; then
        sha256sum < "$1"
    else
        shasum -a 256 < "$1"
    fi | cut -d ' ' -f 1
}

unset token
if [[ "$auth" == --token-stdin ]]; then
    [[ "$SERVER_URL" =~ ^http://127\.0\.0\.1:[0-9]{1,5}/api/v0$ ]]
    IFS= read -r token
    [[ "$token" =~ ^[A-Za-z0-9_.-]+$ ]]
else
    token="$(printf '%s' "$authoring_dev_password" | curl --fail --silent --show-error --request POST \
        "$KEYCLOAK_URL/realms/$REALM/protocol/openid-connect/token" \
        --data-urlencode grant_type=password --data-urlencode "client_id=$DEV_CLIENT" \
        --data-urlencode "username=$DEV_USER" --data-urlencode 'password@-' | jq --exit-status --raw-output '.access_token')"
fi
export -n token
unset authoring_dev_password

authorized_curl() {
    printf 'Authorization: Bearer %s\n' "$token" | curl --disable --noproxy 127.0.0.1 --header @- "$@"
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
    printf '%s\n' "$token" | "$trove" authoring "$@" --study "$study" \
        --server "$SERVER_URL" --allow-insecure-loopback --token-stdin
}

verify_extraction() {
    local format="$1" source="$2" passages="$3" digest id
    digest="$(sha256 "$source")"
    authoring create --revision "$base" --request-id "$(uuidgen)" \
        --format "$format" --file "$source" > "$work/$format-created.json"
    id="$(jq --exit-status --raw-output '.id' "$work/$format-created.json")"
    authoring extract "$id" > "$work/$format-extracted.json"
    authoring get "$id" > "$work/$format-retained.json"
    jq --exit-status --slurpfile expected "$passages" \
        --arg id "$id" --arg study "$study" --arg base "$base" --arg format "$format" \
        --arg extractor "sha256:$fingerprint" --arg digest "$digest" \
        -s 'length == 3 and all(.[];
               (.id | ascii_downcase) == ($id | ascii_downcase)
               and (.studyId | ascii_downcase) == ($study | ascii_downcase)
               and (.baseRevision | ascii_downcase) == ($base | ascii_downcase)
               and .format == $format and .sourceDigest == $digest)
            and all(.[1:][]; .status == "extracted" and .passages == $expected[0]
                    and .extractorIdentity == $extractor)' \
        "$work/$format-created.json" "$work/$format-extracted.json" "$work/$format-retained.json" > /dev/null
    [[ "$(revision)" == "$base" ]]
    call GET "/studies/$study/components/questionnaire/$component" "$work/$format-placeholder.json"
    jq --exit-status --slurpfile initial "$work/component-created.json" \
        '.id == $initial[0].id and .sha256 == $initial[0].sha256
         and .name == $initial[0].name and .data == $initial[0].data
         and .administrationLanguages == $initial[0].administrationLanguages' "$work/$format-placeholder.json" > /dev/null
    echo "ok: the CLI and restricted worker verified $format passages and retained source identity"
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
verify_extraction docx "$fixtures/weekly.docx" "$fixtures/weekly.passages.json"
verify_extraction pdf "$fixtures/weekly.pdf" "$fixtures/weekly-pdf.passages.json"
job="$(jq --exit-status --raw-output '.id' "$work/docx-created.json")"
source_digest="$(sha256 "$fixtures/weekly.docx")"

jq --arg id "$component" '.componentId = $id' "$fixtures/weekly.json" > "$work/proposal.json"
authoring candidate "$job" --file "$work/proposal.json" > "$work/reviewed.json"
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
authoring apply "$job" --revision "$base" --digest "$questionnaire_digest" --review-sha256 "$review_sha256" > "$work/applied.json"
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
authoring apply "$job" --revision "$base" --digest "$questionnaire_digest" --review-sha256 "$review_sha256" \
    > "$work/stale-output.json" 2> "$work/stale-error.json" || status=$?
[[ "$status" == 12 && ! -s "$work/stale-output.json" ]]
jq --exit-status '.error.code == "conflict" and .error.httpStatus == 412' "$work/stale-error.json" > /dev/null
[[ "$(revision)" == "$applied_revision" ]]
authoring get "$job" > "$work/final.json"
jq --exit-status --arg revision "$applied_revision" \
    --arg extractor "sha256:$fingerprint" --arg digest "$source_digest" \
    '.appliedRevision == $revision and .extractorIdentity == $extractor and .sourceDigest == $digest' "$work/final.json" > /dev/null
echo "ok: the reviewed candidate applied once at its revision and a stale apply returned 412"
