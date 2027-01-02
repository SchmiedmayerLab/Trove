# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Provide kubeconform with schemas from the deployed External Secrets and Calico releases."""

import argparse
import json
from pathlib import Path
import re
import urllib.request

import yaml


ROOT = Path(__file__).resolve().parents[1]


# The Application with the release, the group and kind, and where the release keeps the definition.
SOURCES = (
    ("base/external-secrets-operator.yaml", "external-secrets.io", "ClusterSecretStore",
     "external-secrets/external-secrets/{version}/deploy/crds/bundle.yaml"),
    ("aws/calico.yaml", "crd.projectcalico.org", "NetworkPolicy",
     "projectcalico/calico/{version}/libcalico-go/config/crd/crd.projectcalico.org_networkpolicies.yaml"),
)


def served_schema(bundle: str, group: str, kind: str) -> dict[str, object]:
    """Require the exact v1 schema; never skip validation."""
    for document in yaml.safe_load_all(bundle):
        if not isinstance(document, dict) or document.get("kind") != "CustomResourceDefinition":
            continue
        spec = document["spec"]
        if spec["group"] != group or spec["names"]["kind"] != kind:
            continue
        for version in spec["versions"]:
            if version["name"] == "v1" and version["served"]:
                schema = version["schema"]["openAPIV3Schema"]
                if not isinstance(schema, dict) or schema.get("type") != "object":
                    raise ValueError(f"Invalid {kind} schema")
                return schema
    raise ValueError(f"The deployed release does not provide {group} {kind} v1")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    for application, group, kind, path in SOURCES:
        source = yaml.safe_load((ROOT / "argocd-apps" / application).read_text())["spec"]["source"]
        version = "v" + str(source["targetRevision"]).removeprefix("v")
        if re.fullmatch(r"v\d+\.\d+\.\d+", version) is None:
            raise ValueError(f"Expected a pinned release in {application}")
        with urllib.request.urlopen("https://raw.githubusercontent.com/" + path.format(version=version), timeout=30) as response:
            schema = served_schema(response.read().decode("utf-8"), group, kind)
        destination = args.output / group
        destination.mkdir(parents=True, exist_ok=True)
        (destination / f"{kind.lower()}_v1.json").write_text(json.dumps(schema) + "\n")
        print(f"Prepared {kind} v1 schema from {source['chart']} {version}")


if __name__ == "__main__":
    main()
