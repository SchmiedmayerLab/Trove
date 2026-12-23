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
# TROVE_VERIFY_PUBLICATION=1 also validates and publishes its synthetic study and writes a fixture receipt.
# Append --existing-study STUDY COMPONENT to run extraction and review in a preseeded synthetic draft.
set -euo pipefail
trove="${1:-trove}"
auth="${2:-}"
existing_study=
existing_component=
uuid_pattern='^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'
if [[ $# == 5 && "$auth" == --token-stdin && "$3" == --existing-study &&
    "$4" =~ $uuid_pattern && "$5" =~ $uuid_pattern &&
    "${TROVE_VERIFY_PUBLICATION:-0}" != 1 ]]; then
    existing_study=$4
    existing_component=$5
elif [[ $# -gt 2 || ( -n "$auth" && "$auth" != --token-stdin ) ]]; then
    echo "Usage: $0 [CLI [--token-stdin [--existing-study STUDY COMPONENT]]]" >&2
    exit 2
fi
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8180}"
SERVER_URL="${SERVER_URL:-http://127.0.0.1:8080/api/v0}"
if [[ "${TROVE_VERIFY_PUBLICATION:-0}" == 1 ]] &&
    [[ "$auth" != --token-stdin || ! "${FHIR_VALIDATOR_IDENTITY:-}" =~ ^sha256:[0-9a-f]{64}$ ||
        ! "${AUTHORING_EXTRACTOR_SHA256:-}" =~ ^[0-9a-f]{64}$ || "${TROVE_VERIFY_PUBLICATION_RECEIPT:-}" != /* ||
        -e "${TROVE_VERIFY_PUBLICATION_RECEIPT:-}" || -L "${TROVE_VERIFY_PUBLICATION_RECEIPT:-}" ]]; then
    echo "Publication verification requires fixture authentication, both worker identities, and a receipt path." >&2
    exit 2
fi
REALM="${KEYCLOAK_RESEARCHER_REALM:-trove-researchers}"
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

cli() {
    printf '%s\n' "$token" | "$trove" "$@" \
        --server "$SERVER_URL" --allow-insecure-loopback --token-stdin
}

authoring() {
    cli authoring "$@" --study "$study"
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

if [[ -n "$existing_study" ]]; then
    study=$existing_study
    call GET "/studies/$study" "$work/study.json"
    jq --exit-status '.details.content.en.title == "Test Study"' "$work/study.json" > /dev/null
    existing_revision="$(jq --exit-status --raw-output '.draftRevision' "$work/study.json")"
    call GET "/studies/$study/published" "$work/published-list.json"
    jq --exit-status '. == []' "$work/published-list.json" > /dev/null
else
    call GET /groups "$work/groups.json"
    group="$(jq --exit-status --raw-output '.[0].id' "$work/groups.json")"
    jq --null-input '{title: "Authoring verification", sourceLanguage: "en-US", icon: "doc"}' > "$work/create.json"
    call POST "/groups/$group/studies" "$work/created.json" --data-binary "@$work/create.json"
    study="$(jq --exit-status --raw-output '.id' "$work/created.json")"
fi

if [[ "${TROVE_VERIFY_PUBLICATION:-0}" == 1 ]]; then
    jq --null-input '{readinessFacts: {
        content: {"en-US": {
            aims: "Verify publication of a synthetic document-derived questionnaire.",
            population: "Synthetic fixtures only.",
            procedures: "Review and publish the bilingual questionnaire.",
            burden: "No people participate in this verification.",
            retention: "Disposable test data is removed after verification.",
            withdrawal: "No people are enrolled.",
            concernRoute: "Contact the fixture coordinator.",
            coverage: "The fixture coordinator monitors this test.",
            coEnrollment: "No people are enrolled in this or another fixture."
        }},
        contacts: [{name: "Fixture Coordinator", role: "Coordinator", email: "fixture@example.test"}]
    }}' > "$work/readiness.json"
    cli study edit "$study" --revision "$(revision)" --file "$work/readiness.json" > /dev/null
fi

jq '.instrument | .name = "Placeholder"
    | .data.questionnaire |= (fromjson | .title = "Unreviewed placeholder" | tojson)' \
    "$fixtures/weekly.json" > "$work/component.json"
if [[ -n "$existing_component" ]]; then
    component=$existing_component
    path="/studies/$study/components/questionnaire/$component"
    call GET "$path" "$work/original-component.json"
    jq --exit-status --slurpfile proposal "$fixtures/weekly.json" \
        '.data == $proposal[0].instrument.data and .administrationLanguages == $proposal[0].instrument.administrationLanguages' \
        "$work/original-component.json" > /dev/null
    call PUT "$path" "$work/component-created.json" --header "If-Match: \"$existing_revision\"" --data-binary "@$work/component.json"
    base="$(jq --exit-status --raw-output '.draftRevision' "$work/component-created.json")"
    [[ "$base" != "$existing_revision" ]]
else
    call POST "/studies/$study/components/questionnaire" "$work/component-created.json" \
        --header "If-Match: \"$(revision)\"" --data-binary "@$work/component.json"
    component="$(jq --exit-status --raw-output '.id' "$work/component-created.json")"
    base="$(revision)"
fi
jq --exit-status --slurpfile proposal "$fixtures/weekly.json" \
    '.data.questionnaire != $proposal[0].instrument.data.questionnaire' "$work/component-created.json" > /dev/null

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
    "$work/reviewed.json" > /dev/null 2>&1; then
    jq --compact-output --slurp --from-file TroveInfrastructure/authoring/candidate-failure.jq \
        "$work/reviewed.json" >&2 2>/dev/null || echo '{"validation":"unknown","scenarios":[]}' >&2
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

if [[ "${TROVE_VERIFY_PUBLICATION:-0}" != 1 ]]; then exit 0; fi
cli questionnaire export --study "$study" --component "$component" > "$work/questionnaire.json"
jq --exit-status --join-output '.instrument.data.questionnaire' "$work/proposal.json" | cmp - "$work/questionnaire.json"
[[ "$(sha256 "$work/questionnaire.json")" == "$questionnaire_digest" ]]
for language in en-US de; do
    cli study approve-language "$study" --component "$component" --sha256 "$questionnaire_digest" --language "$language" > "$work/$language-approval.json"
done
[[ "$(revision)" == "$applied_revision" ]]
if ! cli study validate "$study" --revision "$applied_revision" > "$work/validated.json"; then
    jq -c '{status, blockers}' "$work/validated.json" >&2
    exit 1
fi
validation="$(jq --exit-status --raw-output --arg draft "$applied_revision" --arg component "$component" \
    --slurpfile english "$work/en-US-approval.json" --slurpfile german "$work/de-approval.json" \
    --arg digest "$questionnaire_digest" --arg identity "$FHIR_VALIDATOR_IDENTITY" '
    ([$english[0], $german[0]] | map({language, approvalId: .id}) | sort_by(.language)) as $approvals
    | select(.status == "valid" and .draftRevision == $draft and .blockers == [])
    | select(.questionnaires | length == 1 and all(.[];
          .componentId == $component and .sha256 == $digest and .status == "valid"
          and ([.administrationLanguages[] | {language, approvalId}] | sort_by(.language)) == $approvals
          and all(.administrationLanguages[]; .approved and .translationComplete)))
    | .candidate | select(.validatorIdentity == $identity and .publicationRevision == 1) | .id
' "$work/validated.json")"
cli study publish "$study" --revision "$applied_revision" --validation "$validation" > "$work/published.json"
jq --exit-status --slurpfile validation "$work/validated.json" --arg study "$study" --arg component "$component" \
    --slurpfile english "$work/en-US-approval.json" --slurpfile german "$work/de-approval.json" \
    --arg digest "$questionnaire_digest" '
    $validation[0].candidate as $candidate
    | ([$english[0], $german[0]] | map({language, approvalId: .id}) | sort_by(.language)) as $approvals
    | .id == $candidate.id and .studyId == $study and .revision == $candidate.publicationRevision
      and .validatorIdentity == $candidate.validatorIdentity and .contractRevision == $candidate.contractRevision
      and (.instruments | length == 1 and all(.[];
          .componentId == $component and .sha256 == $digest
          and ([.administrationLanguages[] | {language, approvalId}] | sort_by(.language)) == $approvals))
' "$work/published.json" > /dev/null
cli study publish "$study" --revision "$applied_revision" --validation "$validation" > "$work/publication-retry.json"
cmp "$work/published.json" "$work/publication-retry.json"
call GET "/studies/$study/published" "$work/published-list.json"
jq --exit-status --slurpfile published "$work/published.json" 'length == 1 and .[0] == $published[0]' "$work/published-list.json" > /dev/null
(
    umask 077
    set -o noclobber
    jq --exit-status --arg digest "$questionnaire_digest" --slurpfile validation "$work/validated.json" '
        {publicationId: .id, studyId, revision, validatorIdentity, contractRevision, questionnaireSha256: $digest,
         languages: [.instruments[0].administrationLanguages[].language] | sort,
         bundleSha256: $validation[0].candidate.bundleSha256, retryMatched: true}
    ' "$work/published.json" > "$TROVE_VERIFY_PUBLICATION_RECEIPT"
)
echo "ok: the exact bilingual Questionnaire was published once and its publication retry matched"
