# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

def status:
    if . == "valid" or . == "invalid" or . == "incomplete" or . == "unavailable"
    then . else "unknown" end;

if length == 1 then (.[0] | objects | .candidate | objects) // {} else {} end
| {
    validation: (.validation | status),
    scenarios: [
        (.evidence | arrays | .[:8] | to_entries[])
        | {ordinal: (.key + 1)} + (
            (.value | objects) // {}
            | {status: (.status | status), behaviorMatched: (.behaviorMatched == true)}
        )
    ]
}
