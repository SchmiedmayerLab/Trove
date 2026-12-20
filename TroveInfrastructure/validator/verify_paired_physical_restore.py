"""Verify a synthetic physical PostgreSQL pair in a disposable offline container."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import uuid

from verify_backup_restore import DATABASE_EVIDENCE, RecoveryStateMismatch, require_current_state
from verify_process_restart import POSTGRES_IMAGE, require

CLUSTERS = ("application", "realm")
PHASES = ("base", "target", "current", "restored")
SCRIPT = Path(__file__).with_name("paired_physical_restore.sh")


def fixture_script():
    script = SCRIPT.read_text()
    marker = "# DATABASE_EVIDENCE_SQL"
    require(script.count(marker) == 1, "Missing shared database observation")
    return script.replace(marker, DATABASE_EVIDENCE.read_text())


def container_command(docker, name):
    return [*docker, "run", "--rm", "--name", name, "--label", f"org.trove.fixture={name}", "--network", "none", "--pull", "never",
            "--read-only", "--tmpfs", "/tmp:rw,nosuid,nodev,size=768m,mode=1777",
            "--user", "postgres", "--entrypoint", "/bin/sh", "-i", POSTGRES_IMAGE, "-s"]


def local_docker():
    env = dict(os.environ)
    host = env.get("DOCKER_HOST") if not env.get("DOCKER_CONTEXT") else None
    if host is None:
        context = subprocess.run(["docker", "context", "show"], env=env, capture_output=True, text=True,
                                 timeout=15, check=True).stdout.strip()
        host = subprocess.run(["docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}", context],
                              env=env, capture_output=True, text=True, timeout=15, check=True).stdout.strip()
    require(host.startswith("unix:///"), "Physical recovery fixture requires a local Unix Docker socket")
    socket = Path(host.removeprefix("unix://"))
    require(socket.is_absolute() and stat.S_ISSOCK(socket.stat().st_mode), "Docker endpoint is not a local socket")
    for variable in ("DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH", "DOCKER_CONFIG"):
        env.pop(variable, None)
    return ["docker", "--host", f"unix://{socket}"], env


def cleanup_container(docker, env, name):
    inspected = subprocess.run([*docker, "container", "inspect", "--format",
                              '{{index .Config.Labels "org.trove.fixture"}} {{.Id}}', name],
                               env=env, capture_output=True, text=True, timeout=15)
    if inspected.returncode:
        require(inspected.stderr.strip() in (f"Error: No such object: {name}", f"Error: No such container: {name}",
                                             f"Error response from daemon: No such container: {name}"),
                "Could not confirm paired restore fixture container cleanup")
        return
    fields = inspected.stdout.split()
    require(len(fields) == 2 and fields[0] == name and re.fullmatch(r"[0-9a-f]{64}", fields[1]) is not None,
            "Refusing cleanup without exact fixture container identity")
    removed = subprocess.run([*docker, "container", "rm", "--force", fields[1]],
                             env=env, capture_output=True, text=True, timeout=30)
    require(removed.returncode == 0 or removed.stderr.strip() in (
                f"Error: No such container: {fields[1]}", f"Error response from daemon: No such container: {fields[1]}"),
            "Could not remove the exact paired restore fixture container")


def read_states(output: str) -> dict[str, dict[str, str]]:
    states = {phase: {} for phase in PHASES}
    for line in output.splitlines():
        if not line.startswith("STATE "):
            continue
        match = re.fullmatch(r"STATE (application|realm) (base|target|current|restored) ([0-9a-f]{64})", line)
        require(match is not None, "Malformed physical fixture state")
        cluster, phase, digest = match.groups()
        require(cluster not in states[phase], "Duplicate physical fixture state")
        states[phase][cluster] = digest
    for state in states.values():
        require(set(state) == set(CLUSTERS), "Incomplete physical recovery pair")
    return states


def verify_authority(states: dict[str, dict[str, str]]) -> None:
    target = states["target"]
    restored = states["restored"]
    current = states["current"]
    # Positive control: the complete recovered pair matches the known target.
    # This is a historical-state comparison only; no runtime is provisioned.
    require_current_state(restored, target)
    for cluster in CLUSTERS:
        require(states["base"][cluster] != target[cluster], f"{cluster} target did not advance beyond base")
        require(current[cluster] != target[cluster], f"{cluster} post-target restriction did not change authority")

    try:
        require_current_state(restored, None)
    except RecoveryStateMismatch:
        raise RuntimeError("Unknown authority was classified as a stale comparison")
    except RuntimeError as error:
        require("unknown" in str(error), "Unexpected unknown-authority failure")
    else:
        raise RuntimeError("Unknown authority was accepted")

    # Refuse both the complete current pair and a partly stale pair. Neither
    # database's matching historical state can authorize the other database.
    for authority in (current, {**target, "application": current["application"]},
                      {**target, "realm": current["realm"]}):
        try:
            require_current_state(restored, authority)
        except RecoveryStateMismatch:
            continue
        raise RuntimeError("Stale recovery authority was accepted")


def main():
    docker, env = local_docker()
    name = f"trove-paired-restore-{uuid.uuid4().hex}"
    print(f"Pinned image: {POSTGRES_IMAGE}", flush=True)
    with tempfile.TemporaryDirectory(prefix="trove-paired-docker-") as config:
        env["DOCKER_CONFIG"] = config
        try:
            completed = subprocess.run(container_command(docker, name), input=fixture_script(), text=True,
                                       stdout=subprocess.PIPE, env=env, timeout=900, check=False)
            print(completed.stdout, end="", flush=True)
        finally:
            cleanup_container(docker, env, name)
    completed.check_returncode()
    verify_authority(read_states(completed.stdout))
    print("PASS: paired named physical targets verified; unknown and post-target authority refused; no promotion.")


if __name__ == "__main__":
    main()
