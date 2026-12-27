# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""The database operator's grant script against PostgreSQL servers with and without an acceptable certificate.

The server job of Build and Test runs it. Elsewhere set TROVE_OPERATOR_POSTGRES_DOCKER=1, with openssl on the path and
the image of the operator Job already pulled; without it the test is skipped. PostgreSQL and psql run in one disposable
container without a network. The server's own client is covered by DatabaseTransportTests in TroveServer.
"""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[2]
JOB = (ROOT / "database-operator/job.yaml").read_text()
SETTINGS = (ROOT / "apps/base/server/configmap.yaml").read_text()
AUTHORITY = """
[req]
prompt = no
distinguished_name = name
x509_extensions = authority
[name]
commonName = {name}
[authority]
basicConstraints = critical, CA:true
keyUsage = critical, keyCertSign
[ca]
default_ca = fixture
[fixture]
database = index.txt
serial = serial
new_certs_dir = .
default_md = sha256
policy = subject
unique_subject = no
[subject]
commonName = supplied
[server]
subjectAltName = DNS:{name}
"""


def openssl(directory, *arguments):
    subprocess.run(["openssl", *arguments], cwd=directory, capture_output=True, check=True, timeout=60)


def create_authority(directory, name):
    directory.mkdir()
    (directory / "index.txt").write_text("")
    (directory / "serial").write_text("01\n")
    (directory / "authority.cnf").write_text(AUTHORITY.format(name=name))
    openssl(directory, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "authority.cnf", "-days", "2",
            "-keyout", "authority.key", "-out", "authority.pem")
    return directory


def create_certificate(authority, hostname, expired=False):
    """The certificate and key of a server, signed by the authority in the given directory."""
    (authority / "server.cnf").write_text(AUTHORITY.format(name=hostname))
    openssl(authority, "req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "server.cnf",
            "-keyout", "server.key", "-out", "server.csr")
    validity = ("-startdate", "20200101000000Z", "-enddate", "20200102000000Z") if expired else ("-days", "1")
    openssl(authority, "ca", "-batch", "-notext", "-config", "server.cnf", "-cert", "authority.pem", "-keyfile", "authority.key",
            "-extensions", "server", *validity, "-in", "server.csr", "-out", "server.pem")
    return (authority / "server.pem").read_text(), (authority / "server.key").read_text()


@unittest.skipUnless(os.environ.get("TROVE_OPERATOR_POSTGRES_DOCKER") == "1", "set TROVE_OPERATOR_POSTGRES_DOCKER=1")
class DatabaseOperatorTransportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        images = set(re.findall(r"image: (timescale/timescaledb:\S+)", JOB))
        if len(images) != 1:
            raise RuntimeError("The operator Job must run its grant scripts in one database image")
        cls.container = "trove-operator-transport-" + uuid4().hex
        cls.docker("run", "--detach", "--rm", "--pull=never", "--network=none", "--user", "postgres", "--name", cls.container,
                   "--entrypoint", "/bin/sh", images.pop(), "-c", "exec sleep 600")
        cls.addClassCleanup(cls.docker, "rm", "--force", "--volumes", cls.container)
        cls.execute("mkdir", "/tmp/operator")
        for script in ("grant-runtime.sh", "grant-runtime.sql"):
            cls.install(f"/tmp/operator/{script}", (ROOT / "database-operator" / script).read_text())
        # Trust authentication: only the transport may refuse a connection here.
        cls.execute("initdb", "-D", "/tmp/data", "-U", "trove_operator", "--auth=trust", "--no-locale", "--encoding=UTF8")

    @staticmethod
    def docker(*arguments, content=None, check=True):
        result = subprocess.run(["docker", *arguments], input=content or "", capture_output=True, text=True, timeout=120, check=False)
        if check and result.returncode:
            raise RuntimeError(f"docker {arguments[0]} failed: {result.stderr}")
        return result

    @classmethod
    def execute(cls, *command, **options):
        return cls.docker("exec", "--interactive", cls.container, *command, **options)

    @classmethod
    def install(cls, path, content):
        cls.execute("sh", "-c", 'umask 077; cat > "$1"', "install", path, content=content)

    def grant(self, authority, certificate, login):
        """Runs the grant script for one login as the Job does and returns its result with the log of the server it was given."""
        log = f"/tmp/server-{uuid4().hex}.log"
        options = "-c listen_addresses=localhost -c unix_socket_directories=/tmp -c log_connections=on"
        self.install("/tmp/authority.pem", authority)
        if certificate:
            for path, content in zip(("/tmp/server.pem", "/tmp/server.key"), certificate):
                self.install(path, content)
            options += " -c ssl=on -c ssl_cert_file=/tmp/server.pem -c ssl_key_file=/tmp/server.key"
        self.execute("pg_ctl", "-D", "/tmp/data", "-l", log, "-o", options, "-w", "start")
        try:
            mode, = re.findall(r"^  PGSSLMODE: (\S+)$", SETTINGS, re.MULTILINE)
            environment = {
                "PGHOST": "localhost", "PGPORT": "5432", "PGDATABASE": "postgres", "PGUSER": "trove_operator",
                "PGPASSWORD": "synthetic-operator-only", "PGSSLMODE": mode, "PGSSLROOTCERT": "/tmp/authority.pem",
                "PGCONNECT_TIMEOUT": "10", "DATABASE_PASSWORD": "synthetic-runtime-only", **login,
            }
            result = self.execute("env", *(f"{name}={value}" for name, value in environment.items()),
                                  "bash", "/tmp/operator/grant-runtime.sh", check=False)
        finally:
            self.execute("pg_ctl", "-D", "/tmp/data", "-m", "fast", "-w", "stop")
        return result, self.execute("cat", log).stdout

    def test_only_a_verified_server_receives_the_operator_session(self):
        with tempfile.TemporaryDirectory(prefix="trove-operator-transport-") as directory:
            # With the name of the trusted authority, the unknown one would fail at a signature, with varying messages.
            trusted = create_authority(Path(directory) / "trusted", "Trove Synthetic Test CA")
            unknown = create_authority(Path(directory) / "unknown", "Trove Synthetic Unknown CA")
            authority = (trusted / "authority.pem").read_text()
            certificate = create_certificate(trusted, "localhost")
            refused = {
                "plaintext": (None, "server does not support SSL, but SSL was required"),
                "unknown authority": (create_certificate(unknown, "localhost"), "certificate verify failed"),
                "expired": (create_certificate(trusted, "localhost", expired=True), "certificate verify failed"),
                "wrong host name": (create_certificate(trusted, "wrong.example.test"), 'does not match host name "localhost"'),
            }

        serving = {"DATABASE_USERNAME": "trove_runtime"}
        cleanup = {"DATABASE_USERNAME": "trove_cleanup", "DATABASE_RUNTIME_CLEANUP": "true",
                   "SERVING_DATABASE_USERNAME": serving["DATABASE_USERNAME"]}
        for login in (serving, cleanup):
            # The control reaches SQL and fails there, because this database has no Trove schema.
            with self.subTest(login=login["DATABASE_USERNAME"], server="trusted"):
                result, log = self.grant(authority, certificate, login)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Initialize the database schema before granting runtime access", result.stderr)
                self.assertRegex(log, r"connection authorized: user=trove_operator .*SSL enabled")

            for name, (unacceptable, message) in refused.items():
                with self.subTest(login=login["DATABASE_USERNAME"], server=name):
                    result, log = self.grant(authority, unacceptable, login)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(message, result.stderr)
                    self.assertNotIn("connection authorized", log)


if __name__ == "__main__":
    unittest.main()
