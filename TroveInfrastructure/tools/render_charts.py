# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Render every Helm chart of an Argo CD overlay the way Argo CD does.

Writes one file per Application to the output directory, using the chart
version, namespace, value files and valuesObject of each chart source, for
validation with kubeconform:

    python3 tools/render_charts.py argocd-apps/aws OUTPUT
"""

import argparse
from pathlib import Path
import subprocess

import yaml


ROOT = Path(__file__).resolve().parents[1]


def chart_sources(application):
    spec = application["spec"]
    return [source for source in spec.get("sources", [spec.get("source")]) if "chart" in source]


def render(application, source):
    """Return the chart's manifests, including CRDs, for one Application source."""
    helm = source.get("helm", {})
    arguments = ["helm", "template", application["metadata"]["name"], source["chart"],
                 "--repo", source["repoURL"], "--version", source["targetRevision"],
                 "--namespace", application["spec"]["destination"]["namespace"], "--include-crds"]
    for path in helm.get("valueFiles", []):
        arguments += ["--values", str(ROOT.parent / path.removeprefix("$values/"))]
    arguments += ["--values", "-"]
    result = subprocess.run(arguments, input=yaml.safe_dump(helm.get("valuesObject", {})),
                            capture_output=True, text=True, check=True, timeout=300)
    return result.stdout


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("overlay", type=Path, help="Argo CD overlay, relative to TroveInfrastructure")
    parser.add_argument("output", type=Path)
    arguments = parser.parse_args()
    overlay = subprocess.run(["kubectl", "kustomize", str(ROOT / arguments.overlay)],
                             capture_output=True, text=True, check=True, timeout=60).stdout
    arguments.output.mkdir(parents=True, exist_ok=True)
    for application in yaml.safe_load_all(overlay):
        for source in chart_sources(application):
            path = arguments.output / f"{application['metadata']['name']}.yaml"
            path.write_text(render(application, source))
            print(f"Rendered {source['chart']} {source['targetRevision']} to {path}")


if __name__ == "__main__":
    main()
