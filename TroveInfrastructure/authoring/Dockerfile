# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

FROM swift:6.4.2-noble@sha256:23d9b28ad97fb1cf1999edc3a0cb265ee915ed42299a9344e7173d5a6d2b05f4 AS compiler
COPY ExtractWord.swift /src/ExtractWord.swift
# The Swift runtime and Foundation are linked statically; the reader needs only libxml2 and the C++ runtime.
RUN swiftc -O -static-stdlib /src/ExtractWord.swift -o /extract-word

# The same minimal base as the server and web images; the Wolfi Runtime Refresh workflow moves them together.
FROM cgr.dev/chainguard/wolfi-base:latest@sha256:0832f44406b8c9adac5783a829e2cae1daa7a7f32f56e61135f13151995385fc
RUN apk upgrade --no-cache \
    && apk add --no-cache glibc libstdc++ libgcc "so:libxml2.so.2" python-3.13 poppler-utils \
    && install -d -o 999 -g 999 -m 0700 /run/trove-authoring
COPY --from=compiler --chmod=0555 /extract-word /worker/extract-word
RUN printf '%s' '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>test</w:t></w:r></w:p></w:body></w:document>' | /worker/extract-word | grep -q '"text":"test"'
COPY --chmod=0444 worker.py /worker/worker.py
RUN apk info -v > /worker/extractor-packages \
    && LC_ALL=C sort -o /worker/extractor-packages /worker/extractor-packages \
    && sha256sum /worker/worker.py /worker/extract-word /worker/extractor-packages \
         "$(command -v pdfinfo)" "$(command -v pdftotext)" > /worker/extractor-inputs \
    && sha256sum /worker/extractor-inputs | cut -d ' ' -f 1 > /worker/extractor-sha256
USER 999:999
ENTRYPOINT ["/usr/bin/python3", "-I", "/worker/worker.py"]
