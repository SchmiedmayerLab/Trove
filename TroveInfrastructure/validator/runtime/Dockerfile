# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

# Networked runtime base for the offline validator build. Keep these pins equal to
# runtimeImages in ../manifest.json; the validator identity changes with them.
FROM cgr.dev/chainguard/wolfi-base:latest@sha256:a3d83c66a74e1b56efd55040a69a92e1f7b6d23176636e404379be291b7902f2
RUN apk add --no-cache \
        openjdk-21-default-jvm=21.0.13.1-r2 \
        openjdk-21-jre=21.0.13.1-r2 \
        python-3.15=3.15.3_git20261218-r0
