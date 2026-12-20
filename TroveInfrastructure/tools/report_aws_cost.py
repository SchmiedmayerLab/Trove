# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Report daily account costs from Cost Explorer through the provisioning operator."""

import argparse
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal, DecimalException, localcontext
import json
import os
from pathlib import Path
import re
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from verify_aws_runtime_plan import command_json, provisioning_identity, strict_json  # noqa: E402


DAY = timedelta(days=1)
GROUP = {"Type": "DIMENSION", "Key": "SERVICE"}
EXCLUDED_RECORD_TYPES = ["Credit", "Refund"]


class Refused(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise Refused(message)


def interval(start, end, today):
    try:
        first, last = date.fromisoformat(start), date.fromisoformat(end)
    except ValueError:
        raise Refused("Expected UTC dates in YYYY-MM-DD format.") from None
    require((first.isoformat(), last.isoformat()) == (start, end) and first < last <= today,
            "Expected a nonempty interval ending no later than today's UTC date.")
    return [(first + index * DAY).isoformat() for index in range((last - first).days)]


def verify_operator(environment, account):
    require(re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment)
            and re.fullmatch(r"[0-9]{12}", account), "Invalid expected environment or account.")
    require(os.environ.get("TROVE_ENVIRONMENT") == environment
            and os.environ.get("AWS_CONFIG_FILE") == "/dev/null"
            and os.environ.get("AWS_SHARED_CREDENTIALS_FILE") == "/dev/null"
            and os.environ.get("AWS_PAGER") == ""
            and all(os.environ.get(name) for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"))
            and all(name in {"AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN",
                             "AWS_REGION", "AWS_DEFAULT_REGION", "AWS_CONFIG_FILE",
                             "AWS_SHARED_CREDENTIALS_FILE", "AWS_PAGER", "AWS_CA_BUNDLE"}
                    for name in os.environ if name.startswith("AWS_")),
            "Run through the isolated provisioning operator for the expected environment.")
    try:
        identity = provisioning_identity(environment)
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError, RecursionError):
        raise Refused("Could not verify the expected provisioning identity.") from None
    require(identity["account"] == account, "Unexpected provisioning account.")


def usd(value):
    require(isinstance(value, str) and len(value) <= 64
            and re.fullmatch(r"-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]{1,2})?", value), "Invalid USD amount.")
    return Decimal(value)


def service_name(value):
    require(isinstance(value, str) and value and value == value.strip()
            and value.isprintable(), "Missing or invalid service name.")
    return value


def metric(metrics):
    require(isinstance(metrics, dict) and set(metrics) == {"UnblendedCost"},
            "Missing or invalid UnblendedCost metric.")
    value = metrics["UnblendedCost"]
    require(isinstance(value, dict) and value.get("Unit") == "USD", "Expected USD cost evidence.")
    return usd(value.get("Amount"))


def estimates(path):
    require(bool(path), "Expected a nonempty reviewed estimates path.")
    try:
        data = strict_json(Path(path).read_bytes())
    except (OSError, ValueError, RecursionError):
        raise Refused("Could not read the reviewed estimates JSON.") from None
    require(isinstance(data, dict) and set(data) == {"first_stage_monthly_usd", "daily_usd_by_service"}
            and isinstance(data["daily_usd_by_service"], dict) and data["daily_usd_by_service"],
            "Expected a first-stage limit and explicit per-service daily estimates.")
    limit = usd(data["first_stage_monthly_usd"])
    daily = {service_name(name): usd(amount) for name, amount in data["daily_usd_by_service"].items()}
    require(limit > 0 and all(amount >= 0 for amount in daily.values()),
            "Expected a positive spend stage and nonnegative estimates.")
    return limit, daily


def collect(account, start, end, dates):
    # The account filter prevents a management account's other linked accounts
    # from contributing. Match the stop budget's credit/refund exclusions
    # (setup-account.sh and account-setup.yaml) for every cost observation.
    filters = {"And": [
        {"Dimensions": {"Key": "LINKED_ACCOUNT", "Values": [account]}},
        {"Not": {"Dimensions": {"Key": "RECORD_TYPE", "Values": EXCLUDED_RECORD_TYPES,
                               "MatchOptions": ["EQUALS"]}}},
    ]}
    command = ["aws", "ce", "get-cost-and-usage", "--region", "us-east-1",
               "--output", "json", "--no-cli-pager", "--no-cli-auto-prompt", "--no-paginate",
               "--time-period", f"Start={start},End={end}", "--granularity", "DAILY",
               "--metrics", "UnblendedCost", "--group-by", "Type=DIMENSION,Key=SERVICE",
               "--filter", json.dumps(filters)]
    days = {}
    tokens = set()
    token = None
    expected = set(dates)
    while True:
        try:
            page = command_json(command + (["--next-page-token", token] if token else []))
        except (OSError, subprocess.SubprocessError, ValueError, RecursionError):
            raise Refused("Cost Explorer read failed or returned invalid JSON.") from None
        require(isinstance(page, dict) and isinstance(page.get("ResultsByTime"), list)
                and page.get("GroupDefinitions") == [GROUP], "Invalid Cost Explorer response.")
        page_dates = set()
        for row in page["ResultsByTime"]:
            require(isinstance(row, dict) and isinstance(row.get("TimePeriod"), dict),
                    "Invalid daily cost period.")
            period = row["TimePeriod"]
            day = period.get("Start")
            require(isinstance(day, str) and day in expected
                    and period.get("End") == (date.fromisoformat(day) + DAY).isoformat(),
                    "Unexpected daily cost period.")
            require(day not in page_dates, "Duplicate daily cost period on one page.")
            page_dates.add(day)
            require(type(row.get("Estimated")) is bool and isinstance(row.get("Groups"), list)
                    and isinstance(row.get("Total"), dict), "Invalid daily cost evidence.")
            observation = days.setdefault(day, {"estimated": row["Estimated"], "services": {}, "total": None})
            require(observation["estimated"] == row["Estimated"], "Conflicting daily estimated flags.")
            if row["Total"]:
                total = metric(row["Total"])
                require(observation["total"] in (None, total), "Conflicting daily cost totals.")
                observation["total"] = total
            for group in row["Groups"]:
                require(isinstance(group, dict) and isinstance(group.get("Keys"), list)
                        and len(group["Keys"]) == 1, "Invalid service group.")
                name = service_name(group["Keys"][0])
                require(name not in observation["services"], "Duplicate daily service cost evidence.")
                observation["services"][name] = metric(group.get("Metrics"))
        token = page.get("NextPageToken")
        if token is None:
            break
        require(isinstance(token, str) and token and token not in tokens,
                "Invalid or repeated Cost Explorer continuation token.")
        tokens.add(token)

    for observation in days.values():
        if observation["total"] is not None:
            require(observation["total"] == sum(observation["services"].values(), Decimal(0)),
                    "Daily total differs from grouped service costs.")
    return days


def summarize(days, dates, reviewed):
    daily = {}
    services = {}
    missing, empty = [], []
    for day in dates:
        if day not in days:
            missing.append(day)
            continue
        observation = days[day]
        costs = observation["services"]
        if not costs and observation["total"] is None:
            empty.append(day)
        daily[day] = {"estimated": observation["estimated"], "observed_usd": sum(costs.values(), Decimal(0))
                      if costs or observation["total"] is not None else None, "services_usd": costs}
        for name, amount in costs.items():
            services[name] = services.get(name, Decimal(0)) + amount

    complete = not missing and not empty
    total = sum(services.values(), Decimal(0))
    count = len(dates)
    projected = total * 730 / (24 * count) if complete else None
    result = {
        "scope": "account-wide",
        "metric": "UnblendedCost",
        "excluded_record_types": EXCLUDED_RECORD_TYPES,
        "start_utc": dates[0],
        "end_utc_exclusive": (date.fromisoformat(dates[-1]) + DAY).isoformat(),
        "requested_days": count,
        "missing_dates": missing,
        "empty_group_dates": empty,
        "complete_daily_evidence": complete,
        "at_least_seven_complete_utc_days": complete and count >= 7,
        "estimated_dates": [day for day, row in daily.items() if row["estimated"]],
        "daily": daily,
        "observed_usd_by_service": services,
        "observed_usd": total,
        "projected_monthly_usd_730_hours": format(projected, ".6f") if projected is not None else None,
    }
    if reviewed is not None:
        limit, expected = reviewed
        comparison = {}
        if complete:
            for name in sorted(services.keys() | expected.keys()):
                service_total = services.get(name, Decimal(0))
                observed = service_total / count
                estimate = expected.get(name)
                difference = None if not estimate else (observed - estimate) / estimate * 100
                expected_total = estimate * count if estimate is not None else None
                requires_explanation = (expected_total is None or
                                        abs(service_total - expected_total) > expected_total / 4)
                comparison[name] = {
                    "observed_daily_usd": format(observed, ".6f"),
                    "service_observed": name in services,
                    "expected_daily_usd": estimate,
                    "signed_variance_percent": format(difference, ".6f") if difference is not None else None,
                    "requires_explanation": requires_explanation,
                }
        result["comparison"] = {
            "first_stage_monthly_usd": limit,
            "projected_below_first_stage": total * 730 < limit * 24 * count if complete else None,
            "services": comparison if complete else None,
        }
    return result, complete


class ArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid cost report arguments. Use --help for usage.\n")


def main(arguments=None):
    parser = ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--expected-account", required=True)
    parser.add_argument("--start", required=True, help="Inclusive UTC date (YYYY-MM-DD)")
    parser.add_argument("--end", required=True, help="Exclusive UTC date (YYYY-MM-DD)")
    parser.add_argument("--estimates", help="Local reviewed JSON with per-service daily costs and first spend stage")
    options = parser.parse_args(arguments)
    try:
        dates = interval(options.start, options.end, datetime.now(timezone.utc).date())
        reviewed = estimates(options.estimates) if options.estimates is not None else None
        verify_operator(options.environment, options.expected_account)
        # Preserve the original decimal amounts and exact threshold comparisons.
        with localcontext() as context:
            context.prec = 300
            days = collect(options.expected_account, options.start, options.end, dates)
            report, complete = summarize(days, dates, reviewed)
        print(json.dumps(report, indent=2, sort_keys=True, default=str))
    except (Refused, DecimalException) as error:
        message = str(error) if isinstance(error, Refused) else "Invalid cost arithmetic."
        print(f"Cost report refused: {message}", file=sys.stderr)
        return 1
    return 0 if complete else 1


if __name__ == "__main__":
    sys.exit(main())
