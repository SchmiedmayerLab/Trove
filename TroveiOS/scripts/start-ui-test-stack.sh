#!/bin/bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

set -euo pipefail

: "${GITHUB_ENV:?GITHUB_ENV is required}"
: "${KEYCLOAK_HOME:?KEYCLOAK_HOME is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"

server_command=(swift run --force-resolved-versions TroveServer)
if [ -n "${TROVE_UI_TEST_SERVER_BINARY:-}" ]; then
    if [[ "$TROVE_UI_TEST_SERVER_BINARY" != /* ]] || [ ! -f "$TROVE_UI_TEST_SERVER_BINARY" ] || [ ! -x "$TROVE_UI_TEST_SERVER_BINARY" ]; then
        echo "TROVE_UI_TEST_SERVER_BINARY must be an absolute path to an executable server binary." >&2
        exit 1
    fi
    server_command=("$TROVE_UI_TEST_SERVER_BINARY")
fi

# Readiness must belong to the processes started below, never an existing local stack.
if ! command -v python3 >/dev/null 2>&1; then
    echo "Python 3 is required to verify that native test ports are available." >&2
    exit 1
fi
python3 TroveiOS/scripts/check-ui-test-ports.py

runtime_directory="$RUNNER_TEMP/trove-ui-test-stack"
server_client_secret="${TROVE_UI_TEST_SERVER_CLIENT_SECRET:-dev-server-secret}"
mkdir -p "$runtime_directory" "$KEYCLOAK_HOME/data/import"
# Keycloak's realm import does not assign custom client scopes, so their mappers move onto the clients.
expand_client_scopes() {
    jq '
        .clientScopes as $custom_scopes
        | del(.clientScopes)
        | .clients |= map(
            (.defaultClientScopes // []) as $assigned_scopes
            | [$custom_scopes[] | select(.name as $name | $assigned_scopes | index($name))] as $expanded_scopes
            | .defaultClientScopes = ($assigned_scopes - [$expanded_scopes[].name])
            | .protocolMappers = ((.protocolMappers // []) + [$expanded_scopes[].protocolMappers[]?])
          )
    '
}
jq --arg server_client_secret "$server_client_secret" '
    [
        .clients[]
        | select(.clientId == "trove-server")
    ] as $server_clients
    | if ($server_clients | length) != 1 then
        error("Expected exactly one trove-server client")
      else
        (.clients[] | select(.clientId == "trove-server") | .secret) = $server_client_secret
      end
' TroveInfrastructure/docker/keycloak/researcher-realm.json \
    | expand_client_scopes > "$KEYCLOAK_HOME/data/import/trove-researchers-realm.json"
jq '
    if ([.clientScopes[]? | select(.name == "trove-api")] | length) != 1 then
        error("Expected exactly one trove-api client scope")
    else
        .
    end
' TroveInfrastructure/docker/keycloak/participant-realm.json \
    | expand_client_scopes > "$KEYCLOAK_HOME/data/import/trove-realm.json"

# The realms name the theme trove, which the deployment mounts from this folder.
ln -sfn "$PWD/TroveInfrastructure/infrastructure/base/keycloak/theme" "$KEYCLOAK_HOME/themes/trove"

keycloak_log="$runtime_directory/keycloak.log"
KC_BOOTSTRAP_ADMIN_USERNAME=admin \
KC_BOOTSTRAP_ADMIN_PASSWORD=admin \
    "$KEYCLOAK_HOME/bin/kc.sh" start-dev \
        --health-enabled=true \
        --http-host=127.0.0.1 \
        --http-management-host=127.0.0.1 \
        --http-port=8180 \
        --hostname=http://localhost:8180 \
        --import-realm \
        > "$keycloak_log" 2>&1 &
keycloak_pid=$!
echo "TROVE_KEYCLOAK_PID=$keycloak_pid" >> "$GITHUB_ENV"

for _ in {1..120}; do
    if ! kill -0 "$keycloak_pid" 2> /dev/null; then
        echo "Keycloak exited before the Trove realms became ready." >&2
        tail -n 200 "$keycloak_log" >&2
        exit 1
    fi
    if curl --fail --silent http://127.0.0.1:8180/realms/trove > /dev/null \
        && curl --fail --silent http://127.0.0.1:8180/realms/trove-researchers > /dev/null; then
        break
    fi
    sleep 2
done

if ! curl --fail --silent http://127.0.0.1:8180/realms/trove > /dev/null \
    || ! curl --fail --silent http://127.0.0.1:8180/realms/trove-researchers > /dev/null; then
    echo "Keycloak did not become ready before the timeout." >&2
    tail -n 200 "$keycloak_log" >&2
    exit 1
fi

if ! curl --fail-with-body --silent --show-error \
    --request POST http://127.0.0.1:8180/realms/trove-researchers/protocol/openid-connect/token \
    --header 'Content-Type: application/x-www-form-urlencoded' \
    --data-urlencode 'grant_type=client_credentials' \
    --data-urlencode 'client_id=trove-server' \
    --data-urlencode "client_secret=$server_client_secret" \
    > /dev/null; then
    echo "The imported trove-server client credentials are invalid." >&2
    tail -n 200 "$keycloak_log" >&2
    exit 1
fi

authorization_response="$runtime_directory/authorization.html"
if ! curl --fail-with-body --silent --show-error --get \
    http://127.0.0.1:8180/realms/trove/protocol/openid-connect/auth \
    --data-urlencode 'client_id=trove-app' \
    --data-urlencode 'redirect_uri=trove://callback' \
    --data-urlencode 'response_type=code' \
    --data-urlencode 'scope=openid profile email' \
    --data-urlencode 'code_challenge=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' \
    --data-urlencode 'code_challenge_method=S256' \
    --output "$authorization_response"; then
    echo "The trove-app authorization endpoint rejected the configured OIDC scopes." >&2
    tail -n 200 "$keycloak_log" >&2
    exit 1
fi
if ! grep --quiet 'id="username"' "$authorization_response"; then
    echo "The trove-app authorization endpoint did not return the login form." >&2
    tail -n 200 "$keycloak_log" >&2
    exit 1
fi

server_log="$runtime_directory/server.log"
# The consent-only fixture pins publication evidence without contacting a validator.
validator_identity="sha256:$(shasum --algorithm 256 TroveInfrastructure/validator/manifest.json | awk '{print $1}')"
validator_environment=(env -u FHIR_VALIDATOR_URL)
if [[ "${TROVE_UI_TEST_BILINGUAL:-0}" == 1 ]]; then
    if [[ ! "${FHIR_VALIDATOR_URL:-}" =~ ^http://127\.0\.0\.1:[0-9]+/validate$ ]]; then
        echo "The bilingual UI fixture requires the pinned validator on an isolated loopback port." >&2
        exit 1
    fi
    validator_environment=(env
        "FHIR_VALIDATOR_URL=$FHIR_VALIDATOR_URL"
        "TROVE_STUDY_CANONICAL_BASE=https://ui-study.example.test"
    )
fi
(
    cd TroveServer
    exec "${validator_environment[@]}" \
        APP_ENVIRONMENT=development \
        TROVE_UI_TEST_MODE=true \
        TROVE_UI_TEST_TEAM="Schmiedmayer Lab" \
        TROVE_UI_TEST_TEAM_ADMIN=leland@example.com \
        FHIR_VALIDATOR_IDENTITY="$validator_identity" \
        KEYCLOAK_URL=http://127.0.0.1:8180 \
        KEYCLOAK_RESEARCHER_REALM=trove-researchers \
        KEYCLOAK_RESEARCHER_ISSUER=http://localhost:8180/realms/trove-researchers \
        KEYCLOAK_PARTICIPANT_REALM=trove \
        KEYCLOAK_PARTICIPANT_ISSUER=http://localhost:8180/realms/trove \
        KEYCLOAK_API_AUDIENCE=trove-api \
        KEYCLOAK_CLIENT_ID=trove-server \
        KEYCLOAK_CLIENT_SECRET="$server_client_secret" \
        KEYCLOAK_PARTICIPANT_ROLE=trove-participant \
        KEYCLOAK_PLATFORM_ADMIN_ROLE=trove-platform-admin \
        TEAM_INVITATION_DOMAINS=example.com \
        "${server_command[@]}" serve \
            --env testing \
            --hostname 127.0.0.1 \
            --port 8080
) > "$server_log" 2>&1 &
server_pid=$!
echo "TROVE_SERVER_PID=$server_pid" >> "$GITHUB_ENV"

for _ in {1..300}; do
    if ! kill -0 "$server_pid" 2> /dev/null; then
        echo "The server exited before becoming ready." >&2
        tail -n 200 "$server_log" >&2
        exit 1
    fi
    if curl --fail --silent http://127.0.0.1:8080/api/v0/health > /dev/null; then
        echo "Native UI-test stack is ready."
        exit 0
    fi
    sleep 2
done

echo "The server did not become ready before the timeout." >&2
tail -n 200 "$server_log" >&2
exit 1
