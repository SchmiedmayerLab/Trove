#!/bin/bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Runs the disposable local stack with synthetic data for `fastlane screenshots`.
# `prepare` provides Keycloak, Java and the server once. Every walk enrolls the participant,
# so `start` and `stop` give each walk a new server and a new Keycloak database.

set -euo pipefail

command="${1:-}"
work="${2:-}"
if [[ ! "$command" =~ ^(prepare|start|stop)$ ]] || [ ! -d "$work" ]; then
    echo "Usage: $0 {prepare|start|stop} <work directory>" >&2
    exit 2
fi
cd "$(dirname "$0")/../.."
# The seed must reach the stack below, never a deployment from the caller's environment. The server must not
# load the caller's provider deployment either, so the synthetic data offers no wearable service.
unset SERVER_URL KEYCLOAK_URL KEYCLOAK_REALM KEYCLOAK_DEV_CLIENT PROVIDER_CONFIGURATION_FILE PROVIDER_SECRETS_FILE
# Keycloak uses its own database in the work directory, never one that the caller configured.
while read -r name; do unset "$name"; done < <(compgen -e | grep '^KC_DB' || true)

prepare() {
    if [ -z "${KEYCLOAK_HOME:-}" ]; then
        # Build and Test owns the pinned Keycloak release.
        workflow=.github/workflows/build-and-test.yml
        version="$(sed -n 's/^ *KEYCLOAK_VERSION: //p' "$workflow")"
        checksum="$(sed -n 's/^ *KEYCLOAK_SHA256: //p' "$workflow")"
        curl --fail --location --silent --show-error --retry 3 --output "$work/keycloak.tar.gz" \
            "https://github.com/keycloak/keycloak/releases/download/$version/keycloak-$version.tar.gz"
        echo "$checksum  $work/keycloak.tar.gz" | shasum --algorithm 256 --check
        tar --extract --gzip --file "$work/keycloak.tar.gz" --directory "$work"
        KEYCLOAK_HOME="$work/keycloak-$version"
    else
        # The stack writes its realm and database into the installation, so it uses a copy without symbolic links.
        cp -R -L "$KEYCLOAK_HOME/" "$work/keycloak"
        KEYCLOAK_HOME="$work/keycloak"
    fi
    if [ -z "${JAVA_HOME:-}" ]; then
        if ! brew list --versions openjdk@21 > /dev/null; then
            echo "Keycloak needs Java 21. Set JAVA_HOME or run: brew install openjdk@21" >&2
            exit 1
        fi
        JAVA_HOME="$(brew --prefix openjdk@21)/libexec/openjdk.jdk/Contents/Home"
    fi
    if [ -z "${TROVE_UI_TEST_SERVER_BINARY:-}" ]; then
        swift build --package-path TroveServer --force-resolved-versions --product TroveServer
        TROVE_UI_TEST_SERVER_BINARY="$(swift build --package-path TroveServer --show-bin-path)/TroveServer"
    fi
    printf 'export %s=%q\n' KEYCLOAK_HOME "$KEYCLOAK_HOME" JAVA_HOME "$JAVA_HOME" \
        TROVE_UI_TEST_SERVER_BINARY "$TROVE_UI_TEST_SERVER_BINARY" > "$work/tools"
}

start() {
    # shellcheck disable=SC1091  # written by prepare
    . "$work/tools"
    # prepare placed this installation into the work directory. Anything else is never deleted.
    case "$KEYCLOAK_HOME" in
        "$work"/*) ;;
        *) echo "Keycloak is not inside $work." >&2; exit 1 ;;
    esac
    if [ -L "$KEYCLOAK_HOME" ] || [ -L "$KEYCLOAK_HOME/data" ] || [ ! -d "$KEYCLOAK_HOME" ]; then
        echo "$KEYCLOAK_HOME is not a plain directory." >&2
        exit 1
    fi
    rm -rf "$KEYCLOAK_HOME/data"
    for _ in {1..60}; do
        ! python3 TroveiOS/scripts/check-ui-test-ports.py 2> /dev/null || break
        sleep 1
    done
    GITHUB_ENV="$work/environment" RUNNER_TEMP="$work" bash TroveiOS/scripts/start-ui-test-stack.sh
    password="$(jq --raw-output '.users[] | select(.username == "alice@example.com") | .credentials[] | select(.type == "password") | .value' TroveInfrastructure/docker/keycloak/realm.json)"
    # The walk opens the Daily Activity Study. The others fill the study list.
    while IFS='|' read -r title summary; do
        env -u GITHUB_OUTPUT TROVE_UI_TEST_STUDY_TITLE="$title" TROVE_UI_TEST_STUDY_SUMMARY="$summary" \
            KEYCLOAK_DEV_PASSWORD="$password" bash TroveiOS/scripts/seed-ui-test.sh < /dev/null
    done <<'STUDIES'
Daily Activity Study|Learn how everyday movement relates to heart rate.
Sleep and Recovery Study|Learn how heart rate changes between sleep and waking hours.
Walking Commute Study|Learn how walking to work or school affects heart rate.
Rest and Stress Study|Learn how heart rate responds to busy days and quiet days.
STUDIES
}

stop() {
    [ -f "$work/environment" ] || return 0
    # Only processes that this stack started are stopped, never one named by an inherited variable.
    # shellcheck disable=SC1091  # written by start-ui-test-stack.sh
    (unset TROVE_SERVER_PID TROVE_KEYCLOAK_PID; set -a; . "$work/environment"; bash TroveiOS/scripts/stop-ui-test-stack.sh)
    rm -f "$work/environment"
}

"$command"
