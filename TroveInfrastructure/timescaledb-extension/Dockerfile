# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

FROM scratch

LABEL org.opencontainers.image.title="TimescaleDB Apache-2 extension" \
      org.opencontainers.image.version="2.32.3" \
      org.opencontainers.image.source="https://github.com/SchmiedmayerLab/Trove" \
      org.opencontainers.image.licenses="Apache-2.0" \
      io.cloudnativepg.image.base.pgmajor="18" \
      io.cloudnativepg.image.base.os="trixie" \
      io.cloudnativepg.image.sql.version="2.32.3"

COPY lib/ /lib/
COPY share/ /share/
COPY licenses/ /licenses/
COPY inventory/ /

USER 65532:65532
