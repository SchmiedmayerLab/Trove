#!/bin/bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Runs the real-stack participant journey with the bilingual Questionnaire on a new
# iPhone 18 Pro simulator with iOS 27.2, then removes the simulator and the stack.
# Set TROVE_UI_TEST_LARGE_TEXT=1 to run at the largest accessibility text size.
# Set TROVE_UI_TEST_UNSUPPORTED_REVISION=1 to check an incompatible offer before normal adoption.
# Set TROVE_UI_TEST_COLLECTION_CLOSURE=1 to close the study before explicit withdrawal.

set -euo pipefail

: "${KEYCLOAK_HOME:?KEYCLOAK_HOME is required}"
: "${FHIR_VALIDATOR_URL:?FHIR_VALIDATOR_URL must name the pinned validator on a loopback port}"
: "${TROVE_UI_TEST_RESULT:?TROVE_UI_TEST_RESULT must name a new .xcresult path}"
if [[ "$TROVE_UI_TEST_RESULT" != /*.xcresult || -e "$TROVE_UI_TEST_RESULT" ]]; then
    echo "TROVE_UI_TEST_RESULT must be an absolute path to a new .xcresult bundle." >&2
    exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
for tool in jq xcbeautify python3; do
    command -v "$tool" > /dev/null || { echo "Required tool is missing: $tool" >&2; exit 1; }
done
if [ ! -x "${JAVA_HOME:-}/bin/java" ]; then
    echo "JAVA_HOME must name a JDK 21 installation for Keycloak." >&2
    exit 1
fi
bash scripts/check-xcode.sh
xcrun simctl list runtimes --json \
    | jq --exit-status '.runtimes[] | select(.identifier == "com.apple.CoreSimulator.SimRuntime.iOS-27-2" and .isAvailable)' > /dev/null
export TROVE_UI_TEST_BILINGUAL=1
export TROVE_UI_TEST_COLLECTION_CLOSURE="${TROVE_UI_TEST_COLLECTION_CLOSURE:-0}"
RUNNER_TEMP="$(mktemp -d "${TMPDIR:-/tmp}/trove-bilingual-ui.XXXXXXXX")"
GITHUB_ENV="$RUNNER_TEMP/stack.env"
export RUNNER_TEMP GITHUB_ENV
touch "$GITHUB_ENV"
simulator=

cleanup() {
    local status=$?
    trap - EXIT
    if [ -n "$simulator" ]; then
        xcrun simctl shutdown "$simulator" || true
        xcrun simctl delete "$simulator" || true
    fi
    set -a
    # shellcheck source=/dev/null
    source "$GITHUB_ENV"
    set +a
    bash TroveiOS/scripts/stop-ui-test-stack.sh || true
    echo "Stack logs: $RUNNER_TEMP/trove-ui-test-stack"
    exit "$status"
}
trap cleanup EXIT

password="$(jq --exit-status --raw-output '.users[] | select(.username == "alice@example.com") | .credentials[] | select(.type == "password") | .value' \
    TroveInfrastructure/docker/keycloak/realm.json)"
bash TroveiOS/scripts/start-ui-test-stack.sh
KEYCLOAK_DEV_PASSWORD="$password" bash TroveiOS/scripts/seed-ui-test.sh

simulator="$(xcrun simctl create "Trove-Bilingual-UI-$$" \
    com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro \
    com.apple.CoreSimulator.SimRuntime.iOS-27-2)"
xcrun simctl boot "$simulator"
xcrun simctl bootstatus "$simulator" -b

if [[ "${TROVE_UI_TEST_LARGE_TEXT:-0}" == 1 ]]; then
    content_size=accessibility-extra-extra-extra-large
    xcrun simctl ui "$simulator" content_size "$content_size"
    observed_content_size="$(xcrun simctl ui "$simulator" content_size)"
    if [[ "$observed_content_size" != "$content_size" ]]; then
        echo "Expected simulator text size $content_size, got $observed_content_size." >&2
        exit 1
    fi
    echo "Simulator text size: $observed_content_size"
fi

(
    cd TroveiOS
    set -o pipefail
    TEST_RUNNER_TROVE_UI_TEST_BILINGUAL=1 \
        TEST_RUNNER_TROVE_UI_TEST_UNSUPPORTED_REVISION="${TROVE_UI_TEST_UNSUPPORTED_REVISION:-0}" \
        TEST_RUNNER_TROVE_UI_TEST_COLLECTION_CLOSURE="$TROVE_UI_TEST_COLLECTION_CLOSURE" \
        xcodebuild test \
        -project Trove.xcodeproj \
        -scheme Trove \
        -onlyUsePackageVersionsFromResolvedFile \
        -destination "platform=iOS Simulator,id=$simulator" \
        -only-testing:TroveUITests/TroveUITests/testParticipantCanSignInEnrollAndWithdraw \
        -parallel-testing-enabled NO \
        -derivedDataPath .derivedData \
        -resultBundlePath "$TROVE_UI_TEST_RESULT" \
        CODE_SIGNING_ALLOWED=YES \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGN_IDENTITY="-" \
        -skipPackagePluginValidation \
        -skipMacroValidation \
    2>&1 | tee "$RUNNER_TEMP/xcodebuild.log" | xcbeautify
)
xcrun xcresulttool get test-results summary --path "$TROVE_UI_TEST_RESULT" \
    | jq --exit-status '
        .result == "Passed" and .totalTestCount == 1 and .passedTests == 1
        and .failedTests == 0 and .skippedTests == 0 and .expectedFailures == 0'
bash TroveiOS/scripts/verify-ui-test-german.sh "$TROVE_UI_TEST_RESULT"
KEYCLOAK_DEV_PASSWORD="$password" TROVE_UI_CONSENT_RESULT_DIR="$RUNNER_TEMP/consent" \
    bash TroveiOS/scripts/verify-ui-test-consent.sh
