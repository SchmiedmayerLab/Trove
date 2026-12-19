#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Starts a disposable OpenLDAP directory with synthetic people for the directory lookup tests.
#
# Usage: start.sh <container-name> <ldaps-port> <ldap-port> <certificate-directory>
#
# The directory listens on 127.0.0.1 with LDAPS on <ldaps-port> and StartTLS on <ldap-port>. A new test certificate
# authority and a server certificate for localhost are written to <certificate-directory>, which must be empty or
# missing. The tests read the authority from ca.pem there. Remove the container with `docker rm --force <name>`.

set -euo pipefail

if [[ $# -ne 4 ]]; then
    echo "Usage: $0 <container-name> <ldaps-port> <ldap-port> <certificate-directory>" >&2
    exit 2
fi
name=$1
ldaps_port=$2
ldap_port=$3
certificates=$4
fixtures="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The base is pinned by digest and kept equal to TroveInfrastructure/validator/runtime/Dockerfile, and apk installs
# the exact package versions below from the Wolfi repository, which verifies each package's signature. The same base
# and versions give the same directory. Should Wolfi withdraw a version, apk fails here and the pins move together
# with the validator runtime's.
image=cgr.dev/chainguard/wolfi-base:latest@sha256:a3d83c66a74e1b56efd55040a69a92e1f7b6d23176636e404379be291b7902f2
# run.sh installs every OpenLDAP package at this version and checks that slapd loads its libraries from it.
openldap_version=2.6.14-r0

mkdir -p "$certificates"
if [[ -n "$(ls -A "$certificates")" ]]; then
    echo "The certificate directory must be empty: $certificates" >&2
    exit 2
fi
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Trove test directory authority" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" \
    -keyout "$certificates/ca-key.pem" -out "$certificates/ca.pem" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" \
    -keyout "$certificates/server-key.pem" -out "$certificates/server.csr" 2>/dev/null
printf 'subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$certificates/server.ext"
openssl x509 -req -in "$certificates/server.csr" -CA "$certificates/ca.pem" -CAkey "$certificates/ca-key.pem" \
    -CAcreateserial -days 2 -extfile "$certificates/server.ext" -out "$certificates/server.pem" 2>/dev/null
rm "$certificates/ca-key.pem" "$certificates/server.csr" "$certificates/server.ext"
# The container's slapd reads the key as root.
chmod 0644 "$certificates/server-key.pem"

docker run --detach --name "$name" \
    --publish "127.0.0.1:$ldaps_port:636" --publish "127.0.0.1:$ldap_port:389" \
    --volume "$fixtures:/directory:ro" --volume "$certificates:/certs:ro" \
    --tmpfs /var/lib/openldap:rw,size=64m --tmpfs /run:rw,size=1m \
    "$image" sh /directory/run.sh "$openldap_version" >/dev/null

# Ready once the LDAPS port completes a TLS handshake with the new authority. A container that stopped fails at once.
for _ in $(seq 1 60); do
    if [[ "$(docker inspect --format '{{.State.Running}}' "$name" 2>/dev/null)" != true ]]; then
        break
    fi
    if python3 -c '
import socket, ssl, sys
context = ssl.create_default_context(cafile=sys.argv[1])
with socket.create_connection(("127.0.0.1", int(sys.argv[2])), timeout=2) as connection:
    context.wrap_socket(connection, server_hostname="localhost").close()
' "$certificates/ca.pem" "$ldaps_port" 2>/dev/null; then
        echo "Test directory $name is ready on 127.0.0.1:$ldaps_port (LDAPS) and 127.0.0.1:$ldap_port (StartTLS)."
        exit 0
    fi
    sleep 2
done
docker logs --tail 50 "$name" >&2 || true
echo "The test directory did not become ready." >&2
exit 1
