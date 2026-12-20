# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Names and immutable applied binding for the two Barman archives."""

import re


DATABASES = ("trove-db", "keycloak-db")
GENERATION_PATTERN = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
TRANSITION_REQUIRED = ("A new archive generation requires independently verified retained recovery, a stopped and fenced "
                       "runtime, empty target prefixes and a reviewed persistent generation transition.")


def names(generation):
    if generation is not None and (type(generation) is not str or not re.fullmatch(GENERATION_PATTERN, generation)):
        raise ValueError("Archive generation must be a canonical lowercase UUID.")
    return {database: database if generation is None else f"{database}-{generation}" for database in DATABASES}


def plugins(generation, database):
    name = names(generation)[database]
    parameters = {"barmanObjectName": "trove-backup"}
    if generation is not None:
        parameters["serverName"] = name
    return [{"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True, "parameters": parameters}]


def validate(generation, environment, policy):
    names(generation)
    if generation is not None and (environment != "dev" or type(policy) is not dict or set(policy) != {"mode", "window_days"} or policy.get("mode") != "bounded"
                                   or type(policy.get("window_days")) is not int or policy["window_days"] <= 0):
        raise ValueError("A named archive generation requires bounded dev recovery.")


def require_applied(generation, outputs, environment):
    validate(generation, environment, outputs.get("recovery_policy", {}))
    applied = outputs.get("archive_generation")
    validate(applied, environment, outputs.get("recovery_policy", {}))
    if generation != applied:
        raise ValueError(TRANSITION_REQUIRED)


def site_generation(values):
    """Legacy site values have no generation field; new values use an empty string for legacy."""
    if not isinstance(values, dict):
        raise ValueError("Unknown applied site values for the archive generation.")
    generation = values.get("archive_generation", "")
    if generation == "":
        return None
    if generation is None:
        raise ValueError("Unknown applied site archive generation.")
    names(generation)
    return generation


def require_existing_root(generation, site, root_exists):
    if site is not None:
        if type(site) is not dict or type(site.get("input")) is not dict or type(site.get("output")) is not dict:
            raise ValueError("Unknown applied site archive generation marker.")
        previous = site_generation(site["input"])
        if site_generation(site["output"]) != previous or previous != generation:
            raise ValueError("Existing cluster archive generation cannot be changed in place.")
    elif generation is not None:
        raise ValueError(TRANSITION_REQUIRED)
    if generation is not None and not root_exists:
        # A stopped-runtime freshness observation is not a persistent transition
        # receipt. The ordered recovery bootstrap must establish that receipt
        # and the new root together before this ordinary setup can continue.
        raise ValueError(TRANSITION_REQUIRED)
