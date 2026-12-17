#!/bin/sh

#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

set -eu

# Select only a fixed, reviewed configuration. An unset or unknown mode cannot
# silently enable plaintext; the image defaults to production.
case "${APP_ENVIRONMENT:-}" in
  production|development) ;;
  *) echo 'APP_ENVIRONMENT must be production or development' >&2; exit 1 ;;
esac
cp "/etc/nginx/trove-transport/$APP_ENVIRONMENT.conf" /var/cache/nginx/transport.conf

# Validate required environment variables.
: "${VITE_API_BASE_PATH:?VITE_API_BASE_PATH is required}"
: "${VITE_KEYCLOAK_URL:?VITE_KEYCLOAK_URL is required}"
: "${VITE_KEYCLOAK_REALM:?VITE_KEYCLOAK_REALM is required}"
: "${VITE_KEYCLOAK_CLIENT_ID:?VITE_KEYCLOAK_CLIENT_ID is required}"

# Only the aws-dev overlay marks the instance as a development preview.
case "${VITE_DEVELOPMENT_PREVIEW:=false}" in
  true|false) ;;
  *) echo 'VITE_DEVELOPMENT_PREVIEW must be true or false' >&2; exit 1 ;;
esac

# Only a site with an identity provider names its alias; empty turns the check off.
# The letters are listed because a range such as a-z can include uppercase letters in some locales.
lower=abcdefghijklmnopqrstuvwxyz
case "${VITE_KEYCLOAK_IDENTITY_PROVIDER:=}" in
  *[!"$lower"0123456789-]*|[!"$lower"]*) echo 'VITE_KEYCLOAK_IDENTITY_PROVIDER must be an identity provider alias' >&2; exit 1 ;;
esac
if [ "${#VITE_KEYCLOAK_IDENTITY_PROVIDER}" -gt 40 ]; then
  echo 'VITE_KEYCLOAK_IDENTITY_PROVIDER must be an identity provider alias' >&2
  exit 1
fi

# Escape backslashes, double quotes, and newlines to produce valid JS string literals.
esc() {
  printf '%s' "$1" \
    | sed -e 's/\\/\\\\/g' \
          -e 's/"/\\"/g' \
          -e 's/\r/\\r/g' \
          -e ':a' -e 'N' -e '$!ba' -e 's/\n/\\n/g'
}

cat > /var/cache/nginx/env.js <<EOF
window.__ENV__ = {
  VITE_API_BASE_PATH: "$(esc "$VITE_API_BASE_PATH")",
  VITE_KEYCLOAK_URL: "$(esc "$VITE_KEYCLOAK_URL")",
  VITE_KEYCLOAK_REALM: "$(esc "$VITE_KEYCLOAK_REALM")",
  VITE_KEYCLOAK_CLIENT_ID: "$(esc "$VITE_KEYCLOAK_CLIENT_ID")",
  VITE_DEVELOPMENT_PREVIEW: "$VITE_DEVELOPMENT_PREVIEW",
  VITE_KEYCLOAK_IDENTITY_PROVIDER: "$VITE_KEYCLOAK_IDENTITY_PROVIDER"
};
EOF

exec "$@"
