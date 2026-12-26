# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Repeat a read of the AWS CLI or kubectl that does not end in time.

A single call can hang although the next one answers at once. The AWS CLI repeats a request itself, but only after its
own 60 seconds without an answer, so a caller with a shorter limit ends it first. kubectl does not repeat a request that
reached its --request-timeout. The limit of one attempt stays with the caller.

Only a missing answer is repeated. An answer, also a refusal, is returned as it is. A command that is not listed here runs
once, because it can have taken effect before it was ended.
"""

import contextlib
import os
import re
import signal
import subprocess
import sys

ATTEMPTS = 3
# Seconds for one attempt of the reads that this file runs as a command. A healthy kubectl first looks up the kind, each
# request within its --request-timeout of 30 seconds.
LIMIT = 120
# The operations that the callers read with. None of them changes anything or writes a file.
AWS_READS = {
    "eks": {"describe-cluster", "list-clusters"},
    "iam": {"get-role", "get-role-policy", "list-attached-role-policies", "list-role-policies", "list-roles"},
    "s3api": {"get-bucket-lifecycle-configuration", "get-bucket-location", "get-bucket-versioning", "head-object",
              "list-multipart-uploads", "list-object-versions"},
    "secretsmanager": {"describe-secret", "get-resource-policy", "get-secret-value", "list-secret-version-ids", "list-secrets"},
    "sts": {"get-caller-identity"},
}
# The global options that the callers pass before the command, with whether a value follows.
OPTIONS = {"aws": {"--region": True, "--output": True, "--no-cli-pager": False, "--no-cli-auto-prompt": False, "--no-paginate": False},
           "kubectl": {"--kubeconfig": True}}
# An answer of the API server or of AWS, also in a command that reads several objects. It is never repeated.
ANSWER = re.compile(rb"^(?:Error from server|error: You must be logged in to the server|(?:aws: \[ERROR\]: )?An error occurred \()", re.MULTILINE)
# How kubectl reports that its request timed out.
KUBECTL_TIMEOUT = re.compile(rb"^(?:Unable to connect to the server: .*(?:Client\.Timeout |i/o timeout|TLS handshake timeout)|"
                             rb"error: .*\(Client\.Timeout or context cancellation while reading body\))", re.MULTILINE)


class Unanswered(RuntimeError):
    """No attempt of a read was answered. The message names the command without its arguments."""


def read_name(command):
    """The name of a listed read, or None. Anything unknown counts as a change."""
    program, *rest = command
    options = OPTIONS.get(program, {})
    while rest and (rest[0] in options or program == "kubectl" and rest[0].startswith("--request-timeout=")):
        del rest[:2 if options.get(rest[0]) else 1]
    if program == "aws" and len(rest) > 1 and rest[1] in AWS_READS.get(rest[0], ()):
        return f"aws {rest[0]} {rest[1]}"
    if program == "kubectl" and (rest[:1] == ["get"] or rest[:1] == ["logs"] and not any(
            option == "-f" or option.startswith("--follow") for option in rest)):
        return f"kubectl {rest[0]}"
    return None


def unanswered(error, *, ended=False):
    """Whether this standard error holds no answer of the service. Unless the caller ended it, kubectl names its time limit."""
    error = error.encode() if isinstance(error, str) else error or b""
    return ANSWER.search(error) is None and (ended or KUBECTL_TIMEOUT.search(error) is not None)


def repeat(command, call):
    """Start the command with call(), which returns its result. A listed read is started again when it was not answered."""
    name = read_name(command)
    if name is None:
        return call()
    for _ in range(ATTEMPTS):
        try:
            result = call()
        except subprocess.TimeoutExpired as expired:
            if not unanswered(expired.stderr, ended=True):
                raise
            continue
        if command[0] != "kubectl" or result.returncode == 0 or not unanswered(result.stderr):
            return result
    raise Unanswered(f"{name} did not answer in {ATTEMPTS} attempts.")


def run(command, **options):
    """subprocess.run with repeated reads."""
    return repeat(command, lambda: subprocess.run(command, **options))


def limited(command, *, timeout, input=None, **options):
    """subprocess.run with captured output that also ends the children of the command, such as the `aws eks get-token` of kubectl.

    The command has its own process group, which a signal of the terminal does not reach. A signal that ends this process
    therefore ends the group first and then takes its usual effect."""
    with subprocess.Popen(command, stdin=subprocess.DEVNULL if input is None else subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, process_group=0, **options) as process:
        def end():
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(process.pid, signal.SIGKILL)

        def interrupted(number, _):
            end()
            signal.signal(number, handlers[number])
            signal.raise_signal(number)

        handlers = {number: handler for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
                    if (handler := signal.getsignal(number)) != signal.SIG_IGN}
        try:
            for number in handlers:
                signal.signal(number, interrupted)
            output, error = process.communicate(input, timeout=timeout)
        except BaseException:
            end()
            raise
        finally:
            for number, handler in handlers.items():
                signal.signal(number, handler)
    return subprocess.CompletedProcess(command, process.returncode, output, error)


if __name__ == "__main__":
    # Repeats the read of its arguments inside one session of the operator wrapper.
    try:
        ended = repeat(sys.argv[1:], lambda: limited(sys.argv[1:], timeout=LIMIT))
    except Unanswered as error:
        sys.exit(str(error))
    sys.stdout.buffer.write(ended.stdout)
    sys.stderr.buffer.write(ended.stderr)
    sys.exit(ended.returncode)
