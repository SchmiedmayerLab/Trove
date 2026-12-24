#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""The pinned hashes of the task observation finalization functions match their SQL definitions."""

import hashlib
import pathlib
import re
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
SERVER = ROOT / "TroveServer/Sources/TroveServer"
MIGRATIONS = SERVER / "Migrations/Postgres"
DEFINITION = MIGRATIONS / "SQL/CreateTaskObservationFinalization.sql"
VERIFIER = "trove_check_task_observation_finalization"
# Swift inserts text into these bodies. Only the database that runs the verifier can compare them.
INTERPOLATED = {"trove_guard_task_observation_derivation", "trove_guard_clinical_event_source_admission"}


def statements():
    """The SQL file and the multiline string literals of the migrations, as Swift passes them to PostgreSQL."""
    yield DEFINITION.read_text()
    for path in sorted(MIGRATIONS.glob("*.swift")):
        for text, indentation in re.findall(r'"""\n(.*?)\n( *)"""', path.read_text(), re.DOTALL):
            yield re.sub("^" + indentation, "", text, flags=re.MULTILINE).replace("\\\\", "\\")


def bodies():
    """PostgreSQL stores the text between the dollar quotes as the function body."""
    functions = [match for text in statements() for match in re.findall(
        r"^CREATE (?:OR REPLACE )?FUNCTION public\.(\w+)\([^;]*?\sAS (\$\w*\$)(.*?)\2", text, re.DOTALL | re.MULTILINE,
    )]
    defined = {name: body for name, _, body in functions}
    assert len(defined) == len(functions), "A function is defined twice"
    return defined


def digest(body):
    return hashlib.sha256(body.encode()).hexdigest()


class FinalizationPinTests(unittest.TestCase):
    def test_operator_and_server_pin_the_defined_verifier(self):
        expected = digest(bodies()[VERIFIER])
        for path in (
            ROOT / "TroveInfrastructure/database-operator/grant-runtime.sql",
            SERVER / "Core/DatabaseRuntimePrivileges+TaskObservationFinalization.swift",
        ):
            with self.subTest(path=path.name):
                self.assertEqual(re.findall(r"\b[0-9a-f]{64}\b", path.read_text()), [expected])

    def test_verifier_pins_the_defined_functions(self):
        pinned = dict(re.findall(r"\('(\w+)\([\w,]*\)', [^)\n]*'([0-9a-f]{64})'\)", DEFINITION.read_text()))
        defined = bodies()
        self.assertGreater(len(pinned), len(INTERPOLATED))
        self.assertEqual({name for name in pinned if "\\(" in defined[name]}, INTERPOLATED)
        for name in pinned.keys() - INTERPOLATED:
            with self.subTest(function=name):
                self.assertEqual(pinned[name], digest(defined[name]))


if __name__ == "__main__":
    unittest.main()
