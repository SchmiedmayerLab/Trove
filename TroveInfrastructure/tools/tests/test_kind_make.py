# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
DRIVER = r"""
import os
from pathlib import Path
import sys
import tempfile

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
kubeconfig = Path(os.environ["KUBECONFIG"])
if tool == "mktemp":
    assert not args, args
    fd, path = tempfile.mkstemp(dir=os.environ["TMPDIR"])
    os.close(fd)
    if sys.platform == "darwin" and Path(path).is_relative_to("/private/var"):
        path = str(Path("/") / Path(path).relative_to("/private"))
    print(path)
    with open(os.environ["TROVE_KIND_TEST_CALLS"], "a") as calls:
        print(tool, path, sep="\t", file=calls)
    sys.exit(0)

with open(os.environ["TROVE_KIND_TEST_CALLS"], "a") as calls:
    print(tool, kubeconfig, sep="\t", file=calls)
if tool == "kind":
    assert args == ["get", "kubeconfig", "--name", "trove"], args
    if os.environ["TROVE_KIND_TEST_MODE"] == "export-fails":
        sys.exit(21)
    if os.environ["TROVE_KIND_TEST_MODE"] == "export-empty":
        sys.exit(0)
    print("synthetic kind configuration")
else:
    assert kubeconfig.read_text() == "synthetic kind configuration\n"
    assert kubeconfig.parent.resolve() == Path(os.environ["TMPDIR"]).resolve()
    if tool == "kubectl":
        if "health.status" in args[-1]:
            print("Healthy")
        elif "sync.status" in args[-1]:
            print("Synced")
        elif args[:2] == ["get", "secret"]:
            print("c3ludGhldGljIGNlcnRpZmljYXRl")
        else:
            assert args == ["get", "applications", "-n", "argocd"], args
    elif tool == "curl":
        assert args[-1].startswith("https://localhost/"), args
        if os.environ["TROVE_KIND_TEST_MODE"] == "smoke-fails":
            sys.exit(22)
"""

DEV_DRIVER = r"""
import json
import os
from pathlib import Path
import sys

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
mode = os.environ["TROVE_KIND_TEST_MODE"]
kubeconfig = Path(os.environ["KUBECONFIG"])
revision = "0123456789abcdef0123456789abcdef01234567"
with open(os.environ["TROVE_KIND_TEST_CALLS"], "a") as calls:
    print(tool, *args, sep="\t", file=calls)

if tool == "kind":
    if args == ["get", "clusters"]:
        print("trove")
    elif args == ["get", "nodes", "--name", "trove"]:
        print("trove-control-plane")
        if mode == "other-node":
            print("trove-worker")
    else:
        assert args == ["get", "kubeconfig", "--name", "trove"], args
        print("synthetic kind configuration")
elif tool == "python3":
    assert args == ["tools/setup.py", "--branch", "fixture"], args
    assert kubeconfig.parent.resolve() == Path(os.environ["TMPDIR"]).resolve()
    Path(os.environ["TMPDIR"], "bootstrap-kubeconfig").write_text(str(kubeconfig))
    os.execv(sys.executable, [sys.executable, "-B", *args])
elif tool == "git":
    if args == ["rev-parse", "--verify", "HEAD"]:
        print(revision)
    elif args != ["status", "--porcelain"]:
        assert args == ["ls-remote", "--heads", "origin", "fixture"], args
        print(f"{revision}\trefs/heads/fixture")
elif tool == "docker" and args[0] == "exec":
    assert args[:4] == ["exec", "--interactive", "trove-control-plane", "sh"], args
    if mode == "exec-fails":
        sys.exit(21)
elif tool == "docker":
    nodes = ["trove-control-plane", "trove-worker"] if mode == "other-node" else ["trove-control-plane"]
    assert args == ["inspect", "--type", "container", "--format", "{{json .NetworkSettings.Ports}}", *nodes], args
    if mode == "inspect-fails":
        sys.exit(21)
    ports = {"6443/tcp": [{"HostIp": "127.0.0.1", "HostPort": "49167"}],
             "30080/tcp": [{"HostIp": "127.0.0.1", "HostPort": "80"}],
             "30443/tcp": [{"HostIp": "127.0.0.1", "HostPort": "443"}]}
    if mode in ("loopback", "api-ipv4-wildcard", "api-ipv6-wildcard", "api-non-loopback"):
        address = {"loopback": "::1", "api-ipv4-wildcard": "0.0.0.0",
                   "api-ipv6-wildcard": "::", "api-non-loopback": "192.0.2.1"}[mode]
        ports["6443/tcp"].append({"HostIp": address, "HostPort": "49168"})
        ports["30443/tcp"].append({"HostIp": "::1", "HostPort": "443"})
    elif mode == "api-other-target":
        ports["16443/tcp"] = ports.pop("6443/tcp")
    elif mode == "missing":
        ports["30443/tcp"] = None
    elif mode == "wrong-port":
        ports["30443/tcp"][0]["HostPort"] = "8443"
    elif mode == "wrong-target":
        ports["9999/tcp"] = [{"HostIp": "::1", "HostPort": "443"}]
    elif mode in ("ipv4-wildcard", "ipv6-wildcard"):
        address = "0.0.0.0" if mode == "ipv4-wildcard" else "::"
        ports["30443/tcp"].append({"HostIp": address, "HostPort": "443"})
    elif mode == "non-loopback":
        ports["30080/tcp"][0]["HostIp"] = "192.0.2.1"
    print(json.dumps(ports))
    if mode == "other-node":
        print(json.dumps({"9999/tcp": [{"HostIp": "0.0.0.0", "HostPort": "443"}]}))
elif tool == "kubectl":
    assert kubeconfig.read_text() == "synthetic kind configuration\n"
    if args == ["config", "view", "--minify", "-o", "json"]:
        context = "foreign" if mode == "foreign-context" else "kind-trove"
        cluster = "foreign" if mode == "foreign-cluster" else "kind-trove"
        host = {"api-other-host": "127.0.0.2", "api-remote": "192.0.2.1"}.get(mode, "127.0.0.1")
        port = 49168 if mode == "api-other-port" else 49167
        endpoint = {"server": f"https://{host}:{port}"}
        if mode == "api-proxy":
            endpoint["proxy-url"] = "https://192.0.2.1:3128"
        print(json.dumps({"current-context": context,
                          "contexts": [{"name": context, "context": {"cluster": cluster}}],
                          "clusters": [{"name": cluster, "cluster": endpoint}]}))
    elif args[:2] == ["get", "endpointslices"]:
        print(json.dumps({"items": [{
            "addressType": "IPv4", "ports": [{"name": "https", "port": 6443, "protocol": "TCP"}],
            "endpoints": [{"conditions": {"ready": True}, "addresses": ["172.19.0.2"]}],
        }]}))
    elif args[:2] == ["get", "application/root-dev"]:
        target = "fixture" if Path(os.environ["TMPDIR"], "bootstrap-kubeconfig").exists() else revision
        print(json.dumps({"status": {
            "sync": {"status": "Synced", "comparedTo": {"source": {"targetRevision": target}}},
            "health": {"status": "Healthy"},
        }}))
    else:
        assert args[0] in ("wait", "apply"), args
else:
    assert tool == "helm" and args[0] in ("repo", "upgrade"), args
"""


class KindMakeTests(unittest.TestCase):
    def run_dev(self, scratch, mode, *, make=False, helm_environment=None):
        tools = scratch / "bin"
        tools.mkdir()
        for tool in ("kind", "docker", "python3", "git", "kubectl", "helm", "mktemp"):
            driver = tools / tool
            driver.write_text(f"#!{sys.executable}\n" + (DRIVER if tool == "mktemp" else DEV_DRIVER))
            driver.chmod(0o755)
        kubeconfig = scratch / "current.yaml"
        original = "ambient configuration\n" if make else "synthetic kind configuration\n"
        kubeconfig.write_text(original)
        calls = scratch / "calls"
        command = ["make", "dev", "BRANCH=fixture"] if make else [
            sys.executable, "-B", "tools/setup.py", "--revision", "0123456789abcdef0123456789abcdef01234567",
        ]
        environment = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", KUBECONFIG=str(kubeconfig),
                           TMPDIR=str(scratch), TROVE_KIND_TEST_MODE=mode, TROVE_KIND_TEST_CALLS=str(calls),
                           APPLICATION_SYNC_TIMEOUT="5", REPOSITORY_TOKEN="",
                           KIND_EXPERIMENTAL_PROVIDER="podman" if mode == "other-provider" else "docker")
        environment.pop("HELM_KUBECONTEXT", None)
        environment.pop("HELM_KUBEAPISERVER", None)
        environment.update(helm_environment or {})
        result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=15, env=environment)
        self.assertEqual(kubeconfig.read_text(), original)
        calls = [line.split("\t") for line in calls.read_text().splitlines()]
        return result, calls

    def test_make_dev_supplies_and_removes_isolated_kind_kubeconfig(self):
        for mode in ("loopback", "api-ipv4-wildcard"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                scratch = Path(directory).resolve()
                result, calls = self.run_dev(scratch, mode, make=True)
                self.assertEqual(result.returncode == 0, mode == "loopback", result.stdout + result.stderr)
                self.assertEqual(calls[1:4], [
                    ["kind", "get", "clusters"],
                    ["kind", "get", "kubeconfig", "--name", "trove"],
                    ["python3", "tools/setup.py", "--branch", "fixture"],
                ])
                kubeconfig = (scratch / "bootstrap-kubeconfig").read_text()
                self.assertEqual(calls[0], ["mktemp", kubeconfig])
                self.assertFalse(Path(kubeconfig).exists())
                if mode != "loopback":
                    self.assertIn("Refusing dev bootstrap", result.stderr)
                    self.assertEqual(calls[-1][:2], ["docker", "inspect"])

    def test_direct_bootstrap_accepts_kind_context_and_loopback_api_on_ephemeral_ports(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_dev(Path(directory).resolve(), "loopback")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual([call[:2] for call in calls[2:7]], [
            ["kubectl", "config"], ["kind", "get"], ["docker", "inspect"], ["docker", "exec"], ["helm", "repo"],
        ])
        self.assertIn(["kubectl", "apply", "-f", "-"], calls)

    def test_bootstrap_stops_without_a_traceback_when_a_node_cannot_be_configured(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_dev(Path(directory).resolve(), "exec-fails")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Failed: ", result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertFalse(any(call[0] == "helm" for call in calls), calls)

    def test_dev_bootstrap_refuses_helm_target_overrides_before_install(self):
        for override, value in {
            "HELM_KUBECONTEXT": "foreign-cluster",
            "HELM_KUBEAPISERVER": "https://192.0.2.1:6443",
        }.items():
            for make in (False, True):
                with self.subTest(override=override, make=make), tempfile.TemporaryDirectory() as directory:
                    result, calls = self.run_dev(Path(directory).resolve(), "loopback", make=make,
                                                 helm_environment={override: value})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("Refusing dev bootstrap", result.stderr)
                    self.assertIn(override, result.stderr)
                    self.assertFalse(any(call[0] in ("helm", "kubectl") for call in calls), calls)

    def test_direct_bootstrap_refuses_unsafe_bindings_and_foreign_configs_before_mutation(self):
        for mode, reason in {
            "api-ipv4-wildcard": "non-loopback 0.0.0.0 (host port 49168)",
            "api-ipv6-wildcard": "non-loopback :: (host port 49168)",
            "api-non-loopback": "non-loopback 192.0.2.1 (host port 49168)",
            "api-other-target": "does not match a Docker 6443/tcp binding",
            "api-other-host": "does not match a Docker 6443/tcp binding",
            "api-other-port": "does not match a Docker 6443/tcp binding",
            "api-remote": "with a loopback IP",
            "api-proxy": "without a proxy",
            "foreign-context": "share a kind-<name> name",
            "foreign-cluster": "share a kind-<name> name",
            "missing": "Expected Docker ingress mappings",
            "wrong-port": "Expected Docker ingress mappings",
            "wrong-target": "maps host port 443 to 9999/tcp",
            "ipv4-wildcard": "non-loopback 0.0.0.0 (host port 443)",
            "ipv6-wildcard": "non-loopback :: (host port 443)",
            "non-loopback": "non-loopback 192.0.2.1 (host port 80)",
            "other-node": "trove-worker publishes",
            "inspect-fails": "returned non-zero exit status 21",
            "other-provider": "Docker is required",
        }.items():
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                result, calls = self.run_dev(Path(directory).resolve(), mode)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Refusing dev bootstrap", result.stderr)
                self.assertIn(reason, result.stderr)
                self.assertFalse(any(call[0] == "helm" or call[:2] == ["docker", "exec"] for call in calls), calls)
                self.assertEqual(
                    [call[1:] for call in calls if call[0] == "kubectl"],
                    [] if mode == "other-provider" else [["config", "view", "--minify", "-o", "json"]],
                )

    def test_make_test_uses_kind_kubeconfig_and_cleans_up(self):
        for mode in ("success", "export-fails", "export-empty", "smoke-fails"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                scratch = Path(directory).resolve()
                tools = scratch / "bin"
                tools.mkdir()
                for tool in ("mktemp", "kind", "kubectl", "curl"):
                    driver = tools / tool
                    driver.write_text(f"#!{sys.executable}\n{DRIVER}")
                    driver.chmod(0o755)
                ambient = scratch / "ambient.yaml"
                ambient.write_text("ambient configuration\n")
                calls = scratch / "calls"
                result = subprocess.run(
                    ["make", "test"], cwd=ROOT, capture_output=True, text=True, timeout=15,
                    env=dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", KUBECONFIG=str(ambient),
                             TMPDIR=str(scratch), SMOKE_TEST_TIMEOUT="60", TROVE_KIND_TEST_MODE=mode, TROVE_KIND_TEST_CALLS=str(calls)),
                )
                self.assertEqual(result.returncode == 0, mode == "success", result.stdout + result.stderr)
                commands = [line.split("\t") for line in calls.read_text().splitlines()]
                allocated = [Path(path) for tool, path in commands if tool == "mktemp"]
                self.assertEqual(len(allocated), 1 if mode.startswith("export-") else 2)
                for path in allocated:
                    self.assertEqual(path.parent.resolve(), scratch.resolve())
                    self.assertFalse(path.exists())
                self.assertEqual(commands[1], ["kind", str(ambient)])
                smoke = [(tool, config) for tool, config in commands[2:] if tool != "mktemp"]
                if mode.startswith("export-"):
                    self.assertEqual(smoke, [])
                else:
                    # The web root, API health and the discovery documents of both realms.
                    self.assertEqual(sum(tool == "curl" for tool, _ in smoke), 4 if mode == "success" else 1)
                    self.assertEqual({Path(config) for _, config in smoke}, {allocated[0]})
                self.assertEqual(ambient.read_text(), "ambient configuration\n")
