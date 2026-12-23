#!/bin/sh
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Opens a TCP connection to each HOST:PORT and prints whether it was established.
# Runs in a probe pod of probe-pods.yaml:
#   kubectl exec -i -n NAMESPACE POD -- sh -s -- HOST:PORT ... < probe.sh
# An established telnet session lasts until the time limit, so curl's exit
# status does not show the connection; its verbose output does.

for target in "$@"; do
  output=$(curl -sv --connect-timeout 5 --max-time 6 "telnet://$target" </dev/null 2>&1)
  status=$?
  if printf '%s\n' "$output" | grep -qE 'Connected to|Established connection'; then
    result=connected
  elif [ "$status" -eq 28 ]; then
    result="blocked (no connection within 5 s)"
  elif [ "$status" -eq 7 ]; then
    result="blocked (connection refused)"
  elif [ "$status" -eq 6 ]; then
    result="name not resolved"
  else
    result="error (curl exit $status)"
  fi
  printf '%s -> %s\n' "$target" "$result"
done
