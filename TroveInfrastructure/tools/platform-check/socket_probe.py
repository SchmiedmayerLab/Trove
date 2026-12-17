# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Open a TCP connection to each HOST:PORT and print whether it was established.

For containers without curl, such as the FHIR validator:
    kubectl exec -i -n trove deploy/trove-fhir-validator -c fhir-validator -- python3 - HOST:PORT ... < socket_probe.py
The output matches probe.sh.
"""

import socket
import sys


def probe(target, timeout=5):
    host, _, port = target.rpartition(":")
    try:
        with socket.create_connection((host, int(port)), timeout=timeout):
            return "connected"
    except socket.gaierror:
        return "name not resolved"
    except TimeoutError:
        return "blocked (no connection within 5 s)"
    except ConnectionRefusedError:
        return "blocked (connection refused)"
    except OSError as error:
        return f"error ({type(error).__name__})"


if __name__ == "__main__":
    for target in sys.argv[1:]:
        print(f"{target} -> {probe(target)}", flush=True)
