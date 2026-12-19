# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

# Networked runtime base for the offline validator build. Keep these pins equal to
# runtimeImages in ../manifest.json; the validator identity changes with them.
FROM cgr.dev/chainguard/wolfi-base:latest@sha256:349d1adbd25aa286f696c7b98fecf82e61949dffb6bc10f408958125ef678464
RUN apk add --no-cache \
        openjdk-21-default-jvm=21.0.13.1-r2 \
        openjdk-21-jre=21.0.13.1-r2 \
        python-3.15=3.15.3_git20261211-r0
