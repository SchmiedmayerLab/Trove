<!--
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# Document extraction

The authoring worker extracts source passages for researchers preparing study
questionnaires. It receives one document through a Unix socket. Its Compose
service runs as UID 999 with a read-only root, a bounded temporary filesystem,
no network interface for external traffic and no database or identity-provider
configuration. Start the development stack with its normal Compose files and
add this directory's `compose.yaml` as an override, with the Docker stack
directory as the Compose project directory.

Plain UTF-8 text keeps line numbers. The Word reader extracts paragraph text
from `word/document.xml` and preserves paragraph numbers across empty paragraphs.
Tracked changes, hidden text, fields, images, embedded objects and automatic numbering
require a manual reading and make the document unsupported. The PDF reader
returns each Poppler text block, its words joined by single spaces, with its page,
block number and bounding box. A page without a
text layer, such as a scanned page, makes the document unsupported. Passages are
data: the worker and the server never follow instructions written in a document,
and the worker does not infer questionnaire choices or branches.

The service admits up to 256 KiB of source, 64 PDF pages and 2,048 extracted
passages. Each document is read by a child process limited to 8 seconds of CPU
time and 384 MiB of memory. Inputs that cannot be represented within these limits
return `unsupported`. Worker outages leave a retryable extraction lease.

## Verification

`bash scripts/check authoring-worker <image-tag>` builds the image and runs its
tests inside it with the Compose service's restrictions. The tests compare the
extraction of each Word fixture in
[`TroveAPI/Tests/Fixtures/Authoring`](../../TroveAPI/Tests/Fixtures/Authoring)
with its `.passages.json` file, which the server tests use as worker output.
With the stack running with this overlay and the validator overlay,
`bash TroveInfrastructure/authoring/verify-stack.sh /path/to/trove` authors
the bilingual Word fixture through the CLI, the server, the worker and the pinned validator.
It also checks PDF extraction through the CLI and verifies the persisted source digest, passages, and worker fingerprint for both formats.
The command uses `trove` from `PATH` when no path is supplied.

## Authoring commands

Supply the usual connection and credential options to each command. Keep the
request ID and reviewed revision for an exact creation retry. For example,
`source.txt` can contain two UTF-8 lines, “How are you?” and “Wie geht es Ihnen?”.

```bash
connection=(--server "$server" --token-file "$credential_file")
trove authoring create --study "$study" --revision "$revision" --request-id "$request" \
  --format text --file source.txt "${connection[@]}"
trove authoring extract "$job" --study "$study" "${connection[@]}"
trove job get "$job" --study "$study" "${connection[@]}"
trove job cancel "$job" --study "$study" "${connection[@]}"
```

Creation returns the job ID. Extraction is explicitly requested and returns the
same job with its source locations. Repeating completed extraction reads the
stored result. Only a caller with the original identity, client and delegation
can access that job, subject to current study permissions. Cancellation clears
the document and passages and prevents later extraction. The job retains its
source digest, format and reviewed study revision. An interrupted client can
check the current state before retrying. An active attempt has a 60-second lease.
