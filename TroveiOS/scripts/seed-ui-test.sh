#!/bin/bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

set -euo pipefail

KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8180}"
SERVER_URL="${SERVER_URL:-http://127.0.0.1:8080/api/v0}"
REALM="${KEYCLOAK_REALM:-trove}"
DEV_CLIENT="${KEYCLOAK_DEV_CLIENT:-trove-dev-cli}"
DEV_PASSWORD="${KEYCLOAK_DEV_PASSWORD:?KEYCLOAK_DEV_PASSWORD is required}"
STUDY_TITLE="${TROVE_UI_TEST_STUDY_TITLE:-Trove UI Test Study}"

token_for() {
    local username="$1"
    curl --fail-with-body --silent --show-error \
        --request POST "$KEYCLOAK_URL/realms/$REALM/protocol/openid-connect/token" \
        --header 'Content-Type: application/x-www-form-urlencoded' \
        --data-urlencode 'grant_type=password' \
        --data-urlencode "client_id=$DEV_CLIENT" \
        --data-urlencode "username=$username" \
        --data-urlencode "password=$DEV_PASSWORD" \
        | jq --raw-output '.access_token'
}

researcher_token="$(token_for 'leland@example.com')"
participant_token="$(token_for 'alice@example.com')"

profile="$(jq --null-input '{
    firstName: "Alice",
    lastName: "Participant",
    gender: "preferNotToState",
    dateOfBirth: "1990-01-01",
    region: "US",
    language: "en-US",
    phoneNumber: "+16505550123"
}')"

profile_status="$(
    curl --silent --output /dev/null --write-out '%{http_code}' \
        --header "Authorization: Bearer $participant_token" \
        "$SERVER_URL/participant/profile"
)"

case "$profile_status" in
    200) profile_method=PUT ;;
    404) profile_method=POST ;;
    *)
        echo "Unexpected participant profile status: $profile_status" >&2
        exit 1
        ;;
esac

curl --fail-with-body --silent --show-error \
    --request "$profile_method" "$SERVER_URL/participant/profile" \
    --header "Authorization: Bearer $participant_token" \
    --header 'Content-Type: application/json' \
    --data-binary "$profile" \
    > /dev/null

curl --fail-with-body --silent --show-error \
    --header "Authorization: Bearer $participant_token" \
    "$SERVER_URL/participant/enrollments" \
    | jq --raw-output '.[] | select(.withdrawnAt == null) | .id' \
    | while IFS= read -r enrollment_id; do
        [ -z "$enrollment_id" ] || curl --fail-with-body --silent --show-error \
            --request POST "$SERVER_URL/participant/enrollments/$enrollment_id/withdraw" \
            --header "Authorization: Bearer $participant_token" \
            > /dev/null
    done

group_id="$(
    curl --fail-with-body --silent --show-error \
        --header "Authorization: Bearer $researcher_token" \
        "$SERVER_URL/groups" \
        | jq --raw-output '.[0].id'
)"

curl --fail-with-body --silent --show-error \
    --header "Authorization: Bearer $researcher_token" \
    "$SERVER_URL/groups/$group_id/studies" \
    | jq --raw-output --arg title "$STUDY_TITLE" '.[] | select(.title == $title) | .id' \
    | while IFS= read -r existing_study_id; do
        [ -n "$existing_study_id" ] || continue
        existing_revision="$(
            curl --fail-with-body --silent --show-error \
                --header "Authorization: Bearer $researcher_token" \
                "$SERVER_URL/studies/$existing_study_id" \
                | jq --exit-status --raw-output '.draftRevision'
        )"
        curl --fail-with-body --silent --show-error \
            --request DELETE "$SERVER_URL/studies/$existing_study_id" \
            --header "Authorization: Bearer $researcher_token" \
            --header "If-Match: \"$existing_revision\"" \
            > /dev/null
    done

created_study="$(
    jq --null-input --arg title "$STUDY_TITLE" '{title: $title, sourceLanguage: "en", icon: "heart"}' \
        | curl --fail-with-body --silent --show-error \
            --request POST "$SERVER_URL/groups/$group_id/studies" \
            --header "Authorization: Bearer $researcher_token" \
            --header 'Content-Type: application/json' \
            --data-binary @-
)"
study_id="$(jq --exit-status --raw-output '.id' <<< "$created_study")"
created_revision="$(jq --exit-status --raw-output '.draftRevision' <<< "$created_study")"

updated_study="$(
jq --null-input --arg closeCollection "${TROVE_UI_TEST_COLLECTION_CLOSURE:-0}" '{collectionRequirements: [{
    profile: "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-heart-rate",
    sourceKind: "participant-app",
    sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate"
}], consent: {"en-US": {
    title: "Study Consent",
    content: "Please review this synthetic study consent.\n\n<toggle id=\"agree\" expected-value=\"true\">I agree to participate.</toggle>\n\n<signature id=\"participant\"/>"
}}, readinessFacts: {content: {en: {
    aims: "Exercise the participant app with a synthetic study.",
    population: "Synthetic test participants.",
    procedures: "Consent and heart rate collection.",
    burden: "A few minutes.",
    retention: "Synthetic data is removed with the test stack.",
    withdrawal: "Participants withdraw in the app.",
    concernRoute: "Participants contact the synthetic coordinator.",
    coverage: "The synthetic coordinator answers on working days.",
    coEnrollment: "Synthetic participants may enroll in other studies."
}}, contacts: [{name: "Synthetic Coordinator", role: "Coordinator", email: "coordinator@example.org"}]}}
    | if $closeCollection == "1" then
        .enrollmentPeriod = {calendar: "gregorian", timeZone: "UTC", duration: {day: 30}}
      else . end' \
    | curl --fail-with-body --silent --show-error \
        --request PATCH "$SERVER_URL/studies/$study_id" \
        --header "Authorization: Bearer $researcher_token" \
        --header "If-Match: \"$created_revision\"" \
        --header 'Content-Type: application/json' \
        --data-binary @-
)"
updated_revision="$(jq --exit-status --raw-output '.draftRevision' <<< "$updated_study")"

if [[ "${TROVE_UI_TEST_BILINGUAL:-0}" == 1 ]]; then
    bilingual="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/TroveAPI/Tests/Fixtures/MultilingualQuestionnaires/bilingual-de.json"
    questionnaire="$(jq -ce '.url = "https://questionnaires.trove.test/fhir/Questionnaire/bilingual-de"' "$bilingual")"
    questionnaire_hash="$(printf '%s' "$questionnaire" | shasum -a 256 | cut -d ' ' -f 1)"
    created_questionnaire="$(
        jq --null-input --arg questionnaire "$questionnaire" '{
            name: "Questionnaire",
            data: {questionnaire: $questionnaire},
            administrationLanguages: ["en-US", "de"]
        }' | curl --fail-with-body --silent --show-error \
            --request POST "$SERVER_URL/studies/$study_id/components/questionnaire" \
            --header "Authorization: Bearer $researcher_token" \
            --header "If-Match: \"$updated_revision\"" \
            --header 'Content-Type: application/json' \
            --data-binary @-
    )"
    component_id="$(jq --exit-status --raw-output '.id' <<< "$created_questionnaire")"
    for language in en-US de; do
        jq --null-input --arg sha "$questionnaire_hash" --arg language "$language" '{sha256: $sha, language: $language}' \
            | curl --fail-with-body --silent --show-error \
                --request POST "$SERVER_URL/studies/$study_id/components/$component_id/language-approvals" \
                --header "Authorization: Bearer $researcher_token" \
                --header 'Content-Type: application/json' \
                --data-binary @- > /dev/null
    done

    draft_revision() {
        curl --fail-with-body --silent --show-error --header "Authorization: Bearer $researcher_token" "$SERVER_URL/studies/$study_id" \
            | jq --exit-status --raw-output '.draftRevision'
    }

    updated_revision="$(draft_revision)"
    jq --null-input '{
        scheduleDefinition: {type: "repeated", pattern: {type: "daily", hour: 8}},
        completionPolicy: "anytime",
        notification: false
    }' | curl --fail-with-body --silent --show-error \
        --request POST "$SERVER_URL/studies/$study_id/components/$component_id/schedules" \
        --header "Authorization: Bearer $researcher_token" \
        --header "If-Match: \"$updated_revision\"" \
        --header 'Content-Type: application/json' \
        --data-binary @- > /dev/null
    updated_revision="$(draft_revision)"
fi

validation="$(
    curl --fail-with-body --silent --show-error \
        --request POST "$SERVER_URL/studies/$study_id/draft/validations" \
        --header "Authorization: Bearer $researcher_token" \
        --header "If-Match: \"$updated_revision\""
)"
jq --exit-status --arg revision "$updated_revision" \
    '.status == "valid" and .draftRevision == $revision and .candidate.publicationRevision == 1' <<< "$validation" > /dev/null
validation_id="$(jq --exit-status --raw-output '.candidate.id' <<< "$validation")"

jq --null-input --arg id "$validation_id" '{validationId: $id}' \
    | curl --fail-with-body --silent --show-error \
    --request POST "$SERVER_URL/studies/$study_id/publish" \
    --header "Authorization: Bearer $researcher_token" \
    --header "If-Match: \"$updated_revision\"" \
    --header 'Content-Type: application/json' \
    --data-binary @- \
    > /dev/null

curl --fail-with-body --silent --show-error \
    --header "Authorization: Bearer $participant_token" \
    "$SERVER_URL/participant/studies" \
    | jq --exit-status --arg study_id "$study_id" 'any(.[]; .studyId == $study_id)' \
    > /dev/null

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "study_title=$STUDY_TITLE" >> "$GITHUB_OUTPUT"
fi

echo "Seeded published study '$STUDY_TITLE' and participant profile."
