# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Offline tests of the AWS account setup. Nothing here contacts AWS or the Keychain.

  - the spend limit function against stubbed AWS clients;
  - the template with the function source inserted, statement by statement;
  - the credentials file format through openssl with a throwaway key;
  - the scripts with stand-ins for `security` and `aws` in a temporary
    directory, including the key transfer with a throwaway transfer key.
"""

import fnmatch
import importlib.util
import itertools
import io
import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tempfile
import time
import types
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
from unittest.mock import patch

import yaml

HERE = pathlib.Path(__file__).resolve().parents[2] / "aws" / "account"


class World:
    """A small account. Only the calls the function may make exist here, so any
    other call, such as deleting a cluster or a volume, fails the test."""

    def __init__(self):
        self.calls = []
        self.broken = set()
        self.busy_updates = 0  # the node group refuses this many changes first
        self.attached = set()
        self.reports = []
        self.concurrency = {"trove-dev-deploy": None}  # the functions that exist
        self.node_groups = {("main", "workers"): {"minSize": 1, "desiredSize": 2, "maxSize": 3}}
        self.groups = [
            {"AutoScalingGroupName": "eks-workers-1f2e", "MinSize": 1, "DesiredCapacity": 2},
            {"AutoScalingGroupName": "builders", "MinSize": 1, "DesiredCapacity": 1},
        ]
        self.instances = {
            "i-node": {"State": "running", "Tags": [{"Key": "aws:autoscaling:groupName", "Value": "eks-workers-1f2e"}]},
            "i-one": {"State": "running", "Tags": []},
            "i-two": {"State": "running"},
            # The Session Manager instance is an ordinary instance with an instance profile.
            "i-session": {"State": "running", "IamInstanceProfile": {"Arn": "arn:profile/trove-dev-session"},
                          "Tags": [{"Key": "Name", "Value": "trove-dev-session"}]},
        }
        self.gateways = {"nat-1": "available"}
        self.balancers = {"arn:nlb": "trove"}
        self.classic = ["legacy"]
        self.endpoints = {"vpce-s3": "available", "vpce-sts": "available"}
        self.addresses = [
            {"AllocationId": "eipalloc-free"},
            {"AllocationId": "eipalloc-instance", "AssociationId": "a-1", "InstanceId": "i-one"},
        ]

    def client(self, service):
        return Client(self, service)

    def changes(self):
        return [call for call in self.calls if not call.startswith(("describe", "list"))]


class Client:
    def __init__(self, world, service):
        self.world, self.service = world, service

    def __getattr__(self, name):
        method = getattr(self, f"_{self.service}_{name}")  # AttributeError for anything unexpected

        def recorded(**arguments):
            identifier = next((v[0] if isinstance(v, list) else v for k, v in arguments.items()
                               if k not in ("Filters", "Filter", "scalingConfig", "MinSize", "DesiredCapacity")), "")
            self.world.calls.append(f"{name} {identifier}".strip())
            if name in self.world.broken or identifier in self.world.broken:
                raise RuntimeError(f"{name} refused")
            return method(**arguments)
        return recorded

    def get_paginator(self, name):
        return types.SimpleNamespace(paginate=lambda **arguments: [getattr(self, name)(**arguments)])

    def _iam_attach_role_policy(self, RoleName, PolicyArn):
        self.world.attached.add((RoleName, PolicyArn))

    def _lambda_put_function_concurrency(self, FunctionName, ReservedConcurrentExecutions):
        if FunctionName not in self.world.concurrency:
            error = RuntimeError("Function not found")
            error.response = {"Error": {"Code": "ResourceNotFoundException"}}
            raise error
        self.world.concurrency[FunctionName] = ReservedConcurrentExecutions

    def _sns_publish(self, TopicArn, Subject, Message):
        self.world.reports.append((TopicArn, Subject, Message))

    def _eks_list_clusters(self):
        return {"clusters": sorted({cluster for cluster, _ in self.world.node_groups})}

    def _eks_list_nodegroups(self, clusterName):
        return {"nodegroups": [name for cluster, name in self.world.node_groups if cluster == clusterName]}

    def _eks_describe_nodegroup(self, clusterName, nodegroupName):
        return {"nodegroup": {"scalingConfig": dict(self.world.node_groups[(clusterName, nodegroupName)]),
                              "resources": {"autoScalingGroups": [{"name": "eks-workers-1f2e"}]}}}

    def _eks_update_nodegroup_config(self, clusterName, nodegroupName, scalingConfig):
        if self.world.busy_updates:
            self.world.busy_updates -= 1
            raise RuntimeError("ResourceInUseException: the node group has an update in progress")
        self.world.node_groups[(clusterName, nodegroupName)] = scalingConfig

    def _autoscaling_describe_auto_scaling_groups(self):
        return {"AutoScalingGroups": self.world.groups}

    def _autoscaling_update_auto_scaling_group(self, AutoScalingGroupName, MinSize, DesiredCapacity):
        group = next(g for g in self.world.groups if g["AutoScalingGroupName"] == AutoScalingGroupName)
        group.update(MinSize=MinSize, DesiredCapacity=DesiredCapacity)

    def _ec2_describe_instances(self, Filters):
        states = Filters[0]["Values"]
        return {"Reservations": [{"Instances": [dict(instance, InstanceId=identifier)]}
                                 for identifier, instance in self.world.instances.items()
                                 if instance["State"] in states]}

    def _ec2_stop_instances(self, InstanceIds):
        self.world.instances[InstanceIds[0]]["State"] = "stopped"

    def _ec2_describe_nat_gateways(self, Filter):
        return {"NatGateways": [{"NatGatewayId": identifier} for identifier, state in self.world.gateways.items()
                                if state in Filter[0]["Values"]]}

    def _ec2_delete_nat_gateway(self, NatGatewayId):
        self.world.gateways[NatGatewayId] = "deleted"

    def _ec2_describe_vpc_endpoints(self, Filters):
        return {"VpcEndpoints": [{"VpcEndpointId": identifier, "State": state}
                                 for identifier, state in self.world.endpoints.items()]}

    def _ec2_delete_vpc_endpoints(self, VpcEndpointIds):
        if "unsuccessful" in self.world.broken:
            return {"Unsuccessful": [{"Error": {"Message": "endpoint is in use"}}]}
        self.world.endpoints[VpcEndpointIds[0]] = "deleted"
        return {"Unsuccessful": []}

    def _ec2_describe_addresses(self):
        return {"Addresses": list(self.world.addresses)}

    def _ec2_release_address(self, AllocationId):
        self.world.addresses = [a for a in self.world.addresses if a["AllocationId"] != AllocationId]

    def _elbv2_describe_load_balancers(self):
        return {"LoadBalancers": [{"LoadBalancerArn": arn, "LoadBalancerName": name}
                                  for arn, name in self.world.balancers.items()]}

    def _elbv2_delete_load_balancer(self, LoadBalancerArn):
        del self.world.balancers[LoadBalancerArn]

    def _elb_describe_load_balancers(self):
        return {"LoadBalancerDescriptions": [{"LoadBalancerName": name} for name in self.world.classic]}

    def _elb_delete_load_balancer(self, LoadBalancerName):
        self.world.classic.remove(LoadBalancerName)


class Context:
    """Lambda's context with a clock that only advances when the function sleeps."""

    def __init__(self, seconds=900):
        self.seconds = seconds

    def get_remaining_time_in_millis(self):
        return self.seconds * 1000


def load_spend_limit():
    """Loads the function with a stand-in for boto3 and the environment Lambda gives it."""
    specification = importlib.util.spec_from_file_location("spend_limit", HERE / "spend_limit.py")
    module = importlib.util.module_from_spec(specification)
    environment = dict(DEPLOYER_ROLE="trove-dev-deployer", STOP_POLICY_ARN="arn:stop", REPORT_TOPIC="arn:reports",
                       DEPLOY_FUNCTION="trove-dev-deploy", STAGE_1_TOPIC="arn:topic-1", STAGE_2_TOPIC="arn:topic-2")
    with patch.dict(sys.modules, {"boto3": types.SimpleNamespace(client=None)}), patch.dict(os.environ, environment):
        specification.loader.exec_module(module)
    module.ADDRESS_WAIT_SECONDS = 0
    return module


spend_limit = load_spend_limit()


class SpendLimitTest(unittest.TestCase):
    def setUp(self):
        self.world = World()
        self.context = Context()
        spend_limit.boto3.client = self.world.client
        clock = patch.object(spend_limit, "time", types.SimpleNamespace(sleep=self.sleep, monotonic=time.monotonic))
        clock.start()
        self.addCleanup(clock.stop)

    def sleep(self, seconds):
        self.context.seconds -= seconds

    def invoke(self, event):
        with redirect_stdout(io.StringIO()) as self.log:
            return spend_limit.handler(event, self.context)

    def assert_stage_1(self):
        world = self.world
        self.assertEqual(world.attached, {("trove-dev-deployer", "arn:stop")})
        self.assertEqual(world.concurrency, {"trove-dev-deploy": 0})
        self.assertEqual(world.node_groups[("main", "workers")], {"minSize": 0, "desiredSize": 0, "maxSize": 3})
        self.assertEqual((world.groups[1]["MinSize"], world.groups[1]["DesiredCapacity"]), (0, 0))
        # The group of the managed node group is left to EKS.
        self.assertNotIn("update_auto_scaling_group eks-workers-1f2e", world.calls)
        self.assertEqual({i: v["State"] for i, v in world.instances.items()},
                         {"i-node": "running", "i-one": "stopped", "i-two": "stopped", "i-session": "stopped"})

    def test_stage_1_from_notification(self):
        summary = self.invoke({"Records": [{"Sns": {"TopicArn": "arn:topic-1"}}]})
        self.assertEqual((summary["stage"], summary["failed"]), (1, []))
        self.assert_stage_1()
        world = self.world
        self.assertEqual((world.gateways, world.balancers, world.classic, len(world.addresses)),
                         ({"nat-1": "available"}, {"arn:nlb": "trove"}, ["legacy"], 2))
        self.assertEqual(set(world.endpoints.values()), {"available"})
        (topic, subject, message), = world.reports
        self.assertEqual(topic, "arn:reports")
        self.assertIn("stage 1 completed", subject)
        self.assertIn("Done: stop instance i-one", message)
        self.assertIn("Done: stop instance i-session", message)
        self.assertIn("Done: block invocations of function trove-dev-deploy", message)

    def test_deploy_function_that_does_not_exist_yet_is_no_failure(self):
        self.world.concurrency = {}
        summary = self.invoke({"stage": 1})
        self.assertEqual((summary["failed"], self.world.concurrency), ([], {}))
        message = self.world.reports[0][2]
        self.assertIn("Skipped: the function trove-dev-deploy is not present", message)
        self.assertNotIn("Done: block invocations", message)

    def test_deploy_function_that_cannot_be_blocked_is_reported(self):
        self.world.broken = {"put_function_concurrency"}
        with self.assertRaises(RuntimeError) as raised:
            self.invoke({"stage": 1})
        self.assertIn("block invocations of function trove-dev-deploy", str(raised.exception))
        self.assertIn("FAILED: block invocations", self.world.reports[0][2])

    def test_stage_2_from_notification(self):
        summary = self.invoke({"Records": [{"Sns": {"TopicArn": "arn:topic-2"}}]})
        self.assertEqual((summary["stage"], summary["failed"]), (2, []))
        self.assert_stage_1()
        world = self.world
        self.assertEqual((world.gateways, world.balancers, world.classic), ({"nat-1": "deleted"}, {}, []))
        self.assertEqual(set(world.endpoints.values()), {"deleted"})
        self.assertEqual([a["AllocationId"] for a in world.addresses], ["eipalloc-instance"])

    def test_second_run_changes_nothing(self):
        self.invoke({"stage": 2})
        self.world.calls.clear()
        summary = self.invoke({"stage": 2})
        self.assertEqual(self.world.changes(), ["attach_role_policy trove-dev-deployer", "put_function_concurrency trove-dev-deploy",
                          "publish arn:reports"])
        self.assertEqual(summary["failed"], [])

    def test_failure_on_one_resource_does_not_stop_the_rest(self):
        self.world.broken = {"i-one", "unsuccessful"}
        with self.assertRaises(RuntimeError) as raised:
            self.invoke({"stage": 2})
        self.assertIn("stop instance i-one", str(raised.exception))
        self.assertIn("delete VPC endpoint vpce-s3", str(raised.exception))
        self.assertIn("FAILED: delete VPC endpoint vpce-s3: endpoint is in use", self.log.getvalue())
        world = self.world
        self.assertEqual((world.instances["i-one"]["State"], world.instances["i-two"]["State"]), ("running", "stopped"))
        self.assertEqual((world.gateways, world.balancers), ({"nat-1": "deleted"}, {}))
        self.assertEqual(world.node_groups[("main", "workers")]["desiredSize"], 0)

    def test_failure_is_reported(self):
        self.world.broken = {"i-one"}
        with self.assertRaises(RuntimeError):
            self.invoke({"stage": 1})
        (_, subject, message), = self.world.reports
        self.assertIn("stage 1 incomplete", subject)
        self.assertIn("FAILED: stop instance i-one", message)
        self.assertIn("Done: stop instance i-two", message)

    def test_report_that_cannot_be_sent_fails_the_run(self):
        self.world.broken = {"publish"}
        with self.assertRaises(RuntimeError) as raised:
            self.invoke({"stage": 1})
        self.assertIn("send the report", str(raised.exception))
        self.assert_stage_1()

    def test_busy_node_group_is_tried_again_until_it_accepts(self):
        self.world.busy_updates = 3
        summary = self.invoke({"stage": 1})
        self.assertEqual(summary["failed"], [])
        self.assertEqual(self.world.calls.count("update_nodegroup_config main"), 4)
        self.assertEqual(self.context.seconds, 900 - 3 * spend_limit.RETRY_SECONDS)
        self.assert_stage_1()
        self.assertIn("stage 1 completed", self.world.reports[0][1])

    def test_node_group_that_stays_busy_is_reported_before_the_timeout(self):
        self.world.busy_updates = 1000
        with self.assertRaises(RuntimeError) as raised:
            self.invoke({"stage": 1})
        self.assertIn("scale node group main/workers to zero", str(raised.exception))
        self.assertGreaterEqual(self.context.seconds, spend_limit.RESERVE_SECONDS)
        self.assertLess(self.context.seconds, spend_limit.RESERVE_SECONDS + 2 * spend_limit.RETRY_SECONDS)
        self.assertEqual(self.world.instances["i-one"]["State"], "stopped")
        (_, subject, message), = self.world.reports
        self.assertIn("incomplete", subject)
        self.assertEqual(message.count("FAILED: scale node group main/workers to zero"), 1)

    def test_failed_listing_does_not_skip_other_steps(self):
        self.world.broken = {"list_clusters"}
        with self.assertRaises(RuntimeError) as raised:
            self.invoke({"stage": 1})
        self.assertIn("scale_node_groups", str(raised.exception))
        self.assertEqual(self.world.instances["i-one"]["State"], "stopped")

    def test_dry_run_changes_nothing(self):
        summary = self.invoke({"stage": 2, "dry_run": True})
        self.assertEqual((self.world.changes(), summary["done"], self.world.reports), ([], [], []))
        self.assertIn("Would delete NAT gateway nat-1.", self.log.getvalue())

    def test_other_events_are_ignored(self):
        self.assertIsNone(self.invoke({"Records": [{"Sns": {"TopicArn": "arn:other"}}]}))
        self.assertIsNone(self.invoke({}))
        self.assertEqual(self.world.calls, [])


ACCOUNT, REGION = "111122223333", "us-west-2"
IAM = f"arn:aws:iam::{ACCOUNT}:"
REGIONAL = f"{REGION}:{ACCOUNT}:"


VALUE = r"(?:'[^'\n,\[\]{}]*'|[\w.$/*?-](?:[^\s,\[\]{}#:]|:(?! |$))*)"
VALUES = re.compile(r"^( *)([\w.:'-]+):\n((?:\1  - " + VALUE + r"\n)+)(?!\1  - )", re.M)


MARKER = "          # SPEND_LIMIT_SOURCE\n"


def function_body():
    source = (HERE / "spend_limit.py").read_text()
    return "".join(("          " + line).rstrip() + "\n" for line in source.splitlines())


def merged_template():
    """The template as setup-account.sh sends it."""
    def sent(part):
        kept, block = [], None
        for line in part.splitlines(True):
            indent = len(line) - len(line.lstrip(" "))
            if block is not None and (not line.strip() or indent > block):
                kept.append((True, line))
                continue
            block = None
            if line.strip() and not line.lstrip().startswith("#"):
                kept.append((False, line))
                if re.search(r"(?:^|: |- )[|>][0-9]?[-+]?$", line.strip()):
                    block = indent
        return "".join("".join(line for _, line in group) if scalar else VALUES.sub(
            lambda match: "%s%s: [%s]\n" % (match.group(1), match.group(2), ", ".join(
                line.split("- ", 1)[1] for line in match.group(3).splitlines())), "".join(line for _, line in group))
            for scalar, group in itertools.groupby(kept, key=lambda entry: entry[0]))

    return function_body().join(sent(part) for part in (HERE / "account-setup.yaml").read_text().split(MARKER))


def parse(text):
    """Loads a template with its tags kept as {"!Tag": value}."""

    class Loader(yaml.SafeLoader):
        pass

    def tag(loader, suffix, node):
        construct = {yaml.ScalarNode: loader.construct_scalar, yaml.SequenceNode: loader.construct_sequence}
        value = construct.get(type(node), loader.construct_mapping)(node, **({} if isinstance(node, yaml.ScalarNode) else {"deep": True}))
        return {"!" + suffix: value}

    Loader.add_multi_constructor("!", tag)
    return yaml.load(text, Loader=Loader)


def render(parameters):
    """Loads the merged template and resolves its functions for the given parameters."""

    class Loader(yaml.SafeLoader):
        pass

    def tag(loader, suffix, node):
        construct = {yaml.ScalarNode: loader.construct_scalar, yaml.SequenceNode: loader.construct_sequence}
        value = construct.get(type(node), loader.construct_mapping)(node, **({} if isinstance(node, yaml.ScalarNode) else {"deep": True}))
        return {suffix if suffix in ("Ref", "Condition") else "Fn::" + suffix: value}

    Loader.add_multi_constructor("!", tag)
    document = yaml.load(merged_template(), Loader=Loader)
    values = {name: parameter.get("Default") for name, parameter in document["Parameters"].items()}
    values.update(parameters, **{"AWS::AccountId": ACCOUNT, "AWS::Region": REGION})
    missing = object()
    conditions = {}

    def reference(name):
        if name in values:
            return values[name]
        resource = document["Resources"][name]
        kind = resource["Type"]
        if kind in ("AWS::IAM::ManagedPolicy", "AWS::IAM::OIDCProvider", "AWS::SNS::Topic"):
            return attribute(name)
        properties = resolve(resource["Properties"])
        return next((properties[key] for key in ("RoleName", "UserName", "FunctionName", "BucketName") if key in properties), name + "-id")

    def attribute(name):
        resource = document["Resources"][name]
        properties = resolve(resource["Properties"])
        return {
            "AWS::IAM::Role": lambda: f"{IAM}role/{properties['RoleName']}",
            "AWS::IAM::User": lambda: f"{IAM}user/{properties['UserName']}",
            "AWS::IAM::ManagedPolicy": lambda: f"{IAM}policy/{properties['ManagedPolicyName']}",
            "AWS::IAM::OIDCProvider": lambda: f"{IAM}oidc-provider/{properties['Url'][8:]}",
            "AWS::SNS::Topic": lambda: f"arn:aws:sns:{REGIONAL}{properties['TopicName']}",
            "AWS::Lambda::Function": lambda: f"arn:aws:lambda:{REGIONAL}function:{properties['FunctionName']}",
            "AWS::Logs::LogGroup": lambda: f"arn:aws:logs:{REGIONAL}log-group:{properties['LogGroupName']}:*",
        }[resource["Type"]]()

    def condition(name):
        if name not in conditions:
            conditions[name] = resolve(document["Conditions"][name])
        return conditions[name]

    def substitute(text, extra=None):
        return re.sub(r"\$\{([^}]+)\}", lambda m: str((extra or {}).get(m.group(1), missing) if m.group(1) in (extra or {})
                                                     else reference(m.group(1))), text)

    def resolve(node):
        if isinstance(node, list):
            return [item for item in map(resolve, node) if item is not missing]
        if not isinstance(node, dict):
            return node
        if len(node) == 1:
            (key, value), = node.items()
            if key == "Ref":
                return missing if value == "AWS::NoValue" else reference(value)
            if key == "Condition" and isinstance(value, str):
                return condition(value)
            if key == "Fn::Sub":
                return substitute(value) if isinstance(value, str) else substitute(value[0], resolve(value[1]))
            if key == "Fn::GetAtt":
                return attribute(value.split(".")[0])
            if key == "Fn::If":
                return resolve(value[1] if condition(value[0]) else value[2])
            if key == "Fn::Equals":
                return resolve(value[0]) == resolve(value[1])
            if key == "Fn::Not":
                return not resolve(value[0])
            if key == "Fn::And":
                return all(resolve(value))
            if key == "Fn::Join":
                return value[0].join(resolve(value[1]))
        return {key: item for key, item in ((key, resolve(item)) for key, item in node.items()) if item is not missing}

    return {name: dict(resource, Properties=resolve(resource["Properties"]))
            for name, resource in document["Resources"].items()
            if "Condition" not in resource or condition(resource["Condition"])}


def listed(value):
    return value if isinstance(value, list) else [value]


def permits(patterns, action):
    return any(fnmatch.fnmatchcase(action.lower(), pattern.lower()) for pattern in listed(patterns))


class TemplateTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.parameters = {"Environment": "staging", "Budget": 500, "DailyAlert": 25, "AlertEmail": "a@example.org",
                          "DnsZone": "trove.example.org"}
        cls.resources = render(cls.parameters)
        cls.prefix = "trove-staging-"

    def statements(self, name):
        return self.resources[name]["Properties"]["PolicyDocument"]["Statement"]

    def statement(self, name, sid):
        return next(s for s in self.statements(name) if s.get("Sid") == sid)

    def test_template_with_function_fits_a_direct_deployment(self):
        # CloudFormation accepts 51,200 bytes without an S3 bucket; keep 2 KiB of that free.
        self.assertLess(len(merged_template().encode()), 51200 - 2048)
        # What is sent is the file with the function source in place, only shorter.
        complete = (HERE / "account-setup.yaml").read_text().replace(MARKER, function_body())
        self.assertLess(len(merged_template()), len(complete))
        self.assertEqual(parse(merged_template()), parse(complete))
        self.assertEqual((HERE / "account-setup.yaml").read_text().count("          # SPEND_LIMIT_SOURCE\n"), 1)
        source = self.resources["SpendLimit"]["Properties"]["Code"]["ZipFile"]
        compile(source, "index.py", "exec")
        self.assertIn("def handler(event, context):", source)

    def test_managed_policies_fit_the_size_limit(self):
        for name, resource in self.resources.items():
            if resource["Type"] == "AWS::IAM::ManagedPolicy":
                size = len(json.dumps(resource["Properties"]["PolicyDocument"], separators=(",", ":")))
                self.assertLess(size, 6144, name)

    def test_every_name_derives_from_the_environment(self):
        self.assertNotIn("trove-dev", merged_template())
        named = 0
        for name, resource in self.resources.items():
            for key, value in resource["Properties"].items():
                if key.endswith("Name") and key not in ("FunctionName", "Name") or key == "FunctionName" and name == "SpendLimit":
                    self.assertTrue(value.removeprefix("/aws/lambda/").startswith(self.prefix), (name, key, value))
                    named += 1
        self.assertGreaterEqual(named, 13)
        dev = render(dict(self.parameters, Environment="dev"))
        self.assertEqual(dev["Deployer"]["Properties"]["RoleName"], "trove-dev-deployer")

    def test_deployer_is_assumable_by_the_operator_only_and_carries_the_boundary(self):
        role = self.resources["Deployer"]["Properties"]
        statement, = role["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(statement["Principal"], {"AWS": f"{IAM}user/trove-staging-operator"})
        self.assertNotIn("Condition", statement)
        self.assertEqual(role["ManagedPolicyArns"], [f"{IAM}policy/trove-staging-boundary", f"{IAM}policy/trove-staging-deployer"])
        self.assertEqual(role["MaxSessionDuration"], 3600)
        operator, others = self.resources["Operator"]["Properties"]["Policies"][0]["PolicyDocument"]["Statement"]
        deployer = f"{IAM}role/trove-staging-deployer"
        self.assertEqual((operator["Effect"], operator["Action"], operator["Resource"]), ("Allow", "sts:AssumeRole", deployer))
        self.assertEqual(others, {"Effect": "Deny", "NotResource": deployer,
                                  "Action": ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]})
        restricted = render(dict(self.parameters, SourceCidr="203.0.113.0/24"))["Deployer"]["Properties"]
        self.assertEqual(restricted["AssumeRolePolicyDocument"]["Statement"][0]["Condition"],
                         {"IpAddress": {"aws:SourceIp": "203.0.113.0/24"}})

    def test_boundary_makes_everything_the_stack_created_read_only(self):
        deny = self.statement("Boundary", "SetupIsReadOnly")
        self.assertEqual(deny["Effect"], "Deny")
        for pattern in deny["NotAction"]:
            self.assertRegex(pattern, r"^(iam:(Get|List)\*|logs:(Describe\*|Get\*|FilterLogEvents))$")
        protected = deny["Resource"]
        # Roles may only publish to the report topic.
        report = self.statement("Boundary", "ReportTopicPublishOnly")
        report_topic = f"arn:aws:sns:{REGIONAL}trove-staging-spend-reports"
        self.assertEqual((report["Effect"], report["NotAction"], report["Resource"]), ("Deny", "sns:Publish", report_topic))

        def covered(arn):
            return arn == report_topic or any(fnmatch.fnmatchcase(arn, pattern) for pattern in protected)

        kinds = {"AWS::IAM::Role": "RoleName", "AWS::IAM::User": "UserName", "AWS::IAM::ManagedPolicy": "ManagedPolicyName"}
        for name, resource in self.resources.items():
            properties = resource["Properties"]
            if resource["Type"] in kinds:
                kind = resource["Type"].rsplit("::", 1)[1].lower().replace("managedpolicy", "policy")
                self.assertTrue(covered(f"{IAM}{kind}/{properties[kinds[resource['Type']]]}"), name)
            elif resource["Type"] == "AWS::SNS::Topic":
                self.assertTrue(covered(f"arn:aws:sns:{REGIONAL}{properties['TopicName']}"), name)
            elif resource["Type"] == "AWS::Lambda::Function":
                self.assertTrue(covered(f"arn:aws:lambda:{REGIONAL}function:{properties['FunctionName']}"), name)
            elif resource["Type"] == "AWS::Logs::LogGroup":
                self.assertTrue(covered(f"arn:aws:logs:{REGIONAL}log-group:{properties['LogGroupName']}:*"), name)
        self.assertFalse(any(fnmatch.fnmatchcase(report_topic, pattern) for pattern in protected))
        self.assertTrue(covered(f"{IAM}oidc-provider/token.actions.githubusercontent.com"))
        self.assertTrue(covered(f"arn:aws:cloudformation:{REGIONAL}stack/trove-staging-account-setup/abc"))
        # Roles the deployer creates are not caught by the deny.
        self.assertFalse(covered(f"{IAM}role/trove-staging-eks-cluster"))
        self.assertFalse(covered(f"arn:aws:lambda:{REGIONAL}function:trove-staging-deploy"))

    def test_boundary_allows_no_iam_changes_no_lambda_and_no_role_assumption(self):
        allowed = [s for s in self.statements("Boundary") if s["Effect"] == "Allow"]
        for action in ("iam:CreateRole", "iam:PassRole", "iam:AttachRolePolicy", "iam:CreatePolicyVersion",
                       "sts:AssumeRole", "lambda:InvokeFunction", "lambda:GetFunction", "lambda:UpdateFunctionCode",
                       "sns:Publish", "cloudformation:UpdateStack", "budgets:ModifyBudget",
                       "route53:DeleteHostedZone", "route53:CreateHostedZone"):
            self.assertFalse(any(permits(s["Action"], action) for s in allowed if s.get("Sid") != "PublishReports"), action)
        # The only message that roles may send goes to the report topic, whose subscriber is the alert address.
        self.assertEqual(self.statement("Boundary", "PublishReports"), {
            "Sid": "PublishReports", "Effect": "Allow", "Action": "sns:Publish",
            "Resource": f"arn:aws:sns:{REGIONAL}trove-staging-spend-reports"})
        self.assertEqual(self.resources["ReportTopic"]["Properties"]["TopicName"], "trove-staging-spend-reports")
        linked = self.statement("Boundary", "ServiceLinkedRoles")
        self.assertEqual(linked["Action"], "iam:CreateServiceLinkedRole")
        self.assertEqual(sorted(linked["Condition"]["StringEquals"]["iam:AWSServiceName"]),
                         ["autoscaling.amazonaws.com", "eks-nodegroup.amazonaws.com", "eks.amazonaws.com",
                          "elasticloadbalancing.amazonaws.com"])
        for action in ("eks-auth:AssumeRoleForPodIdentity", "ssm:UpdateInstanceInformation",
                       "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
                       "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel"):
            self.assertTrue(any(permits(s["Action"], action) for s in allowed), action)
        for action in ("ssm:StartSession", "ssm:SendCommand", "ssm:CreateDocument", "iam:CreateInstanceProfile"):
            self.assertFalse(any(permits(s["Action"], action) for s in allowed), action)
        assumption = self.statement("Boundary", "NoRoleAssumption")
        self.assertEqual((assumption["Effect"], assumption["Resource"]), ("Deny", "*"))
        self.assertTrue(permits(assumption["Action"], "sts:AssumeRole"))
        self.assertNotIn("Condition", assumption)

    def test_boundary_guardrails(self):
        region = self.statement("Boundary", "OneRegion")
        self.assertEqual((region["Effect"], region["Condition"]), ("Deny", {"StringNotEquals": {"aws:RequestedRegion": REGION}}))
        self.assertEqual(sorted(region["NotAction"]), ["budgets:*", "ce:*", "iam:*", "route53:*", "s3:GetBucketLocation",
                                                      "s3:ListAllMyBuckets", "sts:*"])
        users = self.statement("Boundary", "NoUsersCredentialsOrBoundaryRemoval")
        for action in ("iam:CreateUser", "iam:CreateAccessKey", "iam:CreateLoginProfile", "iam:AttachUserPolicy",
                       "iam:DeleteRolePermissionsBoundary"):
            self.assertTrue(users["Effect"] == "Deny" and permits(users["Action"], action), action)
        expensive = self.statement("Boundary", "NoExpensiveUnrelatedServices")
        for action in ("sagemaker:CreateEndpoint", "redshift:CreateCluster", "elasticmapreduce:RunJobFlow",
                       "bedrock:CreateProvisionedModelThroughput", "eks:CreateFargateProfile",
                       "s3:PutBucketObjectLockConfiguration", "s3:PutObjectRetention", "s3:PutObjectLegalHold",
                       "ec2:RequestSpotInstances", "ec2:RequestSpotFleet", "eks:CreateEksAnywhereSubscription",
                       "eks:UpdateEksAnywhereSubscription", "eks:CreateCapability"):
            self.assertTrue(expensive["Effect"] == "Deny" and permits(expensive["Action"], action), action)
        billing = self.statement("Boundary", "NoAccountOrBillingChanges")
        for action in ("organizations:LeaveOrganization", "account:CloseAccount", "budgets:ModifyBudget",
                       "servicequotas:RequestServiceQuotaIncrease", "s3:PutAccountPublicAccessBlock",
                       "ec2:DisableImageBlockPublicAccess", "ec2:DisableSnapshotBlockPublicAccess",
                       "ec2:DisableEbsEncryptionByDefault", "ec2:EnableSerialConsoleAccess"):
            self.assertTrue(billing["Effect"] == "Deny" and permits(billing["Action"], action), action)
        types_ = self.statement("Boundary", "NoAcceleratedMetalOrVeryLargeInstances")
        self.assertEqual((types_["Effect"], types_["Action"]), ("Deny", "ec2:RunInstances"))
        patterns = types_["Condition"]["StringLike"]["ec2:InstanceType"]
        for kind, denied in (("p4d.24xlarge", True), ("g5.xlarge", True), ("m7i.metal-24xl", True), ("c7i.12xlarge", True),
                             ("m7i.large", False), ("t3.medium", False), ("m7g.2xlarge", False), ("c7i.8xlarge", False)):
            self.assertEqual(any(fnmatch.fnmatchcase(kind, pattern) for pattern in patterns), denied, kind)
        clusters = ["eks:CreateCluster", "eks:UpdateClusterConfig"]
        support = self.statement("Boundary", "NoExtendedSupport")
        self.assertEqual((support["Effect"], support["Action"], support["Condition"]),
                         ("Deny", clusters, {"StringEqualsIgnoreCase": {"eks:supportType": "EXTENDED"}}))
        stated = self.statement("Boundary", "SupportTypeIsStated")
        self.assertEqual((stated["Effect"], stated["Action"], stated["Condition"]),
                         ("Deny", "eks:CreateCluster", {"Null": {"eks:supportType": "true"}}))
        tier = self.statement("Boundary", "NoProvisionedControlPlane")
        self.assertEqual((tier["Effect"], tier["Action"], tier["Condition"]),
                         ("Deny", clusters, {"Null": {"eks:controlPlaneScalingTier": "false"},
                                             "StringNotEqualsIgnoreCase": {"eks:controlPlaneScalingTier": "standard"}}))
        spot = self.statement("Boundary", "NoSpot")
        self.assertEqual((spot["Effect"], spot["Action"], spot["Resource"], spot["Condition"]),
                         ("Deny", "ec2:RunInstances", "arn:aws:ec2:*:*:instance/*",
                          {"StringEquals": {"ec2:InstanceMarketType": "spot"}}))
        auto = self.statement("Boundary", "NoAutoMode")
        self.assertEqual((auto["Effect"], auto["Condition"]), ("Deny", {"Bool": {"eks:computeConfigEnabled": "true"}}))

    def test_dns_is_limited_to_records_in_the_one_zone(self):
        records = self.statement("Boundary", "RecordsInOneZone")
        self.assertEqual(records["Resource"], "arn:aws:route53:::hostedzone/Zone-id")
        self.assertTrue(permits(records["Action"], "route53:ChangeResourceRecordSets"))
        only = self.statement("Boundary", "DnsRecordsOnly")
        self.assertEqual((only["Effect"], sorted(only["NotAction"])),
                         ("Deny", ["route53:ChangeResourceRecordSets", "route53:Get*", "route53:List*"]))
        zone = self.resources["Zone"]
        self.assertEqual((zone["DeletionPolicy"], zone["UpdateReplacePolicy"]), ("Retain", "Retain"))
        existing = render(dict(self.parameters, DnsZoneId="Z0EXISTING"))
        self.assertNotIn("Zone", existing)
        statement = next(s for s in existing["Boundary"]["Properties"]["PolicyDocument"]["Statement"]
                         if s.get("Sid") == "RecordsInOneZone")
        self.assertEqual(statement["Resource"], "arn:aws:route53:::hostedzone/Z0EXISTING")
        without = render(dict(self.parameters, DnsZone=""))
        self.assertNotIn("Zone", without)
        self.assertFalse(any(s.get("Sid") == "RecordsInOneZone"
                             for s in without["Boundary"]["Properties"]["PolicyDocument"]["Statement"]))

    def test_state_bucket_is_kept_encrypted_and_changed_by_administrators_only(self):
        name = f"trove-staging-tofu-state-{ACCOUNT}"
        bucket = self.resources["StateBucket"]
        self.assertEqual((bucket["DeletionPolicy"], bucket["UpdateReplacePolicy"]), ("Retain", "Retain"))
        properties = bucket["Properties"]
        self.assertEqual(properties["BucketName"], name)
        self.assertEqual(properties["VersioningConfiguration"], {"Status": "Enabled"})
        self.assertEqual(properties["BucketEncryption"]["ServerSideEncryptionConfiguration"],
                         [{"ServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}, "BucketKeyEnabled": False}])
        self.assertEqual(set(properties["PublicAccessBlockConfiguration"].values()), {True})
        self.assertEqual(len(properties["PublicAccessBlockConfiguration"]), 4)

        policy = self.resources["StateBucketPolicy"]["Properties"]
        self.assertEqual(policy["Bucket"], name)
        statements = {s["Sid"]: s for s in policy["PolicyDocument"]["Statement"]}
        transport = statements["SecureTransport"]
        self.assertEqual((transport["Effect"], transport["Principal"], transport["Action"]), ("Deny", "*", "s3:*"))
        self.assertEqual(transport["Resource"], [f"arn:aws:s3:::{name}", f"arn:aws:s3:::{name}/*"])
        self.assertEqual(transport["Condition"], {"Bool": {"aws:SecureTransport": "false"}})
        settings = statements["BucketSettingsByAdministrators"]
        self.assertEqual((settings["Effect"], settings["Principal"], settings["Resource"]), ("Deny", "*", f"arn:aws:s3:::{name}"))
        for action in ("s3:DeleteBucket", "s3:PutBucketPolicy", "s3:DeleteBucketPolicy", "s3:PutBucketVersioning",
                       "s3:PutBucketPublicAccessBlock", "s3:PutEncryptionConfiguration", "s3:PutLifecycleConfiguration",
                       "s3:PutBucketOwnershipControls", "s3:PutBucketAcl", "s3:PutReplicationConfiguration",
                       "s3:PutBucketLogging", "s3:PutBucketNotification", "s3:PutBucketCORS", "s3:PutBucketTagging",
                       "s3:PutInventoryConfiguration", "s3:PutAccelerateConfiguration", "s3:PutAnalyticsConfiguration",
                       "s3:PutMetricsConfiguration", "s3:PutIntelligentTieringConfiguration", "s3:PutBucketWebsite",
                       "s3:CreateBucketMetadataTableConfiguration", "s3:UpdateBucketMetadataJournalTableConfiguration"):
            self.assertTrue(permits(settings["Action"], action), action)
        self.assertEqual(settings["Action"], ["s3:Put*", "s3:Delete*", "s3:CreateBucketMetadata*", "s3:UpdateBucketMetadata*"])
        self.assertEqual(properties["LifecycleConfiguration"], {"Rules": [
            {"Status": "Enabled", "NoncurrentVersionExpiration": {"NoncurrentDays": 90}, "ExpiredObjectDeleteMarker": True}]})
        history = statements["StateHistoryByAdministrators"]
        self.assertEqual((history["Effect"], history["Principal"], history["Action"], history["Resource"]),
                         ("Deny", "*", "s3:DeleteObjectVersion", f"arn:aws:s3:::{name}/*"))
        self.assertEqual(history["Condition"], settings["Condition"])
        # The roles the provisioning role may create share the name pattern of its own role.
        principals = settings["Condition"]["ArnLike"]["aws:PrincipalArn"]
        self.assertEqual(principals, [f"{IAM}role/trove-staging-*", f"{IAM}user/trove-staging-operator"])
        created = self.statement("DeployerAccess", "RolesWithBoundary")["Resource"]
        self.assertTrue(fnmatch.fnmatchcase(created, principals[0]))
        for role in ("Deployer", "GitHubDeploy", "SpendLimitRole"):
            self.assertTrue(fnmatch.fnmatchcase(f"{IAM}role/{self.resources[role]['Properties']['RoleName']}", principals[0]))

        # The OpenTofu S3 backend with lock files keeps working during a spend stop.
        stop = self.statement("StopPolicy", "OnlyReadAndRemove")
        # The configuration deny names the bucket only, so object requests do not match it.
        self.assertEqual(settings["Resource"], f"arn:aws:s3:::{name}")
        for action in ("s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"):
            self.assertTrue(permits(self.statement("Boundary", "Services")["Action"], action), action)
            self.assertTrue(permits(stop["NotAction"], action), action)
            self.assertFalse(permits(history["Action"], action), action)
        self.assertFalse(permits(settings["Action"], "s3:ListBucket"))

        kept = render(dict(self.parameters, StateBucketExists="true"))
        self.assertNotIn("StateBucket", kept)
        self.assertEqual(kept["StateBucketPolicy"]["Properties"]["Bucket"], name)

    def test_deployer_manages_only_bounded_roles_and_the_one_function(self):
        boundary = f"{IAM}policy/trove-staging-boundary"
        roles = self.statement("DeployerAccess", "RolesWithBoundary")
        self.assertEqual(roles["Condition"], {"StringEquals": {"iam:PermissionsBoundary": boundary}})
        self.assertEqual(roles["Resource"], f"{IAM}role/trove-staging-*")
        for action in ("iam:CreateRole", "iam:AttachRolePolicy", "iam:PutRolePolicy", "iam:PutRolePermissionsBoundary"):
            holders = [s.get("Sid") for s in self.statements("DeployerAccess") if permits(s["Action"], action)]
            self.assertEqual(holders, ["RolesWithBoundary"], action)
        passing = [s for s in self.statements("DeployerAccess") if permits(s["Action"], "iam:PassRole")]
        self.assertEqual([s["Resource"] for s in passing], [f"{IAM}role/trove-staging-*"])
        function = f"arn:aws:lambda:{REGIONAL}function:trove-staging-deploy"
        for statement in self.statements("DeployerAccess"):
            self.assertEqual(statement["Effect"], "Allow")
            if any(action.startswith("lambda:") for action in listed(statement["Action"])):
                self.assertEqual(statement["Resource"], [function, function + ":*"])
            for action in ("lambda:AddPermission", "lambda:CreateFunctionUrlConfig", "sts:AssumeRole",
                           "lambda:PutFunctionConcurrency", "lambda:DeleteFunctionConcurrency",
                           "iam:CreateUser", "iam:CreateAccessKey"):
                self.assertFalse(permits(statement["Action"], action), action)
        profiles = self.statement("DeployerAccess", "InstanceProfiles")
        self.assertEqual(profiles["Resource"], f"{IAM}instance-profile/trove-staging-*")
        self.assertEqual(sorted(profiles["Action"]), sorted(
            "iam:" + name for name in ("CreateInstanceProfile", "DeleteInstanceProfile", "AddRoleToInstanceProfile",
                                       "RemoveRoleFromInstanceProfile", "TagInstanceProfile", "UntagInstanceProfile",
                                       "GetInstanceProfile")))
        sessions = self.statement("DeployerAccess", "PortForwardingSessions")
        self.assertEqual((sessions["Action"], sessions["Condition"]),
                         ("ssm:StartSession", {"BoolIfExists": {"ssm:SessionDocumentAccessCheck": "true"}}))
        self.assertEqual(sessions["Resource"], [
            f"arn:aws:ec2:{REGIONAL}instance/*",
            f"arn:aws:ssm:{REGION}::document/AWS-StartPortForwardingSession",
            f"arn:aws:ssm:{REGION}::document/AWS-StartPortForwardingSessionToRemoteHost"])
        own = self.statement("DeployerAccess", "OwnSessions")
        self.assertEqual((sorted(own["Action"]), own["Resource"], own["Condition"]),
                         (["ssm:ResumeSession", "ssm:TerminateSession"], f"arn:aws:ssm:{REGIONAL}session/*",
                          {"StringLike": {"ssm:resourceTag/aws:ssmmessages:session-id": "${aws:userid}"}}))
        self.assertEqual(sorted(self.statement("DeployerAccess", "ListSessions")["Action"]),
                         ["ssm:DescribeInstanceInformation", "ssm:DescribeSessions"])
        for statement in self.statements("DeployerAccess"):
            for action in ("ssm:SendCommand", "ssm:StartAutomationExecution", "ssm:CreateDocument", "ssm:PutParameter"):
                self.assertFalse(permits(statement["Action"], action), action)
        concurrency = self.statement("Boundary", "NoConcurrencyChanges")
        self.assertEqual((concurrency["Effect"], concurrency["Resource"]), ("Deny", "*"))
        for action in ("lambda:PutFunctionConcurrency", "lambda:DeleteFunctionConcurrency"):
            self.assertTrue(permits(concurrency["Action"], action), action)
        identity = self.statement("DeployerAccess", "ClusterIdentityProviders")
        self.assertEqual(identity["Resource"], f"{IAM}oidc-provider/oidc.eks.{REGION}.amazonaws.com/*")

    def test_github_role_invokes_exactly_one_function(self):
        role = self.resources["GitHubDeploy"]["Properties"]
        self.assertEqual(role["RoleName"], "trove-staging-github-deploy")
        self.assertNotIn("ManagedPolicyArns", role)
        policy, = role["Policies"]
        statement, = policy["PolicyDocument"]["Statement"]
        self.assertEqual(statement, {"Effect": "Allow", "Action": "lambda:InvokeFunction",
                                     "Resource": f"arn:aws:lambda:{REGIONAL}function:trove-staging-deploy"})
        trust, = role["AssumeRolePolicyDocument"]["Statement"]
        provider = f"{IAM}oidc-provider/token.actions.githubusercontent.com"
        self.assertEqual(trust, {
            "Effect": "Allow", "Principal": {"Federated": provider}, "Action": "sts:AssumeRoleWithWebIdentity",
            "Condition": {"StringEquals": {
                "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
                "token.actions.githubusercontent.com:sub": "repo:SchmiedmayerLab/Trove:environment:staging"}}})
        self.assertEqual(self.resources["GitHubProvider"]["Properties"]["ClientIdList"], ["sts.amazonaws.com"])
        reused = render(dict(self.parameters, GitHubProviderArn=provider, GitHubRepository="Example/Other"))
        self.assertNotIn("GitHubProvider", reused)
        trust, = reused["GitHubDeploy"]["Properties"]["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(trust["Principal"], {"Federated": provider})
        self.assertEqual(trust["Condition"]["StringEquals"]["token.actions.githubusercontent.com:sub"],
                         "repo:Example/Other:environment:staging")

    def test_stop_policy_leaves_reading_and_removing_only(self):
        statement, = self.statements("StopPolicy")
        self.assertEqual((statement["Effect"], statement["Resource"]), ("Deny", "*"))
        self.assertNotIn("Action", statement)
        for action in ("sts:AssumeRole", "sts:AssumeRoleWithWebIdentity", "ec2:RunInstances", "ec2:CreateNatGateway",
                       "ec2:AllocateAddress", "ec2:StartInstances", "eks:CreateCluster", "eks:CreateNodegroup",
                       "eks:UpdateNodegroupConfig", "autoscaling:UpdateAutoScalingGroup", "iam:CreateRole",
                       "iam:PassRole", "iam:AttachRolePolicy", "lambda:CreateFunction", "lambda:UpdateFunctionCode",
                       "lambda:InvokeFunction", "lambda:DeleteFunctionConcurrency", "lambda:PutFunctionConcurrency",
                       "ssm:StartSession", "iam:CreateInstanceProfile", "iam:AddRoleToInstanceProfile",
                       "elasticloadbalancing:CreateLoadBalancer", "s3:CreateBucket", "kms:CreateGrant",
                       "secretsmanager:CreateSecret", "kms:CreateKey"):
            self.assertFalse(permits(statement["NotAction"], action), action)
        for action in ("sts:GetCallerIdentity", "ec2:DeleteNatGateway", "ec2:TerminateInstances", "ec2:ReleaseAddress",
                       "ec2:DisassociateRouteTable", "ec2:DetachInternetGateway", "ec2:ModifyVpcEndpoint",
                       "eks:DeleteNodegroup", "eks:DeleteCluster", "iam:DetachRolePolicy", "iam:DeleteRole",
                       "iam:RemoveRoleFromInstanceProfile", "iam:DeleteInstanceProfile", "iam:DeleteOpenIDConnectProvider", "lambda:DeleteFunction",
                       "s3:PutObject", "s3:DeleteObjectVersion", "s3:PutBucketPublicAccessBlock",
                       "s3:PutEncryptionConfiguration", "s3:PutLifecycleConfiguration", "s3:PutBucketVersioning",
                       "s3:PutBucketOwnershipControls", "s3:PutBucketLogging", "s3:PutBucketCORS",
                       "s3:PutBucketNotification", "kms:RevokeGrant", "secretsmanager:DeleteSecret",
                       "secretsmanager:UpdateSecretVersionStage", "elasticloadbalancing:ModifyLoadBalancerAttributes",
                       "elasticloadbalancing:DeleteTargetGroup", "route53:ChangeResourceRecordSets",
                       "kms:ScheduleKeyDeletion", "logs:DeleteLogGroup"):
            self.assertTrue(permits(statement["NotAction"], action), action)

    def test_spend_limit_function_reports_and_has_a_narrow_role(self):
        invocation = self.resources["SpendLimitInvocation"]["Properties"]
        reports = f"arn:aws:sns:{REGIONAL}trove-staging-spend-reports"
        self.assertEqual((invocation["MaximumRetryAttempts"], invocation["DestinationConfig"]),
                         (2, {"OnFailure": {"Destination": reports}}))
        self.assertEqual(self.resources["ReportTopic"]["Properties"]["Subscription"],
                         [{"Protocol": "email", "Endpoint": "a@example.org"}])
        variables = self.resources["SpendLimit"]["Properties"]["Environment"]["Variables"]
        self.assertEqual(variables, {"DEPLOYER_ROLE": "trove-staging-deployer",
                                     "STOP_POLICY_ARN": f"{IAM}policy/trove-staging-spend-stop",
                                     "STAGE_1_TOPIC": f"arn:aws:sns:{REGIONAL}trove-staging-spend-stage-1",
                                     "STAGE_2_TOPIC": f"arn:aws:sns:{REGIONAL}trove-staging-spend-stage-2",
                                     "REPORT_TOPIC": reports, "DEPLOY_FUNCTION": "trove-staging-deploy"})
        statements = self.resources["SpendLimitRole"]["Properties"]["Policies"][0]["PolicyDocument"]["Statement"]
        attach = next(s for s in statements if s["Action"] == "iam:AttachRolePolicy")
        self.assertEqual((attach["Resource"], attach["Condition"]),
                         (f"{IAM}role/trove-staging-deployer",
                          {"ArnEquals": {"iam:PolicyARN": f"{IAM}policy/trove-staging-spend-stop"}}))
        block = next(s for s in statements if s["Action"] == "lambda:PutFunctionConcurrency")
        self.assertEqual(block["Resource"], f"arn:aws:lambda:{REGIONAL}function:trove-staging-deploy")
        self.assertEqual(variables["DEPLOY_FUNCTION"], "trove-staging-deploy")
        for statement in statements:
            for action in listed(statement["Action"]):
                self.assertNotIn("*", action)
                self.assertNotRegex(action, "DeleteCluster|DeleteVolume|DeleteSnapshot|DeleteBucket|DeleteSecret|DeleteHostedZone|Terminate")

    def test_budgets_alert_and_stop_at_the_thresholds(self):
        def thresholds(name):
            return [(n["Notification"]["NotificationType"], n["Notification"]["Threshold"],
                     sorted(s["SubscriptionType"] for s in n["Subscribers"]))
                    for n in self.resources[name]["Properties"]["NotificationsWithSubscribers"]]
        self.assertEqual(thresholds("MonthlyBudget"), [("ACTUAL", 25, ["EMAIL"]), ("ACTUAL", 50, ["EMAIL"]),
                                                       ("ACTUAL", 80, ["EMAIL"]), ("ACTUAL", 100, ["EMAIL"]),
                                                       ("FORECASTED", 100, ["EMAIL"])])
        self.assertEqual(thresholds("StopBudget"), [("ACTUAL", 80, ["SNS"]), ("ACTUAL", 90, ["SNS"])])
        # A new alert address must not replace the stop budget, which would notify again.
        self.assertNotIn("a@example.org", json.dumps(self.resources["StopBudget"]))
        stop = self.resources["StopBudget"]["Properties"]["NotificationsWithSubscribers"]
        self.assertEqual([n["Subscribers"][0]["Address"] for n in stop],
                         [f"arn:aws:sns:{REGIONAL}trove-staging-spend-stage-1", f"arn:aws:sns:{REGIONAL}trove-staging-spend-stage-2"])
        self.assertEqual(self.resources["DailyBudget"]["Properties"]["Budget"]["TimeUnit"], "DAILY")
        for name in ("MonthlyBudget", "StopBudget"):
            self.assertEqual(self.resources[name]["Properties"]["Budget"]["BudgetLimit"], {"Amount": 500, "Unit": "USD"})


def stand_in(directory, name, body):
    path = pathlib.Path(directory, name)
    path.write_text("#!/bin/bash\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


# A Keychain in a directory: one file per service name.
SECURITY = r"""
mkdir -p "$KEYCHAIN"
echo "security $1" >> "$KEYCHAIN/../security.log"
if [ "$1" = "-i" ]; then
  read -r LINE
  SERVICE=$(echo "$LINE" | sed -E 's/.* -s ([^ ]+) .*/\1/')
  if [ -n "$KEYCHAIN_CORRUPTS" ]; then echo corrupted > "$KEYCHAIN/$SERVICE"; else printf '%s' "${LINE##* -w }" > "$KEYCHAIN/$SERVICE"; fi
  exit 0
fi
COMMAND=$1; shift; PRINT=no
while [ $# -gt 0 ]; do case "$1" in -s) SERVICE=$2; shift 2 ;; -a) shift 2 ;; -w) PRINT=yes; shift ;; *) shift ;; esac; done
case "$COMMAND" in
  find-generic-password) [ -f "$KEYCHAIN/$SERVICE" ] || exit 44; [ $PRINT = no ] || { cat "$KEYCHAIN/$SERVICE"; echo; } ;;
  delete-generic-password) rm "$KEYCHAIN/$SERVICE" 2>/dev/null || exit 44 ;;
esac
"""

# An account that answers the calls of setup-account.sh from environment variables.
AWS = r"""
echo "aws $*" >> "$RUN/aws.log"
if [ "$1 $2 $3" = "configure get cli_history" ]; then
  [ -z "$HISTORY_ERROR" ] || echo "$HISTORY_ERROR" >&2
  if [ "${HISTORY+x}" = "x" ]; then
    printf '%s\n' "$HISTORY"
    exit "${HISTORY_EXIT:-0}"
  fi
  exit "${HISTORY_EXIT:-1}"
fi
if [ -n "$VERIFY_RESPONSES" ] && [ "$1" != "--version" ] && [ "$1 $2" != "sts get-caller-identity" ]; then
  exec python3 -c 'import json, sys
responses = json.loads(sys.argv[1])
key = " ".join(sys.argv[2:])
if key not in responses:
    sys.exit("Unexpected verification call")
response = responses[key]
if isinstance(response, dict) and "_error" in response:
    sys.exit(response["_error"])
if isinstance(response, dict) and "_raw_stdout" in response:
    print(response["_raw_stdout"])
elif response != {}:
    print(json.dumps(response))' "$VERIFY_RESPONSES" "$@"
fi
missing() { echo "An error occurred (ValidationError): Stack with id x does not exist" >&2; exit 254; }
case "$1 $2" in
  "--version "*) echo "aws-cli/2.33.1 Python/3.13" ;;
  "sts get-caller-identity")
    [ -z "$STS_DIAGNOSTIC" ] || printf '%s\n' "$STS_DIAGNOSTIC" >&2
    if [ -n "$STS_STDOUT" ]; then printf '%s\n' "$STS_STDOUT";
    elif [ "$4" = "Account" ]; then printf '%s\n' "${SIGNED_IN:-111122223333}";
    else printf '%s\tarn:aws:sts::%s:assumed-role/admin/user\n' "${SIGNED_IN:-111122223333}" "${SIGNED_IN:-111122223333}"; fi
    exit "${STS_EXIT:-0}" ;;
  "cloudformation describe-stacks")
    case "$*" in *Outputs*) echo "Z0ZONE"; exit 0 ;; esac
    [ -n "$STACK_JSON" ] && [ ! -e "$RUN/stack-deleted" ] || missing
    echo "$STACK_JSON" ;;
  "cloudformation delete-stack") touch "$RUN/stack-deleted" ;;
  "cloudformation describe-stack-resource")
    [ -z "$OWNED_FAILS" ] || { echo "An error occurred (Throttling): Rate exceeded" >&2; exit 254; }
    [ -n "$STACK_OWNS" ] || { echo "An error occurred (ValidationError): Resource $6 does not exist for stack x" >&2; exit 254; }
    echo "$STACK_OWNS" ;;
  "cloudformation deploy")
    while [ $# -gt 0 ]; do
      case "$1" in --template-file) cp "$2" "$RUN/template.yaml" ;; --parameter-overrides) cp "${2#file://}" "$RUN/parameters.json" ;; esac
      shift
    done
    [ -z "$DEPLOY_FAILS" ] || exit 255 ;;
  "cloudformation describe-stack-events") printf 'Operator\tAWS::IAM::User\texplicit deny in a service control policy\n' ;;
  "ec2 describe-instances") echo '["i-1", "i-2"]' ;;
  "eks list-clusters") echo '[]' ;;
  "ce get-anomaly-monitors") echo "None" ;;
  "iam list-roles") echo "$ROLES" ;;
  "s3api head-bucket")
    case " $BUCKETS " in
      *" $4 "*) echo '{"BucketRegion": "us-west-2"}' ;;
      *) echo "An error occurred (${BUCKET_ERROR:-404}) when calling the HeadBucket operation: Not Found" >&2; exit 254 ;;
    esac ;;
  "iam list-open-id-connect-providers") echo "$PROVIDER" ;;
  "iam get-open-id-connect-provider") echo "sts.amazonaws.com" ;;
  "route53 list-hosted-zones-by-name") echo "$ZONES" ;;
  "route53 get-hosted-zone") printf 'ns-1.example\tns-2.example\n' ;;
  "iam list-attached-role-policies") echo "$STOPPED" ;;
  "lambda get-function-concurrency") echo "${CONCURRENCY:-None}" ;;
  "iam list-access-keys") echo "$OLD_KEYS" ;;
  "iam get-access-key-last-used") case " $USED_KEYS " in *" $4 "*) echo "2026-12-01T00:00:00+00:00" ;; *) echo "None" ;; esac ;;
  "iam create-access-key")
    [ -z "$KEY_REFUSED" ] || { echo "An error occurred (AccessDenied): explicit deny" >&2; exit 254; }
    echo '{"AccessKey": {"UserName": "trove-dev-operator", "AccessKeyId": "AKIAEXAMPLEEXAMPLE00", "SecretAccessKey": "example/Secret+Value=0123456789"}}' ;;
esac
"""
SECRET = "example/Secret+Value=0123456789"


class ScriptTest(unittest.TestCase):
    """Runs copies of the scripts with stand-ins first on the PATH."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.work = pathlib.Path(self.directory.name)
        for name in ("bin", "copy", "run", "tmp"):
            (self.work / name).mkdir()
        stand_in(self.work / "bin", "security", SECURITY)
        stand_in(self.work / "bin", "aws", AWS)
        for path in HERE.iterdir():
            if path.suffix in (".sh", ".yaml", ".py"):
                target = self.work / "copy" / path.name
                target.write_bytes(path.read_bytes())
                target.chmod(path.stat().st_mode)
        self.certificate = self.work / "certificate.pem"
        self.environment = {key: value for key, value in os.environ.items() if not key.startswith(("AWS_", "TROVE_"))}
        self.environment.update(PATH=f"{self.work}/bin:{os.environ['PATH']}", KEYCHAIN=f"{self.work}/keychain",
                                RUN=f"{self.work}/run", TMPDIR=f"{self.work}/tmp")
        located = subprocess.run(["bash", "-c", "command -v security aws"], env=self.environment, capture_output=True, text=True)
        self.assertEqual(located.stdout.split(), [f"{self.work}/bin/security", f"{self.work}/bin/aws"])

    def run_script(self, name, *arguments, answer="y\n", **variables):
        return subprocess.run([str(self.work / "copy" / name), *arguments], input=answer, capture_output=True, text=True,
                              cwd=self.work / "run", env=dict(self.environment, **variables))

    def setup(self, *arguments, **variables):
        """Runs the setup with the transfer certificate once create-transfer-key.sh has written it."""
        certificate = ["--transfer-certificate", str(self.certificate)] if self.certificate.exists() else []
        return self.run_script("setup-account.sh", "--account", ACCOUNT, *certificate, *arguments, **variables)

    def create_transfer_key(self):
        result = self.run_script("create-transfer-key.sh", str(self.certificate))
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def parameters(self):
        return {p["ParameterKey"]: p["ParameterValue"] for p in json.loads((self.work / "run/parameters.json").read_text())}

    def calls(self, prefix=""):
        log = self.work / "run/aws.log"
        return [line for line in log.read_text().splitlines() if line.startswith("aws " + prefix)] if log.exists() else []

    def leftovers(self):
        return sorted(str(path.relative_to(self.work)) for path in (self.work / "tmp").rglob("*"))

    def verification_responses(self, environment="staging", *, reused=False, omit_threshold_type=False):
        # Derive the expected policies and budget notifications from the template.
        prefix = f"trove-{environment}"
        stack = f"{prefix}-account-setup"
        bucket = f"{prefix}-tofu-state-{ACCOUNT}"
        monitor = f"arn:aws:ce::{ACCOUNT}:anomalymonitor/example"
        parameters = {"Environment": environment, "Budget": "650", "DailyAlert": "30", "AlertEmail": "a@example.org",
                      "SourceCidr": "203.0.113.7/32", "DnsZone": "trove.example.org", "DnsZoneId": "Z0ZONE",
                      "GitHubRepository": "Example/Fork", "GitHubProviderArn": "", "StateBucketExists": "true", "AnomalyMonitorArn": ""}
        if environment == "dev":
            parameters.update(Budget="500", DailyAlert="25", SourceCidr="", DnsZone="", DnsZoneId="", StateBucketExists="false")
        if reused:
            parameters.update(GitHubProviderArn=f"{IAM}oidc-provider/token.actions.githubusercontent.com", AnomalyMonitorArn=monitor)
        resources = render(parameters)
        responses = {}

        def respond(command, result):
            responses[command + " --output json"] = result

        outputs = {"DeployerRoleArn": f"{IAM}role/{prefix}-deployer", "GitHubRoleArn": f"{IAM}role/{prefix}-github-deploy",
                   "StateBucket": bucket}
        if parameters["DnsZone"]:
            outputs["ZoneId"] = parameters["DnsZoneId"]
        respond(f"cloudformation describe-stacks --stack-name {stack}", {"Stacks": [{
            "StackName": stack, "StackId": f"arn:aws:cloudformation:{REGION}:{ACCOUNT}:stack/{stack}/example",
            "StackStatus": "UPDATE_COMPLETE", "Parameters": [{"ParameterKey": key, "ParameterValue": value} for key, value in parameters.items()],
            "Outputs": [{"OutputKey": key, "OutputValue": value} for key, value in outputs.items()]}]})
        if parameters["DnsZone"]:
            respond("route53 get-hosted-zone --id Z0ZONE", {"HostedZone": {"Name": "trove.example.org.", "Config": {"PrivateZone": False}}})
        for logical_id in ("Deployer", "GitHubDeploy"):
            properties = resources[logical_id]["Properties"]
            name = properties["RoleName"]
            respond(f"iam get-role --role-name {name}", {"Role": {"Arn": f"{IAM}role/{name}",
                "MaxSessionDuration": properties["MaxSessionDuration"], "AssumeRolePolicyDocument": properties["AssumeRolePolicyDocument"]}})
            attached = properties.get("ManagedPolicyArns", [])
            respond(f"iam list-attached-role-policies --role-name {name}", {"AttachedPolicies": [{"PolicyArn": arn} for arn in attached]})
        respond(f"iam get-open-id-connect-provider --open-id-connect-provider-arn {IAM}oidc-provider/token.actions.githubusercontent.com",
                {"Url": "token.actions.githubusercontent.com", "ClientIDList": ["sts.amazonaws.com"]})
        stop = f"{IAM}policy/{prefix}-spend-stop"
        respond(f"iam get-policy --policy-arn {stop}", {"Policy": {"Arn": stop, "PolicyName": f"{prefix}-spend-stop", "Path": "/",
            "IsAttachable": True, "DefaultVersionId": "v3", "AttachmentCount": 0}})
        respond(f"iam get-policy-version --policy-arn {stop} --version-id v3", {"PolicyVersion": {"VersionId": "v3", "IsDefaultVersion": True,
            "Document": resources["StopPolicy"]["Properties"]["PolicyDocument"]}})
        respond(f"iam get-user --user-name {prefix}-operator", {"User": {"Arn": f"{IAM}user/{prefix}-operator"}})
        respond(f"iam list-groups-for-user --user-name {prefix}-operator", {"Groups": []})
        respond(f"iam list-attached-user-policies --user-name {prefix}-operator", {"AttachedPolicies": []})
        respond(f"iam list-role-policies --role-name {prefix}-deployer", {"PolicyNames": []})
        for logical_id, kind in (("Operator", "user"), ("GitHubDeploy", "role")):
            properties = resources[logical_id]["Properties"]
            name = properties[f"{kind.title()}Name"]
            inline = properties["Policies"][0]
            respond(f"iam list-{kind}-policies --{kind}-name {name}", {"PolicyNames": [inline["PolicyName"]]})
            respond(f"iam get-{kind}-policy --{kind}-name {name} --policy-name {inline['PolicyName']}", {"PolicyDocument": inline["PolicyDocument"]})
        key_projection = "{AccessKeyMetadata:AccessKeyMetadata[].{Status:Status},NextToken:NextToken,Marker:Marker,IsTruncatedPresent:contains(keys(@), 'IsTruncated'),IsTruncated:IsTruncated}"
        respond(f"iam list-access-keys --user-name {prefix}-operator --query {key_projection}", {
            "AccessKeyMetadata": [{"Status": "Active"}, {"Status": "Inactive"}], "NextToken": None, "Marker": None,
            "IsTruncatedPresent": False, "IsTruncated": None})
        for operation, result in {
            "get-bucket-location": {"LocationConstraint": REGION}, "get-bucket-versioning": {"Status": "Enabled"},
            "get-public-access-block": {"PublicAccessBlockConfiguration": dict.fromkeys(
                ("BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets"), True)},
            "get-bucket-encryption": {"ServerSideEncryptionConfiguration": {"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]}},
            "get-bucket-ownership-controls": {"OwnershipControls": {"Rules": [{"ObjectOwnership": "BucketOwnerEnforced"}]}},
            "get-bucket-lifecycle-configuration": {"Rules": [{"ID": "state-versions", "Status": "Enabled", "Filter": {},
                "NoncurrentVersionExpiration": {"NoncurrentDays": 90}, "Expiration": {"ExpiredObjectDeleteMarker": True}}]},
            "get-bucket-policy": {"Policy": json.dumps(resources["StateBucketPolicy"]["Properties"]["PolicyDocument"])},
        }.items():
            respond(f"s3api {operation} --bucket {bucket} --expected-bucket-owner {ACCOUNT}", result)
        for logical_id in ("MonthlyBudget", "DailyBudget", "StopBudget"):
            name = f"{logical_id}-generated"
            properties = resources[logical_id]["Properties"]
            args = f"--account-id {ACCOUNT} --budget-name {name}"
            respond(f"cloudformation describe-stack-resource --stack-name {stack} --logical-resource-id {logical_id}",
                    {"StackResourceDetail": {"PhysicalResourceId": name, "ResourceType": "AWS::Budgets::Budget"}})
            cost_types = dict.fromkeys(("IncludeTax", "IncludeSubscription", "IncludeUpfront", "IncludeRecurring", "IncludeOtherSubscription",
                                       "IncludeSupport", "IncludeDiscount"), True)
            cost_types.update(properties["Budget"]["CostTypes"], UseBlended=False, UseAmortized=False)
            today = datetime.now(timezone.utc)
            budget = dict(properties["Budget"], BudgetName=name, CostFilters={}, CostTypes=cost_types,
                          TimePeriod={"Start": (today - timedelta(days=40)).isoformat(), "End": (today + timedelta(days=60)).isoformat()})
            respond(f"budgets describe-budget {args} --no-show-filter-expression", {"Budget": dict(budget)})
            if reused:
                budget.update(HealthStatus={"Status": "HEALTHY"}, Metrics=["UnblendedCost"],
                              FilterExpression={"Not": {"Dimensions": {"Key": "RECORD_TYPE", "Values": ["Refund", "Credit"], "MatchOptions": ["EQUALS"]}}})
                del budget["CostTypes"]
            respond(f"budgets describe-budget {args} --show-filter-expression", {"Budget": budget})
            notifications = properties["NotificationsWithSubscribers"]
            returned = []
            for n in notifications:
                selector = {key: n["Notification"][key] for key in ("NotificationType", "ComparisonOperator", "Threshold", "ThresholdType")}
                selector["Threshold"] = float(selector["Threshold"])
                returned.append(dict(selector, NotificationState="OK"))
                if omit_threshold_type:
                    del returned[-1]["ThresholdType"]
                    absolute = dict(selector, ThresholdType="ABSOLUTE_VALUE")
                    respond(f"budgets describe-subscribers-for-notification {args} --notification {json.dumps(absolute)}",
                            {"_error": "An error occurred (NotFoundException) when calling the DescribeSubscribersForNotification operation: notification missing"}
                            if len(returned) % 2 else {})  # AWS Budgets gives both answers
                respond(f"budgets describe-subscribers-for-notification {args} --notification {json.dumps(selector)}", {"Subscribers": n["Subscribers"]})
            respond(f"budgets describe-notifications-for-budget {args}", {"Notifications": returned})
        function = f"arn:aws:lambda:{REGIONAL}function:{prefix}-spend-limit"
        for index, (suffix, protocol, endpoint) in enumerate((("stage-1", "lambda", function), ("stage-2", "lambda", function),
                                                               ("reports", "email", parameters["AlertEmail"])), 1):
            topic = f"arn:aws:sns:{REGIONAL}{prefix}-spend-{suffix}"
            subscription_arn = f"{topic}:00000000-0000-4000-8000-{index:012d}"
            attributes = {"TopicArn": topic, "Owner": ACCOUNT, "SubscriptionsConfirmed": "1", "SubscriptionsPending": "0"}
            if suffix != "reports":
                logical_id = "Stage1TopicPolicy" if suffix == "stage-1" else "Stage2TopicPolicy"
                attributes["Policy"] = json.dumps(resources[logical_id]["Properties"]["PolicyDocument"])
            respond(f"sns get-topic-attributes --topic-arn {topic}", {"Attributes": attributes})
            respond(f"sns list-subscriptions-by-topic --topic-arn {topic}", {"Subscriptions": [
                {"SubscriptionArn": subscription_arn, "TopicArn": topic, "Owner": ACCOUNT, "Protocol": protocol, "Endpoint": endpoint}]})
            subscription = {"SubscriptionArn": subscription_arn, "TopicArn": topic, "Owner": ACCOUNT}
            if suffix == "stage-1":
                subscription.update(PendingConfirmation="false", Protocol=protocol, Endpoint=endpoint)
            respond(f"sns get-subscription-attributes --subscription-arn {subscription_arn}", {"Attributes": subscription})
        concurrency_projection = "{ReservationPresent:contains(keys(@), 'ReservedConcurrentExecutions'),ReservedConcurrentExecutions:ReservedConcurrentExecutions}"
        respond(f"lambda get-function-concurrency --function-name {function} --query {concurrency_projection}", {
            "ReservationPresent": environment == "prod", "ReservedConcurrentExecutions": 3 if environment == "prod" else None})
        spend = resources["SpendLimit"]["Properties"]
        variables = spend["Environment"]["Variables"]
        projection = ",".join(f"{key}:Environment.Variables.{key}" for key in variables)
        metadata = "FunctionArn:FunctionArn,Role:Role,State:State,LastUpdateStatus:LastUpdateStatus,Runtime:Runtime,Handler:Handler,Timeout:Timeout,MemorySize:MemorySize"
        respond(f"lambda get-function-configuration --function-name {function} --query {{{metadata},Variables:{{{projection}}},EnvironmentError:Environment.Error.ErrorCode}}",
                {"FunctionArn": function, "State": "Active", "LastUpdateStatus": "Successful", "Variables": variables, "EnvironmentError": None,
                 **{key: spend[key] for key in ("Role", "Runtime", "Handler", "Timeout", "MemorySize")}})
        permissions = []
        for logical_id in ("Stage1Permission", "Stage2Permission"):
            permission = resources[logical_id]["Properties"]
            permissions.append({"Sid": logical_id, "Effect": "Allow", "Principal": {"Service": permission["Principal"]}, "Action": permission["Action"],
                                "Resource": function, "Condition": {"ArnLike": {"AWS:SourceArn": permission["SourceArn"]}}})
        respond(f"lambda get-policy --function-name {function}", {"Policy": json.dumps({"Version": "2012-10-17", "Id": "default", "Statement": permissions})})
        event = resources["SpendLimitInvocation"]["Properties"]
        respond(f"lambda get-function-event-invoke-config --function-name {function} --qualifier $LATEST", {
            "FunctionArn": function + ":$LATEST", "MaximumRetryAttempts": event["MaximumRetryAttempts"], "DestinationConfig": event["DestinationConfig"]})
        anomaly = resources["AnomalySubscription"]["Properties"]
        respond("ce get-anomaly-subscriptions", {"AnomalySubscriptions": [{"SubscriptionName": anomaly["SubscriptionName"],
            "Frequency": anomaly["Frequency"], "Subscribers": [dict(subscriber, Status="CONFIRMED") for subscriber in anomaly["Subscribers"]], "MonitorArnList": [monitor],
            "ThresholdExpression": json.loads(anomaly["ThresholdExpression"])}]})
        monitor_properties = {"MonitorName": "existing-service-monitor", "MonitorType": "DIMENSIONAL", "MonitorDimension": "SERVICE"} if reused else resources["AnomalyMonitor"]["Properties"]
        respond(f"ce get-anomaly-monitors --monitor-arn-list {monitor}", {"AnomalyMonitors": [dict(monitor_properties, MonitorArn=monitor)]})
        return responses

    def verify_setup(self, responses, *arguments, environment="staging", **variables):
        return self.run_script("setup-account.sh", "--account", ACCOUNT, "--environment", environment, "--region", REGION,
                               "--verify", *arguments, answer="", VERIFY_RESPONSES=json.dumps(responses), **variables)

    def test_account_verification_reads_only_and_accepts_matching_configuration(self):
        responses = self.verification_responses()
        attached = responses["iam list-attached-role-policies --role-name trove-staging-deployer --output json"]["AttachedPolicies"]
        attached.append({"PolicyArn": f"{IAM}policy/trove-staging-spend-stop"})
        responses[f"iam get-policy --policy-arn {IAM}policy/trove-staging-spend-stop --output json"]["Policy"]["AttachmentCount"] = 1
        result = self.verify_setup(responses, "--budget", "650", "--daily-alert", "30", "--source-cidr", "203.0.113.7/32",
                                   "--github-repository", "Example/Fork", "--dns-zone", "trove.example.org", "--alert-email", "a@example.org",
                                   HISTORY="disabled", STS_DIAGNOSTIC="unprinted-sts-success-marker")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Account setup readback passed", result.stdout)
        self.assertIn("Spend-stop policy: attached.", result.stdout)
        self.assertNotIn("provisioning stopped", result.stdout)
        self.assertNotIn("a@example.org", result.stdout + result.stderr)
        self.assertNotIn("unprinted-sts-success-marker", result.stdout + result.stderr)
        self.assertFalse((self.work / "run/trove-staging-aws-credentials.pem").exists())
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(self.calls()[:3], ["aws --version", "aws configure get cli_history", "aws sts get-caller-identity --query Account --output text"])
        self.assertCountEqual(self.calls()[3:], ["aws " + call for call in responses])

    def test_account_verification_refuses_wrong_account_and_mutation_flags(self):
        responses = self.verification_responses()
        for arguments in (("--resume",), ("--new-key",), ("--transfer-certificate", "missing.pem")):
            result = self.verify_setup(responses, *arguments)
            self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(self.calls(), [])
        result = self.verify_setup(responses, SIGNED_IN="999999999999")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(self.calls()), 3)

    def test_account_verification_checks_history_before_any_account_read(self):
        responses = self.verification_responses()
        for settings in ({"HISTORY": "enabled"}, {"HISTORY": "unknown"}, {"HISTORY": ""},
                         {"HISTORY_ERROR": "unprinted-config-error"}, {"HISTORY_EXIT": "2"},
                         {"HISTORY": "disabled", "HISTORY_ERROR": "unprinted-config-warning"}):
            with self.subTest(settings=settings):
                result = self.verify_setup(responses, **settings)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("AWS CLI history", result.stderr)
                self.assertNotIn("unprinted-config", result.stdout + result.stderr)
                self.assertEqual(self.calls()[-2:], ["aws --version", "aws configure get cli_history"])
        self.assertEqual(set(self.calls()), {"aws --version", "aws configure get cli_history"})

    def test_account_verification_suppresses_raw_identity_and_service_diagnostics(self):
        marker = "unprinted-synthetic-diagnostic-marker"
        responses = self.verification_responses()
        for status in ("254", "0"):
            result = self.verify_setup(responses, STS_DIAGNOSTIC=marker, STS_STDOUT=marker, STS_EXIT=status)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Verification failed:", result.stderr)
            self.assertNotIn(marker, result.stdout + result.stderr)
            self.assertEqual(self.calls()[-3:], ["aws --version", "aws configure get cli_history", "aws sts get-caller-identity --query Account --output text"])
        key = next(key for key in responses if key.startswith("cloudformation describe-stacks"))
        for response in ({"_error": marker}, {"_raw_stdout": marker}):
            result = self.verify_setup(dict(responses, **{key: response}))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Verification failed:", result.stderr)
            self.assertNotIn(marker, result.stdout + result.stderr)

    def test_account_verification_requires_exact_boolean_evidence(self):
        for fragment, change, label in (
            ("route53 get-hosted-zone", lambda r: r["HostedZone"]["Config"].update(PrivateZone=0), "public hosted zone"),
            ("route53 get-hosted-zone", lambda r: r["HostedZone"]["Config"].update(PrivateZone=None), "public hosted zone"),
            ("get-public-access-block", lambda r: r["PublicAccessBlockConfiguration"].update(BlockPublicAcls=1), "public access block"),
            ("get-public-access-block", lambda r: r["PublicAccessBlockConfiguration"].update(RestrictPublicBuckets=1), "public access block"),
            ("get-bucket-lifecycle-configuration", lambda r: r["Rules"][0]["Expiration"].update(ExpiredObjectDeleteMarker=1), "version retention"),
            ("iam list-groups-for-user", lambda r: r.update(IsTruncated=0), "pagination evidence"),
            ("iam list-access-keys", lambda r: r.update(IsTruncatedPresent=0), "pagination evidence"),
            ("iam get-policy --policy-arn", lambda r: r["Policy"].update(IsAttachable=1), "attachability"),
            ("iam get-policy-version", lambda r: r["PolicyVersion"].update(IsDefaultVersion=1), "default version availability"),
        ):
            with self.subTest(fragment=fragment, label=label):
                responses = self.verification_responses()
                key = next(key for key in responses if fragment in key)
                change(responses[key])
                result = self.verify_setup(responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(label, result.stderr)

    def test_account_verification_rejects_inexact_iam_evidence(self):
        for fragment, replacement, label in (
            ("list-groups-for-user", {"Groups": None}, "operator groups and attached policies"),
            ("list-attached-user-policies", {"AttachedPolicies": {}}, "operator groups and attached policies"),
            ("list-role-policies --role-name trove-staging-deployer", {"PolicyNames": False}, "unexpected provisioning inline policies"),
            ("list-attached-role-policies --role-name trove-staging-github-deploy", {"AttachedPolicies": {}}, "attached policy evidence"),
            ("list-access-keys", {"AccessKeyMetadata": "NotActive"}, "access key status evidence"),
            ("list-access-keys", {"AccessKeyMetadata": [{"Status": "Active"}, {"Status": None}]}, "access key status evidence"),
            ("list-access-keys", {"AccessKeyMetadata": [{"Status": "NotActive"}]}, "access key status evidence"),
            ("list-access-keys", {"AccessKeyMetadata": [{"Status": "Expired"}, {"Status": "Inactive"}]}, "no active access key"),
            ("get-open-id-connect-provider", {"Url": "token.actions.githubusercontent.com", "ClientIDList": "sts.amazonaws.com"}, "GitHub OIDC provider"),
        ):
            with self.subTest(fragment=fragment, replacement=replacement):
                responses = self.verification_responses()
                key = next(key for key in responses if fragment in key)
                responses[key] = replacement
                result = self.verify_setup(responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(label, result.stderr)

    def test_account_verification_refuses_zero_or_invalid_spend_limit_concurrency(self):
        for response in ({"ReservationPresent": True, "ReservedConcurrentExecutions": 0},
                         {"ReservationPresent": True, "ReservedConcurrentExecutions": None},
                         {"ReservationPresent": True, "ReservedConcurrentExecutions": "1"},
                         {"ReservationPresent": True, "ReservedConcurrentExecutions": True},
                         {"ReservationPresent": False, "ReservedConcurrentExecutions": 0},
                         {"ReservationPresent": 0, "ReservedConcurrentExecutions": None}):
            with self.subTest(response=response):
                responses = self.verification_responses()
                key = next(key for key in responses if key.startswith("lambda get-function-concurrency"))
                responses[key] = response
                result = self.verify_setup(responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("spend limit reserved concurrency must be positive", result.stderr)
        self.assertEqual(self.calls("lambda get-function-configuration"), [])

    def test_account_verification_rejects_contradictory_sns_confirmation_and_identity(self):
        for fragment, overrides, label in (
            ("sns get-topic-attributes", {"SubscriptionsConfirmed": "0", "SubscriptionsPending": "1"}, "subscription counts"),
            ("sns get-subscription-attributes", {"PendingConfirmation": "true"}, "confirmed unfiltered spend subscription"),
            ("sns get-subscription-attributes", {"PendingConfirmation": None}, "confirmed unfiltered spend subscription"),
            ("sns get-subscription-attributes", {"Protocol": "email", "Endpoint": "different@example.org"}, "confirmed unfiltered spend subscription"),
            ("sns get-subscription-attributes", {"SubscriptionArn": "another-subscription"}, "confirmed unfiltered spend subscription"),
        ):
            with self.subTest(fragment=fragment, overrides=overrides):
                responses = self.verification_responses()
                key = next(key for key in responses if key.startswith(fragment))
                responses[key]["Attributes"].update(overrides)
                result = self.verify_setup(responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(label, result.stderr)
                self.assertNotIn("different@example.org", result.stdout + result.stderr)

    def test_account_verification_fails_closed_on_mismatch_missing_read_and_pending_subscription(self):
        responses = self.verification_responses()
        for arguments, label in ((("--budget", "651"), "Budget"), (("--source-cidr", ""), "SourceCidr"),
                                 (("--github-repository", "Another/Fork"), "GitHubRepository"), (("--dns-zone", ""), "DnsZone")):
            result = self.verify_setup(responses, *arguments)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(label, result.stderr)
        for fragment, replacement, label in (
            ("get-bucket-versioning", {"Status": "Suspended"}, "versioning"),
            ("get-bucket-policy", {"Policy": "{}"}, "bucket policy"),
            ("describe-budget --account-id " + ACCOUNT + " --budget-name StopBudget", {}, "invalid response for StopBudget"),
            (f"sns list-subscriptions-by-topic --topic-arn arn:aws:sns:{REGIONAL}trove-staging-spend-reports", {"Subscriptions": [{"Protocol": "email", "Endpoint": "a@example.org", "Owner": ACCOUNT, "TopicArn": f"arn:aws:sns:{REGIONAL}trove-staging-spend-reports", "SubscriptionArn": "PendingConfirmation"}]}, "confirmed spend topic"),
        ):
            with self.subTest(fragment=fragment):
                changed = dict(responses)
                key = next(key for key in responses if fragment in key)
                changed[key] = replacement
                result = self.verify_setup(changed)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(label, result.stderr)
                self.assertNotIn("Account setup readback passed", result.stdout)
        missing = dict(responses)
        del missing[next(key for key in responses if "get-role --role-name trove-staging-deployer" in key)]
        result = self.verify_setup(missing)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not be read", result.stderr)
        role = responses["iam get-role --role-name trove-staging-github-deploy --output json"]["Role"]
        role["AssumeRolePolicyDocument"]["Statement"][0]["Condition"]["StringEquals"]["token.actions.githubusercontent.com:sub"] = "repo:Example/Fork:environment:prod"
        result = self.verify_setup(responses)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("trove-staging-github-deploy trust", result.stderr)

    def test_account_verification_dev_and_prod_with_optional_configuration(self):
        for environment in ("dev", "prod"):
            with self.subTest(environment=environment):
                responses = self.verification_responses(environment, reused=environment == "prod", omit_threshold_type=environment == "prod")
                arguments = ("--source-cidr", "", "--dns-zone", "", "--budget", "500") if environment == "dev" else ("--budget", "650",)
                result = self.verify_setup(responses, *arguments, environment=environment)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("Spend-stop policy: detached", result.stdout)
                self.assertIn("Account setup readback passed", result.stdout)

    def test_account_verification_missing_spend_stop_policy(self):
        responses = self.verification_responses()
        del responses[f"iam get-policy --policy-arn {IAM}policy/trove-staging-spend-stop --output json"]
        result = self.verify_setup(responses)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("spend-stop managed policy could not be read", result.stderr)

    def test_account_verification_rejects_budget_period_health_scope_and_incomplete_results(self):
        key = f"budgets describe-budget --account-id {ACCOUNT} --budget-name MonthlyBudget-generated --show-filter-expression --output json"
        for override, label in (
            ({"TimePeriod": {"Start": "2000-01-01T00:00:00Z", "End": "2000-02-01T00:00:00Z"}}, "active period"),
            ({"HealthStatus": {"Status": "UNHEALTHY", "StatusReason": "FILTER_INVALID"}}, "health status"),
            ({"BillingViewArn": f"arn:aws:billing::{ACCOUNT}:billingview/custom"}, "account-wide"),
            ({"PlannedBudgetLimits": {"1893456000": {"Amount": "650", "Unit": "USD"}}}, "fixed budget scope"),
            ({"AutoAdjustData": {"AutoAdjustType": "HISTORICAL", "HistoricalOptions": {"BudgetAdjustmentPeriod": 3}}}, "fixed budget scope"),
            ({"FilterExpression": {"Dimensions": {"Key": "REGION", "Values": [REGION]}}}, "account-wide"),
        ):
            with self.subTest(override=override):
                responses = self.verification_responses()
                responses[key]["Budget"].update(override)
                if "TimePeriod" in override:
                    responses[key.replace("--show-filter-expression", "--no-show-filter-expression")]["Budget"].update(override)
                result = self.verify_setup(responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(label, result.stderr)
        responses = self.verification_responses()
        responses[key]["Budget"]["CostTypes"]["IncludeTax"] = False
        result = self.verify_setup(responses)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cost inclusion", result.stderr)
        responses = self.verification_responses()
        notifications = responses[f"budgets describe-notifications-for-budget --account-id {ACCOUNT} --budget-name MonthlyBudget-generated --output json"]
        notifications["NextToken"] = "unconsumed-page"
        result = self.verify_setup(responses)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("read is incomplete", result.stderr)

    def test_account_verification_rejects_ambiguous_threshold_and_malformed_notification(self):
        responses = self.verification_responses(omit_threshold_type=True)
        key = next(key for key in responses if '"ThresholdType": "ABSOLUTE_VALUE"' in key)
        responses[key] = {"Subscribers": [{"SubscriptionType": "EMAIL", "Address": "a@example.org"}]}
        result = self.verify_setup(responses)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ambiguous threshold type", result.stderr)
        responses = self.verification_responses()
        key = f"budgets describe-notifications-for-budget --account-id {ACCOUNT} --budget-name MonthlyBudget-generated --output json"
        responses[key]["Notifications"][0]["Threshold"] = "25.0"
        result = self.verify_setup(responses)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("threshold type", result.stderr)

    def test_account_verification_rejects_broken_spend_delivery_and_unconfirmed_anomaly(self):
        for fragment, mutate, label in (
            ("sns get-topic-attributes --topic-arn", lambda response: response["Attributes"].update(Policy="{}"), "missing or invalid"),
            ("sns get-subscription-attributes --subscription-arn", lambda response: response["Attributes"].update(FilterPolicy='{"type":["other"]}'), "unfiltered spend subscription"),
            ("lambda get-policy --function-name", lambda response: response.update(Policy='{"Version":"2012-10-17","Statement":[]}'), "invocation permissions"),
            ("lambda get-function-configuration --function-name", lambda response: response["Variables"].update(STAGE_1_TOPIC="unprinted-environment-value"), "function configuration"),
            ("lambda get-function-event-invoke-config --function-name", lambda response: response.update(MaximumRetryAttempts=0), "retry and failure report"),
            ("ce get-anomaly-subscriptions", lambda response: response["AnomalySubscriptions"][0]["Subscribers"][0].update(Status="DECLINED"), "cost anomaly subscription configuration"),
            ("ce get-anomaly-subscriptions", lambda response: response["AnomalySubscriptions"][0]["Subscribers"][0].pop("Status"), "cost anomaly subscription configuration"),
        ):
            with self.subTest(fragment=fragment, label=label):
                responses = self.verification_responses()
                key = next(key for key in responses if fragment in key)
                mutate(responses[key])
                result = self.verify_setup(responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(label, result.stderr)
                self.assertNotIn("unprinted-environment-value", result.stdout + result.stderr)

    def test_scripts_name_no_file_for_a_secret(self):
        for name in ("setup-account.sh", "create-transfer-key.sh", "import-credentials.sh", "aws-operator.sh"):
            script = (HERE / name).read_text()
            for file in ("key.json", "credentials.json", "transfer.pem", "mktemp" if name != "setup-account.sh" else "key.json"):
                self.assertNotIn(file, script, name)

    def assert_secret_nowhere(self, *results):
        for path in self.work.rglob("*"):
            if path.is_file() and "copy" not in path.parts and "bin" not in path.parts:
                self.assertNotIn(SECRET.encode(), path.read_bytes(), path)
        for result in results:
            self.assertNotIn(SECRET, result.stdout + result.stderr)

    def test_transfer_key_is_created_once_and_never_written_to_a_file(self):
        first = self.create_transfer_key()
        stored = (self.work / "keychain/trove-aws-transfer-key").read_text()
        self.assertIn("PRIVATE KEY", __import__("base64").b64decode(stored).decode())
        self.assertNotIn("PRIVATE KEY", first.stdout + first.stderr)
        self.assertEqual(self.leftovers(), [])
        fingerprint = re.search(r"SHA-256 [0-9a-f]{64}", first.stdout).group(0)
        certificate = self.certificate.read_text()
        self.assertIn("BEGIN CERTIFICATE", certificate)
        self.assertNotIn("PRIVATE KEY", certificate)
        # The scripts are left as they are; the certificate goes only to the named file.
        for path in (self.work / "copy").iterdir():
            self.assertEqual(path.read_bytes(), (HERE / path.name).read_bytes(), path.name)
        second = self.create_transfer_key()
        self.assertIn("it is kept", second.stdout)
        self.assertEqual((self.work / "keychain/trove-aws-transfer-key").read_text(), stored)
        shown = self.setup("--alert-email", "a@example.org", answer="n\n")
        self.assertIn("Stopped; nothing changed.", shown.stdout)
        self.assertIn(f"Transfer key:           {fingerprint}\n", shown.stdout)
        self.assertIn(fingerprint, second.stdout)

    def test_transfer_key_that_the_keychain_garbles_is_removed(self):
        result = self.run_script("create-transfer-key.sh", str(self.certificate), KEYCHAIN_CORRUPTS="yes")
        self.assertEqual(result.returncode, 1)
        self.assertIn("did not return the key as it was stored", result.stderr)
        self.assertFalse((self.work / "keychain/trove-aws-transfer-key").exists())
        self.assertFalse(self.certificate.exists())
        self.assertIn("Usage: create-transfer-key.sh FILE", self.run_script("create-transfer-key.sh").stderr)

    def test_transfer_key_keeps_a_file_that_is_no_certificate(self):
        other = subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "-",
                                "-subj", "/CN=other", "-days", "1"], capture_output=True, text=True, check=True).stdout
        key, certificate = other.split("-----BEGIN CERTIFICATE-----")
        transfer = subprocess.run(["openssl", "req", "-x509", "-key", "/dev/stdin", "-subj", "/CN=trove-aws-credential-transfer",
                                   "-days", "1"], input=key, capture_output=True, text=True, check=True).stdout
        for content in ("notes\n", "-----BEGIN CERTIFICATE-----" + certificate, transfer + key, key + transfer,
                        transfer + "notes\n", "notes\n" + transfer, transfer + transfer):
            self.certificate.write_text(content)
            result = self.run_script("create-transfer-key.sh", str(self.certificate))
            self.assertEqual(result.returncode, 1)
            self.assertIn("is not a transfer certificate", result.stderr)
            self.assertEqual(self.certificate.read_text(), content)
            self.assertFalse((self.work / "keychain/trove-aws-transfer-key").exists())
        self.certificate.unlink()
        target = self.work / "elsewhere.pem"
        self.certificate.symlink_to(target)
        result = self.run_script("create-transfer-key.sh", str(self.certificate))
        self.assertEqual(result.returncode, 1)
        self.assertIn("is a symbolic link", result.stderr)
        self.assertFalse(target.exists())
        self.certificate.unlink()
        first = self.create_transfer_key()
        second = self.create_transfer_key()
        fingerprint = re.search(r"SHA-256 [0-9a-f]{64}", first.stdout).group(0)
        self.assertIn(fingerprint, second.stdout)

    def test_setup_refuses_before_any_change(self):
        self.assertIn("--transfer-certificate FILE", self.setup("--alert-email", "a@example.org").stderr)
        self.certificate.write_text("not a certificate\n")
        self.assertIn("is not a certificate", self.setup("--alert-email", "a@example.org").stderr)
        self.certificate.unlink()
        self.create_transfer_key()
        cases = [
            (["--alert-email", "a@example.org"], {"SIGNED_IN": "999999999999"}, "signed in to account 999999999999"),
            ([], {}, "--alert-email is required"),
            (["--alert-email", "a@example.org", "--environment", "Prod"], {}, "2 to 16 lowercase letters and digits"),
            (["--alert-email", "a@example.org", "--environment", "a"], {}, "2 to 16 lowercase letters and digits"),
            (["--alert-email", "a@example.org", "--environment", "a2345678901234567"], {}, "2 to 16 lowercase"),
            (["--alert-email", "a@example.org", "--budget", "5.5"], {}, "whole numbers"),
            (["--alert-email", "a@example.org", "--budget", "0"], {}, "above zero"),
            (["--alert-email", "a@example.org"], {"ROLES": "trove-staging-deployer"},
             "already holds another environment: the role trove-staging-deployer"),
            (["--alert-email", "a@example.org"], {"ROLES": "trove-dev-deployer"}, "set up in another region"),
            (["--alert-email", "a@example.org", "--dns-zone", "trove.example.org"], {"ZONES": "/hostedzone/Z1\t/hostedzone/Z2"},
             "More than one public hosted zone is named trove.example.org: Z1 Z2"),
            (["--alert-email", "a@example.org"], {"STACK_JSON": '{"Stacks": [{"StackStatus": "DELETE_FAILED"}]}'}, "DELETE_FAILED"),
            (["--alert-email", "a@example.org"], {"STACK_JSON": '{"Stacks": [{"StackStatus": "UPDATE_ROLLBACK_FAILED"}]}'},
             "could not undo it"),
            (["--alert-email", "a@example.org"], {"STACK_JSON": '{"Stacks": [{"StackStatus": "ROLLBACK_FAILED"}]}'},
             "is in ROLLBACK_FAILED"),
            (["--alert-email", "a@example.org"], {"HISTORY": "enabled"}, "cli_history is enabled"),
            (["--alert-email", "a@example.org", "--source-cidr", "203.0.113.7"], {}, "--source-cidr must be an address range"),
            (["--alert-email", "a@example.org", "--source-cidr", "office"], {}, "--source-cidr must be an address range"),
            # A transient failure must not make the stack's own provider look foreign.
            (["--alert-email", "a@example.org"],
             {"STACK_JSON": '{"Stacks": [{"StackStatus": "UPDATE_COMPLETE"}]}', "OWNED_FAILS": "yes",
              "PROVIDER": f"{IAM}oidc-provider/token.actions.githubusercontent.com"},
             "resource GitHubProvider could not be read"),
            (["--alert-email", "a@example.org"], {"STACK_JSON": '{"Stacks": [{"StackStatus": "UPDATE_IN_PROGRESS"}]}'},
             "is changing (UPDATE_IN_PROGRESS)"),
        ]
        for arguments, variables, message in cases:
            result = self.setup(*arguments, **variables)
            self.assertNotEqual(result.returncode, 0, message)
            self.assertIn(message, result.stderr)
        self.assertNotEqual(self.run_script("setup-account.sh", "--alert-email", "a@example.org").returncode, 0)
        changing = ("deploy", "delete", "create", "detach", "put")
        self.assertEqual([call for call in self.calls() if call.split()[-1:] and call.split()[2:3] and call.split()[2].startswith(changing)], [])

    def test_first_run_defaults_and_key_transfer(self):
        self.create_transfer_key()
        result = self.setup("--alert-email", "a@example.org", SOURCE_CIDR="198.51.100.0/24")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.parameters(), {
            "Environment": "dev", "Budget": "500", "DailyAlert": "25", "AlertEmail": "a@example.org", "SourceCidr": "",
            "DnsZone": "", "DnsZoneId": "", "GitHubRepository": "SchmiedmayerLab/Trove", "GitHubProviderArn": "",
            "AnomalyMonitorArn": "", "StateBucketExists": "false"})
        self.assertIn("deploy --stack-name trove-dev-account-setup", " ".join(self.calls("cloudformation deploy")))
        self.assertIn("stage 1 at 400 USD, stage 2 at 450 USD", result.stdout)
        self.assertIn("./import-credentials.sh trove-dev-aws-credentials.pem", result.stdout)
        self.assertEqual((self.work / "run/template.yaml").read_text(), merged_template())
        self.assert_secret_nowhere(result)
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(self.calls("iam delete-access-key"), [])

        imported = self.run_script("import-credentials.sh", "trove-dev-aws-credentials.pem")
        self.assertEqual(imported.returncode, 0, imported.stderr)
        self.assertEqual(imported.stdout.splitlines(), ["Environment: dev", "User: trove-dev-operator", f"Account: {ACCOUNT}",
                                                        "Stored in the Keychain as trove-dev-aws-operator-key."])
        self.assertEqual(self.leftovers(), [])
        stored = json.loads(__import__("base64").b64decode((self.work / "keychain/trove-dev-aws-operator-key").read_text()))
        self.assertEqual(stored, {"type": "trove-aws-operator", "environment": "dev", "account": ACCOUNT,
                                  "user": "trove-dev-operator", "role_arn": f"{IAM}role/trove-dev-deployer",
                                  "region": REGION, "access_key_id": "AKIAEXAMPLEEXAMPLE00", "secret_access_key": SECRET})

    def test_import_refuses_other_files_and_a_garbling_keychain(self):
        self.create_transfer_key()
        self.assertEqual(self.setup("--alert-email", "a@example.org").returncode, 0)
        garbled = self.run_script("import-credentials.sh", "trove-dev-aws-credentials.pem", KEYCHAIN_CORRUPTS="yes")
        self.assertEqual(garbled.returncode, 1)
        self.assertIn("did not return the key as it was stored", garbled.stderr)
        self.assertFalse((self.work / "keychain/trove-dev-aws-operator-key").exists())
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "other.key", "-out", "other.pem",
                        "-subj", "/CN=other", "-days", "1"], cwd=self.work / "run", check=True, capture_output=True)
        for name, content in (("foreign.pem", '{"type": "trove-aws-operator"}'), ("plain.pem", "not json")):
            cert = "other.pem"
            subprocess.run(["openssl", "smime", "-encrypt", "-aes256", "-binary", "-outform", "PEM", "-out", name, cert],
                           input=content.encode(), cwd=self.work / "run", check=True, capture_output=True)
            result = self.run_script("import-credentials.sh", name)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((self.work / "keychain/trove-dev-aws-operator-key").exists())
        self.assertEqual(self.leftovers(), [])
        self.assert_secret_nowhere(garbled)

    def test_empty_stacks_are_deleted_and_a_kept_zone_is_used_again(self):
        self.create_transfer_key()
        for status in ("ROLLBACK_COMPLETE", "REVIEW_IN_PROGRESS"):
            for name in ("aws.log", "stack-deleted", "trove-dev-aws-credentials.pem"):
                (self.work / "run" / name).unlink(missing_ok=True)
            result = self.setup("--alert-email", "a@example.org", "--dns-zone", "Trove.Example.org.",
                                STACK_JSON=json.dumps({"Stacks": [{"StackStatus": status, "Parameters": [
                                    {"ParameterKey": "Budget", "ParameterValue": "900"}]}]}),
                                STACK_OWNS="Z0KEPT", ZONES="/hostedzone/Z0KEPT", ROLES="trove-staging-deployer")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"the empty stack left in {status} is deleted first", result.stdout)
            order = [call.split()[2] for call in self.calls("cloudformation") if call.split()[2] in ("delete-stack", "deploy")]
            self.assertEqual(order, ["delete-stack", "deploy"])
            parameters = self.parameters()
            self.assertEqual((parameters["DnsZone"], parameters["DnsZoneId"], parameters["Budget"]),
                             ("trove.example.org", "Z0KEPT", "500"))
            self.assertIn("the existing zone Z0KEPT is used", result.stdout)

    def test_key_requirements_are_checked_before_the_stack_changes(self):
        self.create_transfer_key()
        stack = json.dumps({"Stacks": [{"StackStatus": "UPDATE_COMPLETE", "Parameters": [
            {"ParameterKey": "AlertEmail", "ParameterValue": "a@example.org"}]}]})
        output = self.work / "run/trove-dev-aws-credentials.pem"
        cases = [
            ({"STACK_JSON": stack, "HISTORY": "enabled"}, [], "cli_history is enabled"),
            ({"STACK_JSON": stack, "OLD_KEYS": "AKIAOLD", "HISTORY": "enabled"}, ["--new-key"], "cli_history is enabled"),
            ({"HISTORY": "enabled"}, ["--alert-email", "a@example.org"], "cli_history is enabled"),
            ({"STACK_JSON": stack}, [], "already exists; move it away first"),
            ({"STACK_JSON": stack, "OLD_KEYS": "AKIAOLD"}, ["--new-key"], "already exists; move it away first"),
            ({}, ["--alert-email", "a@example.org"], "already exists; move it away first"),
        ]
        for variables, arguments, message in cases:
            with self.subTest(message=message, arguments=arguments, keys=variables.get("OLD_KEYS")):
                (self.work / "run/aws.log").unlink(missing_ok=True)
                if "already exists" in message:
                    output.write_text("earlier file\n")
                result = self.setup(*arguments, ROLES="trove-dev-deployer" if "STACK_JSON" in variables else "",
                                    **variables)
                output.unlink(missing_ok=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn(message, result.stderr)
                self.assertNotIn("Continue?", result.stdout)
                self.assertEqual(self.calls("cloudformation deploy") + self.calls("iam create-access-key")
                                 + self.calls("iam delete-access-key"), [])
        # A link that points nowhere is not written through.
        target = self.work / "elsewhere.pem"
        output.symlink_to(target)
        linked = self.setup("--alert-email", "a@example.org")
        self.assertEqual(linked.returncode, 1)
        self.assertIn("already exists; move it away first", linked.stderr)
        self.assertFalse(target.exists())
        output.unlink()
        # With a key in place, neither is needed.
        output.write_text("earlier file\n")
        kept = self.setup(STACK_JSON=stack, OLD_KEYS="AKIAOLD", HISTORY="enabled", ROLES="trove-dev-deployer")
        self.assertEqual(kept.returncode, 0, kept.stderr)
        self.assertEqual(output.read_text(), "earlier file\n")

    @staticmethod
    def resources_of_template():
        return render({"Environment": "dev", "Budget": 500, "DailyAlert": 25, "AlertEmail": "a@example.org"})

    def test_sent_template_keeps_lists_that_cannot_be_on_one_line(self):
        self.create_transfer_key()
        template = self.work / "copy/account-setup.yaml"
        lists = """  Plain:
    Type: String
    AllowedValues:
      - one
      - two
  Mixed:
    Type: String
    AllowedValues:
      - one
      - 'two, three'
      - four
  Text:
    Type: String
    Default: |
      Values:
        - one
        - two
"""
        template.write_text(template.read_text().replace("Parameters:\n", "Parameters:\n" + lists, 1))
        result = self.setup("--alert-email", "a@example.org")
        self.assertEqual(result.returncode, 0, result.stderr)
        sent = (self.work / "run/template.yaml").read_text()
        self.assertIn("    AllowedValues: [one, two]\n", sent)
        parameters = parse(sent)["Parameters"]
        self.assertEqual(parameters["Plain"]["AllowedValues"], ["one", "two"])
        self.assertEqual(parameters["Mixed"]["AllowedValues"], ["one", "two, three", "four"])
        self.assertEqual(parameters["Text"]["Default"], "Values:\n  - one\n  - two\n")

    def test_kept_state_bucket_is_used_again(self):
        self.create_transfer_key()
        bucket = f"trove-dev-tofu-state-{ACCOUNT}"
        kept = self.setup("--alert-email", "a@example.org", BUCKETS=bucket)
        self.assertEqual(kept.returncode, 0, kept.stderr)
        self.assertEqual(self.parameters()["StateBucketExists"], "true")
        # The kept bucket gets the lifecycle rule of a bucket the stack creates, after the deployment.
        (lifecycle,) = self.calls("s3api put-bucket-lifecycle-configuration")
        self.assertIn(f"--bucket {bucket} ", lifecycle)
        rule, = json.loads(lifecycle.split("--lifecycle-configuration ", 1)[1])["Rules"]
        template, = self.resources_of_template()["StateBucket"]["Properties"]["LifecycleConfiguration"]["Rules"]
        self.assertEqual((rule["Status"], rule["NoncurrentVersionExpiration"], rule["Expiration"]["ExpiredObjectDeleteMarker"]),
                         (template["Status"], template["NoncurrentVersionExpiration"], template["ExpiredObjectDeleteMarker"]))
        order = [line.split()[1:3] for line in self.calls()
                 if line.split()[1:3] in (["cloudformation", "deploy"], ["s3api", "put-bucket-lifecycle-configuration"])]
        self.assertEqual(order, [["cloudformation", "deploy"], ["s3api", "put-bucket-lifecycle-configuration"]])
        self.assertIn(f"State bucket:           {bucket}, the existing bucket is used", kept.stdout)
        self.assertIn(f"State bucket:           {bucket}, for the OpenTofu S3 backend", kept.stdout)
        # A bucket the stack holds stays with the stack.
        (self.work / "run/trove-dev-aws-credentials.pem").unlink()
        stack = json.dumps({"Stacks": [{"StackStatus": "UPDATE_COMPLETE", "Parameters": [
            {"ParameterKey": "AlertEmail", "ParameterValue": "a@example.org"}]}]})
        (self.work / "run/aws.log").unlink()
        held = self.setup(STACK_JSON=stack, STACK_OWNS=bucket, BUCKETS=bucket, OLD_KEYS="AKIAOLD", ROLES="trove-dev-deployer")
        self.assertEqual(held.returncode, 0, held.stderr)
        self.assertEqual(self.parameters()["StateBucketExists"], "false")
        self.assertEqual(self.calls("s3api put-bucket-lifecycle-configuration"), [])
        (self.work / "run/aws.log").unlink()
        foreign = self.setup("--alert-email", "a@example.org", BUCKET_ERROR="403")
        self.assertEqual(foreign.returncode, 1)
        self.assertIn(f"Refused: reading the state bucket {bucket}", foreign.stderr)
        self.assertEqual(self.calls("cloudformation deploy"), [])

    def test_rerun_keeps_previous_values_and_resumes_on_a_higher_budget(self):
        self.create_transfer_key()
        stack = json.dumps({"Stacks": [{"StackStatus": "UPDATE_COMPLETE", "Parameters": [
            {"ParameterKey": key, "ParameterValue": value} for key, value in {
                "Budget": "500", "DailyAlert": "40", "AlertEmail": "a@example.org", "SourceCidr": "203.0.113.7/32",
                "DnsZone": "trove.example.org", "GitHubRepository": "Example/Fork"}.items()]}]})
        common = dict(STACK_JSON=stack, STACK_OWNS="Z0OWN", ZONES="/hostedzone/Z0OWN", OLD_KEYS="AKIAOLD",
                      STOPPED="trove-dev-spend-stop", CONCURRENCY="0", ROLES="trove-dev-deployer")
        same = self.setup(**common)
        self.assertEqual(same.returncode, 0, same.stderr)
        self.assertEqual(self.parameters(), {
            "Environment": "dev", "Budget": "500", "DailyAlert": "40", "AlertEmail": "a@example.org",
            "SourceCidr": "203.0.113.7/32", "DnsZone": "trove.example.org", "DnsZoneId": "",
            "GitHubRepository": "Example/Fork", "GitHubProviderArn": "", "AnomalyMonitorArn": "",
            "StateBucketExists": "false"})
        self.assertIn("THE SPEND LIMIT HAS ACTED", same.stdout)
        self.assertIn("already has an access key", same.stdout)
        self.assertEqual(self.calls("iam detach") + self.calls("lambda delete") + self.calls("iam create-access-key"), [])
        self.assertFalse((self.work / "run/trove-dev-aws-credentials.pem").exists())

        raised = self.setup("--budget", "800", "--source-cidr", "", **common)
        self.assertEqual(raised.returncode, 0, raised.stderr)
        self.assertEqual((self.parameters()["Budget"], self.parameters()["SourceCidr"]), ("800", ""))
        self.assertEqual(len(self.calls("iam detach-role-policy --role-name trove-dev-deployer")), 1)
        self.assertEqual(self.calls("lambda delete-function-concurrency"),
                         ["aws lambda delete-function-concurrency --function-name trove-dev-deploy"])
        self.assertNotIn("HAS ACTED", raised.stdout)

        other_zone = self.setup("--dns-zone", "other.example.org", **common)
        self.assertIn("cannot be changed to another one", other_zone.stderr)
        failed = self.setup(DEPLOY_FAILS="yes", **common)
        self.assertEqual(failed.returncode, 1)
        self.assertIn("The previous setup, with its spend limit of 500 USD, is still in place.", failed.stderr)
        self.assertNotIn("NOT ACTIVE", failed.stderr)
        first = self.setup("--alert-email", "a@example.org", DEPLOY_FAILS="yes")
        self.assertIn("THE SPEND LIMIT IS NOT ACTIVE.", first.stderr)
        self.assertIn("explicit deny in a service control policy", first.stderr)

    def test_new_key_replaces_the_old_one_and_cleans_up_after_a_failure(self):
        self.create_transfer_key()
        stack = json.dumps({"Stacks": [{"StackStatus": "CREATE_COMPLETE", "Parameters": [
            {"ParameterKey": "AlertEmail", "ParameterValue": "a@example.org"}]}]})
        common = dict(STACK_JSON=stack, OLD_KEYS="AKIAOLD", ROLES="trove-dev-deployer")
        rotated = self.setup("--new-key", **common)
        self.assertEqual(rotated.returncode, 0, rotated.stderr)
        self.assertEqual(self.calls("iam delete-access-key"),
                         ["aws iam delete-access-key --user-name trove-dev-operator --access-key-id AKIAOLD"])
        self.assertTrue((self.work / "run/trove-dev-aws-credentials.pem").exists())
        present = self.setup("--new-key", **common)
        self.assertIn("already exists; move it away first", present.stderr)
        self.assertEqual(len(self.calls("iam create-access-key")), 1)

        (self.work / "run/trove-dev-aws-credentials.pem").unlink()
        (self.work / "run/aws.log").unlink()
        refused = self.setup("--new-key", KEY_REFUSED="yes", **common)
        self.assertEqual(refused.returncode, 1)
        self.assertIn("Key creation failed", refused.stderr)
        self.assertEqual(self.calls("iam delete-access-key"), [])

        # Two keys after an interrupted run: the one that was never used is removed first.
        (self.work / "run/aws.log").unlink()
        two = self.setup("--new-key", **dict(common, OLD_KEYS="AKIAOLD\tAKIALEFT", USED_KEYS="AKIAOLD"))
        self.assertEqual(two.returncode, 0, two.stderr)
        self.assertIn("Deleting AKIALEFT, which was never used.", two.stdout)
        self.assertEqual([call.split()[-1] for call in self.calls("iam")
                          if call.split()[2] in ("delete-access-key", "create-access-key")], ["AKIALEFT", "json", "AKIAOLD"])
        (self.work / "run/trove-dev-aws-credentials.pem").unlink()
        (self.work / "run/aws.log").unlink()
        for used in ("", "AKIAOLD AKIALEFT"):
            unclear = self.setup("--new-key", **dict(common, OLD_KEYS="AKIAOLD\tAKIALEFT", USED_KEYS=used))
            self.assertEqual(unclear.returncode, 1)
            self.assertIn("it is not clear which one is in use", unclear.stderr)
        self.assertEqual(self.calls("iam delete-access-key") + self.calls("iam create-access-key"), [])
        (self.work / "run/aws.log").unlink()
        history = self.setup("--new-key", HISTORY="enabled", **common)
        self.assertIn("cli_history is enabled", history.stderr)
        self.assertEqual(self.calls("iam create-access-key") + self.calls("cloudformation deploy"), [])

        # openssl that cannot encrypt: the new key is deleted, the old one stays.
        stand_in(self.work / "bin", "openssl", '[ "$1" != smime ] || { cat >/dev/null; exit 1; }\n'
                 f'exec {__import__("shutil").which("openssl")} "$@"\n')
        (self.work / "run/aws.log").unlink()
        broken = self.setup("--new-key", **common)
        self.assertEqual(broken.returncode, 1)
        self.assertIn("could not be encrypted and was deleted again", broken.stderr)
        self.assertEqual(self.calls("iam delete-access-key"),
                         ["aws iam delete-access-key --user-name trove-dev-operator --access-key-id AKIAEXAMPLEEXAMPLE00"])
        self.assertFalse((self.work / "run/trove-dev-aws-credentials.pem").exists())
        self.assert_secret_nowhere(rotated, refused, broken)
        self.assertEqual(self.leftovers(), [])

    def test_rerun_without_certificate_keeps_the_key_and_creates_none(self):
        stack = json.dumps({"Stacks": [{"StackStatus": "UPDATE_COMPLETE", "Parameters": [
            {"ParameterKey": "AlertEmail", "ParameterValue": "a@example.org"}]}]})
        common = dict(STACK_JSON=stack, ROLES="trove-dev-deployer")
        kept = self.setup(OLD_KEYS="AKIAOLD", **common)
        self.assertEqual(kept.returncode, 0, kept.stderr)
        self.assertIn("Transfer key:           not given\n", kept.stdout)
        self.assertIn("already has an access key", kept.stdout)
        rotated = self.setup("--new-key", OLD_KEYS="AKIAOLD", **common)
        self.assertIn("--transfer-certificate FILE", rotated.stderr)
        (self.work / "run/aws.log").unlink()
        missing = self.setup(**common)
        self.assertEqual(missing.returncode, 1)
        self.assertIn("--transfer-certificate FILE", missing.stderr)
        self.assertNotIn("Continue?", missing.stdout)
        self.assertEqual(self.calls("cloudformation deploy") + self.calls("iam create-access-key")
                         + self.calls("iam delete-access-key"), [])
        self.assertFalse((self.work / "run/trove-dev-aws-credentials.pem").exists())

    def test_operator_wrapper_passes_secrets_through_the_environment_only(self):
        key = {"type": "trove-aws-operator", "environment": "staging", "account": ACCOUNT, "user": "trove-staging-operator",
               "role_arn": f"{IAM}role/trove-staging-deployer", "region": REGION,
               "access_key_id": "AKIAEXAMPLEEXAMPLE00", "secret_access_key": SECRET}
        (self.work / "keychain").mkdir()
        (self.work / "keychain/trove-staging-aws-operator-key").write_text(
            __import__("base64").b64encode(json.dumps(key).encode()).decode())
        stand_in(self.work / "bin", "aws", 'echo "$*" >> "$RUN/arguments"\n'
                 'echo "key=$AWS_ACCESS_KEY_ID secret=$AWS_SECRET_ACCESS_KEY token=${AWS_SESSION_TOKEN:-none} '
                 'config=$AWS_CONFIG_FILE shared=$AWS_SHARED_CREDENTIALS_FILE profile=${AWS_PROFILE:-none} '
                 'endpoint=${AWS_ENDPOINT_URL:-none}${AWS_ENDPOINT_URL_STS:-none} bundle=$AWS_CA_BUNDLE" >> "$RUN/seen"\n'
                 'printf "ASIATEMPORARY\\ttemporary/secret+1=x\\tsession/token+with=characters\\n"\n')
        show = ("import json, os; print(json.dumps({k: v for k, v in os.environ.items() "
                "if k.startswith(('AWS_', 'TROVE_'))}))")
        inherited = dict(TROVE_ENVIRONMENT="staging", AWS_PROFILE="personal", AWS_ACCESS_KEY_ID="inherited",
                         AWS_SECRET_ACCESS_KEY="inherited", AWS_ENDPOINT_URL="https://example.org",
                         AWS_ENDPOINT_URL_STS="https://example.org", AWS_ROLE_ARN="arn:other", AWS_CA_BUNDLE="/etc/bundle.pem")
        result = self.run_script("aws-operator.sh", sys.executable, "-c", show, **inherited)
        self.assertEqual(result.stderr, "")
        self.assertEqual(json.loads(result.stdout), {
            "AWS_ACCESS_KEY_ID": "ASIATEMPORARY", "AWS_SECRET_ACCESS_KEY": "temporary/secret+1=x",
            "AWS_SESSION_TOKEN": "session/token+with=characters", "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION,
            "AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null", "AWS_PAGER": "",
            "AWS_CA_BUNDLE": "/etc/bundle.pem", "TROVE_ENVIRONMENT": "staging"})
        self.assertEqual((self.work / "run/arguments").read_text().strip(),
                         f"sts assume-role --region {REGION} --role-arn {key['role_arn']} "
                         "--role-session-name trove-staging-operator --duration-seconds 3600 "
                         "--query Credentials.[AccessKeyId, SecretAccessKey, SessionToken] --output text")
        self.assertEqual((self.work / "run/seen").read_text().strip(),
                         f"key={key['access_key_id']} secret={SECRET} token=none config=/dev/null shared=/dev/null "
                         "profile=none endpoint=nonenone bundle=/etc/bundle.pem")
        self.assertEqual(self.leftovers(), [])
        missing = self.run_script("aws-operator.sh", "true", TROVE_ENVIRONMENT="dev")
        self.assertEqual(missing.returncode, 1)
        self.assertIn("holds no trove-dev-aws-operator-key", missing.stderr)


if __name__ == "__main__":
    unittest.main()
