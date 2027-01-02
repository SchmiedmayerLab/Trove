# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

# Networked runtime base for the offline validator build. Keep these pins equal to
# runtimeImages in ../manifest.json; the validator identity changes with them.
FROM cgr.dev/chainguard/wolfi-base:latest@sha256:b21adfae7b9dbb0d111b082ad484b38ec007d86b3bdc5b67b2bdeafbeebb82d1
RUN apk add --no-cache \
        openjdk-21-default-jvm=21.0.13.1-r3 \
        openjdk-21-jre=21.0.13.1-r3 \
        python-3.15=3.15.3_git20270101-r0
