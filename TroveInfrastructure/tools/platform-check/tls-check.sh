#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Prints the platform certificate that each TLS endpoint serves and the answers
# of the routes, from outside the cluster and from the running probe pods of
# probe-pods.yaml, and the certificate that the server, web and Keycloak pods serve.
# Needs kubectl for the deployment's cluster, curl and openssl. From
# TroveInfrastructure/aws/account:
#   ./kubectl-operator.sh "$KUBECONFIG" bash ../../tools/platform-check/tls-check.sh HOSTNAME

set -euo pipefail

hostname=${1:?Usage: tls-check.sh HOSTNAME}
certificate=trove-main-tls-cert
if [[ ${TROVE_ENVIRONMENT:-} == tlsrehearsal ]]; then
  certificate=trove-rehearsal-tls-cert
fi
routes=(
  /
  /api/v0/revision
  /auth/realms/trove/.well-known/openid-configuration
  /auth/realms/trove-researchers/.well-known/openid-configuration
)

served() {
  openssl s_client -connect "$1" -servername "$hostname" </dev/null 2>/dev/null |
    openssl x509 -noout -serial -enddate -sha256 -fingerprint | paste -sd ' ' -
}

echo "Time: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "Certificate: $(kubectl get certificate -n trove "$certificate" \
  -o jsonpath='revision={.status.revision} notAfter={.status.notAfter} renewalTime={.status.renewalTime} ready={.status.conditions[?(@.type=="Ready")].status}')"
echo "Outside, Traefik: $(served "$hostname:443")"
for route in "${routes[@]}"; do
  echo "Outside $route: $(curl -sS -o /dev/null --max-time 15 \
    -w '%{http_code} verify=%{ssl_verify_result} address=%{remote_ip}' "https://$hostname$route")"
done

# The unlisted probe pod has no egress, so only these two can reach the routes.
for pod in default/trove-network-check-outside trove/trove-network-check-server-label; do
  namespace=${pod%/*}
  pod=${pod#*/}
  [[ $(kubectl get pod -n "$namespace" "$pod" -o jsonpath='{.status.phase}' 2>/dev/null) == Running ]] || continue
  for route in "${routes[@]}"; do
    answer=$(kubectl exec -n "$namespace" "$pod" -- curl -sS -o /dev/null --max-time 15 \
      -w '%{http_code} verify=%{ssl_verify_result} address=%{remote_ip}\n%{certs}' "https://$hostname$route" 2>&1 |
      grep -E '^[0-9]{3} |Serial Number:' | head -2 | paste -sd ' ' -) || true
    echo "Inside $namespace/$pod $route: $answer"
  done
done

# kubectl chooses a free local port for each forward and prints it.
forwarded=$(mktemp)
trap 'rm -f "$forwarded"' EXIT
for backend in deploy/trove-server:8080 deploy/trove-web:8080 deploy/keycloak:8443; do
  kubectl port-forward -n trove "${backend%:*}" ":${backend##*:}" >"$forwarded" 2>&1 &
  forward=$!
  port=
  for _ in {1..20}; do
    # Read after the liveness check, so output written before an exit is seen.
    running=true
    kill -0 "$forward" 2>/dev/null || running=false
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$forwarded" | head -1)
    [[ -n $port || $running == false ]] && break
    sleep 1
  done
  if [[ -n $port ]]; then
    echo "Backend $backend: $(served "127.0.0.1:$port" || true)"
  else
    echo "Backend $backend: no port forward"
  fi
  kill "$forward" 2>/dev/null || true
  wait "$forward" 2>/dev/null || true
done
