# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

from contextlib import redirect_stderr, redirect_stdout
from datetime import date, timedelta
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import report_aws_cost as cost  # noqa: E402


ACCOUNT = "111122223333"
ROLE = f"arn:aws:sts::{ACCOUNT}:assumed-role/trove-fixture-deployer/private-session"
START = "2020-01-01"
END = "2020-01-08"
DATES = cost.interval(START, END, date(2020, 1, 8))
OPERATOR = {
    "TROVE_ENVIRONMENT": "fixture",
    "AWS_REGION": "us-west-2",
    "AWS_DEFAULT_REGION": "us-west-2",
    "AWS_CONFIG_FILE": "/dev/null",
    "AWS_SHARED_CREDENTIALS_FILE": "/dev/null",
    "AWS_PAGER": "",
    "AWS_ACCESS_KEY_ID": "synthetic",
    "AWS_SECRET_ACCESS_KEY": "synthetic",
    "AWS_SESSION_TOKEN": "synthetic",
}


def metric(amount, unit="USD"):
    return {"UnblendedCost": {"Amount": amount, "Unit": unit}}


def row(day, values, estimated=False):
    return {
        "TimePeriod": {"Start": day, "End": (date.fromisoformat(day) + timedelta(days=1)).isoformat()},
        "Estimated": estimated,
        "Total": {},
        "Groups": [{"Keys": [name], "Metrics": metric(amount)} for name, amount in values.items()],
    }


def page(rows, token=None):
    response = {"GroupDefinitions": [{"Type": "DIMENSION", "Key": "SERVICE"}], "ResultsByTime": rows}
    if token is not None:
        response["NextPageToken"] = token
    return response


def response(payload):
    return subprocess.CompletedProcess([], 0, json.dumps(payload).encode(), b"")


class AwsCostReportTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, OPERATOR, clear=True))
        self.run = self.enterContext(patch("subprocess.run"))

    def invoke(self, pages, *, account=ACCOUNT, arn=ROLE, args=(), start=START, end=END):
        self.run.reset_mock()
        self.run.side_effect = [
            response({"Account": account, "Arn": arn, "UserId": "private-session"}),
            *(item if isinstance(item, BaseException) or isinstance(item, subprocess.CompletedProcess)
              else response(item) for item in pages),
        ]
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            status = cost.main(["--environment", "fixture", "--expected-account", ACCOUNT,
                                "--start", start, "--end", end, *args])
        self.assertNotIn(ACCOUNT, stdout.getvalue() + stderr.getvalue())
        self.assertNotIn("private-session", stdout.getvalue() + stderr.getvalue())
        return status, json.loads(stdout.getvalue()) if stdout.getvalue() else None, stderr.getvalue()

    def test_week_paginated_with_stop_budget_filter(self):
        first = [row(day, {"Compute": "2.40"}, day == DATES[-1]) for day in DATES]
        second = [row(day, {"Storage": "0.60"}, day == DATES[-1]) for day in DATES]
        status, result, error = self.invoke([page(first, "opaque"), page(second)])
        self.assertEqual((status, error), (0, ""))
        self.assertEqual(result["scope"], "account-wide")
        self.assertEqual(result["excluded_record_types"], ["Credit", "Refund"])
        self.assertNotIn("comparison", result)
        self.assertTrue(result["at_least_seven_complete_utc_days"])
        self.assertEqual(result["estimated_dates"], [DATES[-1]])
        self.assertEqual(result["daily"][DATES[-1]], {
            "estimated": True, "observed_usd": "3.00",
            "services_usd": {"Compute": "2.40", "Storage": "0.60"},
        })
        self.assertEqual(result["observed_usd_by_service"], {
            "Compute": "16.80", "Storage": "4.20",
        })
        self.assertEqual(result["observed_usd"], "21.00")
        self.assertEqual(result["projected_monthly_usd_730_hours"], "91.250000")
        calls = [call.args[0] for call in self.run.call_args_list]
        self.assertEqual(calls[0], ["aws", "sts", "get-caller-identity", "--region", "us-west-2", "--output", "json"])
        self.assertEqual(calls[1][:3], ["aws", "ce", "get-cost-and-usage"])
        for option, value in [
            ("--time-period", f"Start={START},End={END}"),
            ("--granularity", "DAILY"), ("--metrics", "UnblendedCost"),
            ("--group-by", "Type=DIMENSION,Key=SERVICE"),
            ("--region", "us-east-1"),
        ]:
            self.assertEqual(calls[1][calls[1].index(option) + 1], value)
        self.assertIn("--no-paginate", calls[1])
        self.assertEqual(json.loads(calls[1][calls[1].index("--filter") + 1]), {"And": [
            {"Dimensions": {"Key": "LINKED_ACCOUNT", "Values": [ACCOUNT]}},
            {"Not": {"Dimensions": {"Key": "RECORD_TYPE", "Values": ["Credit", "Refund"],
                                   "MatchOptions": ["EQUALS"]}}},
        ]})
        self.assertEqual(calls[2], calls[1] + ["--next-page-token", "opaque"])

    def test_missing_and_empty_daily_evidence(self):
        status, result, _ = self.invoke([page([row(DATES[0], {"Compute": "1"}), row(DATES[1], {})])])
        self.assertEqual(status, 1)
        self.assertEqual(result["missing_dates"], DATES[2:])
        self.assertEqual(result["empty_group_dates"], [DATES[1]])
        self.assertIsNone(result["daily"][DATES[1]]["observed_usd"])
        self.assertIsNone(result["projected_monthly_usd_730_hours"])
        self.assertFalse(result["complete_daily_evidence"])
        self.assertFalse(result["at_least_seven_complete_utc_days"])

    def test_explicit_zero_and_short_interval(self):
        zero = row(DATES[0], {})
        zero["Total"] = metric("0E-10")
        status, result, _ = self.invoke([page([zero])], end=DATES[1])
        self.assertEqual(status, 0)
        self.assertTrue(result["complete_daily_evidence"])
        self.assertFalse(result["at_least_seven_complete_utc_days"])
        self.assertEqual(result["projected_monthly_usd_730_hours"], "0.000000")

    def test_duplicate_and_conflicting_evidence_refused(self):
        first = row(DATES[0], {"Compute": "1"})
        cases = [
            ([page([first, first])], "Duplicate daily cost period"),
            ([page([first], "next"), page([first])], "Duplicate daily service"),
            ([page([first], "next"), page([row(DATES[0], {"Storage": "2"}, True)])], "Conflicting"),
            ([page([first], "next"), page([], "next")], "continuation token"),
            ([page([first], "next"), page([dict(row(DATES[0], {"Storage": "2"}), Total=metric("9"))])],
             "differs from grouped"),
        ]
        for pages, expected in cases:
            with self.subTest(expected=expected):
                status, result, error = self.invoke(pages)
                self.assertEqual(status, 1)
                self.assertIsNone(result)
                self.assertIn(expected, error)

    def test_invalid_evidence_refused(self):
        first = row(DATES[0], {"Compute": "1"})
        cases = [
            {"ResultsByTime": "invalid"},
            {"GroupDefinitions": [{"Type": "TAG", "Key": "Project"}], "ResultsByTime": []},
            page([row(END, {"Compute": "1"})]),
            page([dict(first, Estimated="false")]),
            page([dict(first, TimePeriod={"Start": START, "End": END})]),
            page([dict(first, Groups=[{"Keys": ["Compute", "Storage"], "Metrics": metric("1")}])]),
            page([dict(first, Groups=[{"Keys": ["Compute"], "Metrics": metric("1", "EUR")}])]),
            page([row(START, {"Compute": "NaN"})]),
            page([row(START, {"Compute": "Infinity"})]),
            page([row(START, {"Compute": 10})]),
            subprocess.CompletedProcess([], 0, b'{"ResultsByTime": [], "ResultsByTime": []}', b""),
        ]
        for evidence in cases:
            with self.subTest(evidence=evidence):
                status, result, error = self.invoke([evidence])
                self.assertEqual(status, 1)
                self.assertIsNone(result)
                self.assertIn("Cost report refused", error)

    def test_service_group_definition_required_on_every_page(self):
        first = page([row(START, {"Compute": "1"})], "next")
        for group in (None, [], [{"Type": "DIMENSION", "Key": "REGION"}]):
            invalid = page([row(DATES[1], {"Compute": "1"})])
            if group is None:
                del invalid["GroupDefinitions"]
            else:
                invalid["GroupDefinitions"] = group
            for pages in ([invalid], [first, invalid]):
                with self.subTest(group=group, page_count=len(pages)):
                    status, result, error = self.invoke(pages)
                    self.assertEqual(status, 1)
                    self.assertIsNone(result)
                    self.assertIn("Invalid Cost Explorer response", error)

    def test_invalid_dates_refused_before_sts(self):
        for start, end in [(END, START), (START, START), ("20200101", END), (START, "9999-01-01")]:
            with self.subTest(start=start, end=end):
                status, _, _ = self.invoke([], start=start, end=end)
                self.assertEqual(status, 1)
                self.run.assert_not_called()
        self.assertEqual(cost.interval("2020-02-28", "2020-03-01", date(2020, 3, 1)),
                         ["2020-02-28", "2020-02-29"])

    def test_wrong_identity_or_operator_refused_before_cost_explorer(self):
        for account, arn in [
            ("222233334444", ROLE),
            (ACCOUNT, ROLE.replace("fixture-deployer", "fixture-github-deploy")),
            (ACCOUNT, ROLE.replace("fixture-deployer", "other-deployer")),
            (ACCOUNT, ROLE.replace("assumed-role", "role")),
        ]:
            with self.subTest(arn=arn, account=account):
                status, _, error = self.invoke([], account=account, arn=arn)
                self.assertEqual(status, 1)
                self.assertEqual(self.run.call_count, 1)
                self.assertIn("provisioning", error)
        for alternate in [{"TROVE_ENVIRONMENT": "other"}, {"AWS_PROFILE": "other"},
                          {"AWS_CONFIG_FILE": "other"}, {"AWS_ENDPOINT_URL_CE": "other"}]:
            with patch.dict(os.environ, alternate):
                status, _, _ = self.invoke([])
                self.assertEqual(status, 1)
                self.run.assert_not_called()

    def test_missing_or_empty_operator_credentials_refused_before_sts(self):
        for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"):
            for empty in (True, False):
                with self.subTest(name=name, empty=empty), patch.dict(os.environ):
                    if empty:
                        os.environ[name] = ""
                    else:
                        del os.environ[name]
                    status, result, error = self.invoke([])
                    self.assertEqual(status, 1)
                    self.assertIsNone(result)
                    self.assertIn("isolated provisioning operator", error)
                    self.run.assert_not_called()

    def test_raw_cli_failures_are_suppressed(self):
        failure = subprocess.CalledProcessError(1, ["aws", ROLE], stderr=b"private CLI output")
        status, _, error = self.invoke([failure])
        self.assertEqual(status, 1)
        self.assertEqual(error, "Cost report refused: Cost Explorer read failed or returned invalid JSON.\n")
        self.run.side_effect = None
        self.run.return_value = subprocess.CompletedProcess([], 2, b"", b"private CLI output")
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            status = cost.main(["--environment", "fixture", "--expected-account", ACCOUNT,
                                "--start", START, "--end", END])
        self.assertEqual(status, 1)
        self.assertEqual(stderr.getvalue(), "Cost report refused: Could not verify the expected provisioning identity.\n")

    def test_reviewed_comparison_and_threshold(self):
        observed = {"EqualHigh": "5", "EqualLow": "3", "High": "5.01", "Low": "2.99",
                    "Unexpected": "0", "Zero": "0", "ZeroWithCharge": "0.01"}
        expected = {name: "4" for name in ("EqualHigh", "EqualLow", "High", "Low", "Missing")}
        expected.update({"Zero": "0", "ZeroWithCharge": "0"})
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "reviewed.json"
            path.write_text(json.dumps({"first_stage_monthly_usd": "400", "daily_usd_by_service": expected}))
            status, result, _ = self.invoke(
                [page([row(day, observed) for day in DATES])], args=["--estimates", str(path)])
            self.assertEqual(status, 0)
            comparison = result["comparison"]
            self.assertFalse(comparison["projected_below_first_stage"])
            services = comparison["services"]
            for name in ("EqualHigh", "EqualLow", "Zero"):
                self.assertFalse(services[name]["requires_explanation"])
            for name in ("High", "Low", "Unexpected", "Missing", "ZeroWithCharge"):
                self.assertTrue(services[name]["requires_explanation"])
            self.assertEqual(services["EqualLow"]["signed_variance_percent"], "-25.000000")
            self.assertFalse(services["Missing"]["service_observed"])
            self.assertIsNone(services["Unexpected"]["expected_daily_usd"])
            # Missing data must not turn into an apparently favorable comparison.
            _, partial, _ = self.invoke([page([row(START, observed)])], args=["--estimates", str(path)])
            self.assertIsNone(partial["comparison"]["projected_below_first_stage"])
            self.assertIsNone(partial["comparison"]["services"])

    def test_first_stage_comparison_is_strict(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "reviewed.json"
            for limit, below in (("730", False), ("730.01", True)):
                path.write_text(json.dumps({"first_stage_monthly_usd": limit,
                                            "daily_usd_by_service": {"Compute": "24"}}))
                status, result, _ = self.invoke(
                    [page([row(day, {"Compute": "24"}) for day in DATES])], args=["--estimates", str(path)])
                self.assertEqual(status, 0)
                self.assertEqual(result["projected_monthly_usd_730_hours"], "730.000000")
                self.assertIs(result["comparison"]["projected_below_first_stage"], below)

    def test_provided_empty_estimates_path_refused_before_sts(self):
        for args in (["--estimates", ""], ["--estimates="]):
            with self.subTest(args=args):
                status, result, error = self.invoke([], args=args)
                self.assertEqual(status, 1)
                self.assertIsNone(result)
                self.assertIn("nonempty reviewed estimates path", error)
                self.run.assert_not_called()

    def test_invalid_estimates_before_sts(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "reviewed.json"
            for raw in ['{}', '{"first_stage_monthly_usd":"0","daily_usd_by_service":{"Compute":"1"}}',
                        '{"first_stage_monthly_usd":"400","daily_usd_by_service":{"Compute":"-1"}}',
                        '{"first_stage_monthly_usd":"400","daily_usd_by_service":{"Compute":"1","Compute":"2"}}']:
                with self.subTest(raw=raw):
                    path.write_text(raw)
                    status, _, _ = self.invoke([], args=["--estimates", str(path)])
                    self.assertEqual(status, 1)
                    self.run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
