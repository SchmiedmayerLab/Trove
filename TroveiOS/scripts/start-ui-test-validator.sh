#!/bin/bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Serves the assets prepared by TroveInfrastructure/validator/prepare.py on 127.0.0.1:18080, without a container.
# The worker verifies the checksums of its assets before it listens. stop-ui-test-stack.sh stops it.

set -euo pipefail

: "${GITHUB_ENV:?GITHUB_ENV is required}"
: "${JAVA_HOME:?JAVA_HOME is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
export VALIDATOR_ASSETS="${1:?Pass the prepared validator assets directory}"

# The health check below must reach the process started here, never an existing validator.
python3 "$(dirname "${BASH_SOURCE[0]}")/check-ui-test-ports.py" 18080

log="$RUNNER_TEMP/trove-ui-test-stack/validator.log"
mkdir -p "$(dirname "$log")"
# The worker's own entry point listens on every interface, because it expects a container network.
PATH="$JAVA_HOME/bin:$PATH" PYTHONDONTWRITEBYTECODE=1 python3 -c '
import signal
import sys

sys.path.insert(0, sys.argv[1])
import worker

signal.signal(signal.SIGALRM, worker.Handler.read_timeout)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
validator = worker.Validator()
try:
    with worker.Server(("127.0.0.1", 18080), worker.Handler) as server:
        server.validator = validator
        server.serve_forever()
finally:
    validator.close()
' "$VALIDATOR_ASSETS" > "$log" 2>&1 &
validator_pid=$!
echo "TROVE_VALIDATOR_PID=$validator_pid" >> "$GITHUB_ENV"

for _ in {1..150}; do
    if ! kill -0 "$validator_pid" 2> /dev/null; then
        echo "The validator exited before becoming ready." >&2
        tail -n 200 "$log" >&2
        exit 1
    fi
    if curl --fail --silent --max-time 2 http://127.0.0.1:18080/health > /dev/null; then
        echo "The pinned validator is ready."
        exit 0
    fi
    sleep 2
done

echo "The validator did not become ready before the timeout." >&2
exit 1
