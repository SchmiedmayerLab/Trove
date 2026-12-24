"""Select the single guide archive source declared by a validator manifest."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT


def uses_snapshot(manifest):
    snapshot = "guideSnapshot" in manifest
    if snapshot == ("guideRelease" in manifest):
        raise ValueError("Declare exactly one of guideRelease and guideSnapshot")
    return snapshot
