#!/bin/bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Fails unless the participant journey in a passed result bundle answered the Questionnaire in German and in English.
# The journey skips it without TEST_RUNNER_TROVE_UI_TEST_BILINGUAL=1, attaches the first question in each language
# otherwise, and fails when a later step does.

set -euo pipefail

result="${1:?Pass the .xcresult bundle of the UI tests}"
attachments="$(mktemp -d "${TMPDIR:-/tmp}/trove-ui-attachments.XXXXXXXX")"
trap 'rm -rf "$attachments"' EXIT

xcrun xcresulttool export attachments --path "$result" --output-path "$attachments/export" > /dev/null
if ! jq --exit-status 'any(.[]; (.testIdentifier | contains("testParticipantCanSignInEnrollAndWithdraw"))
        and any(.attachments[]; .suggestedHumanReadableName | startswith("German Questionnaire"))
        and any(.attachments[]; .suggestedHumanReadableName | startswith("English Questionnaire")))' \
    "$attachments/export/manifest.json" > /dev/null; then
    echo 'The participant journey did not answer the Questionnaire in German and English.' >&2
    exit 1
fi
echo 'Verified the German and English Questionnaire in the participant journey.'
