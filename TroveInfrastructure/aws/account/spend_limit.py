# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Suspends what costs money in the account when the monthly budget is nearly used.

Triggered by AWS Budgets through two SNS topics, one per stage, in the region
the function runs in.

Stage 1 attaches the stop policy to the provisioning role, sets the reserved
concurrency of the deploy function to zero, sets every EKS managed
node group and every other Auto Scaling group to zero, and stops the remaining
running EC2 instances. Stage 2 does the same and then deletes NAT gateways,
load balancers and interface VPC endpoints and releases Elastic IPs that are
not associated. Clusters, volumes, snapshots, buckets, secrets and hosted zones
are never deleted.

Every action is safe to repeat. A failure is logged and the remaining resources
are still handled. A node group that is being created or updated refuses a
change, so failed node groups are tried again until shortly before the timeout.
Every run sends a summary to the report topic. A run with failures ends with an
error, which makes Lambda repeat it twice; AWS Budgets itself notifies only
once per threshold.

For a rehearsal, invoke the function with {"stage": 2, "dry_run": true}.
"""

import json
import os
import time

import boto3

ROLE = os.environ.get("DEPLOYER_ROLE", "")
STOP_POLICY = os.environ.get("STOP_POLICY_ARN", "")
STAGE_TOPICS = {os.environ.get("STAGE_1_TOPIC", ""): 1, os.environ.get("STAGE_2_TOPIC", ""): 2}
REPORT_TOPIC = os.environ.get("REPORT_TOPIC", "")
DEPLOY_FUNCTION = os.environ.get("DEPLOY_FUNCTION", "")
NAME = os.environ.get("AWS_LAMBDA_FUNCTION_NAME", "spend limit")
# Addresses of a deleted NAT gateway or load balancer become free a few minutes later.
ADDRESS_WAIT_SECONDS = 300
NODE_GROUP = "scale node group "
RETRY_SECONDS = 30
RESERVE_SECONDS = 60


class Run:
    def __init__(self, dry_run, context):
        self.dry_run = dry_run
        self.context = context
        self.done = []
        self.failed = []
        self.skipped = []
        self.managed_groups = set()

    def time_left(self):
        return self.context.get_remaining_time_in_millis() / 1000 if self.context else 0

    def step(self, function):
        try:
            function(self)
        except Exception as error:  # A failed listing must not skip the other steps.
            self.fail(function.__name__, error)

    def fail(self, label, error):
        print(f"FAILED: {label}: {error}")
        if label not in self.failed:
            self.failed.append(label)

    def act(self, label, call, **arguments):
        if self.dry_run:
            print(f"Would {label}.")
            return
        try:
            call(**arguments)
        except Exception as error:  # Keep going; the other resources still matter.
            self.fail(label, error)
        else:
            print(f"Done: {label}.")
            self.done.append(label)


def _all(client, operation, key, **arguments):
    for page in client.get_paginator(operation).paginate(**arguments):
        yield from page[key]


def _has_tag(resource, key):
    return any(tag["Key"] == key for tag in resource.get("Tags", []))


def block_deployments(run):
    run.act(
        f"attach the stop policy to role {ROLE}",
        boto3.client("iam").attach_role_policy,
        RoleName=ROLE,
        PolicyArn=STOP_POLICY,
    )


def block_deploy_function(run):
    label = f"block invocations of function {DEPLOY_FUNCTION}"
    if run.dry_run:
        print(f"Would {label}.")
        return
    try:
        boto3.client("lambda").put_function_concurrency(
            FunctionName=DEPLOY_FUNCTION, ReservedConcurrentExecutions=0)
    except Exception as error:
        # The function exists only once OpenTofu has created it.
        if getattr(error, "response", {}).get("Error", {}).get("Code") == "ResourceNotFoundException":
            print(f"The function {DEPLOY_FUNCTION} is not present.")
            run.skipped.append(f"the function {DEPLOY_FUNCTION} is not present")
        else:
            run.fail(label, error)
        return
    print(f"Done: {label}.")
    run.done.append(label)


def scale_node_groups(run):
    eks = boto3.client("eks")
    for cluster in _all(eks, "list_clusters", "clusters"):
        for name in _all(eks, "list_nodegroups", "nodegroups", clusterName=cluster):
            label = f"{NODE_GROUP}{cluster}/{name} to zero"
            try:
                group = eks.describe_nodegroup(clusterName=cluster, nodegroupName=name)["nodegroup"]
                scaling = group["scalingConfig"]
            except Exception as error:
                run.fail(label, error)
                continue
            run.managed_groups.update(
                entry["name"] for entry in group.get("resources", {}).get("autoScalingGroups", []))
            if scaling["minSize"] == 0 and scaling["desiredSize"] == 0:
                continue
            run.act(
                label,
                eks.update_nodegroup_config,
                clusterName=cluster,
                nodegroupName=name,
                scalingConfig={"minSize": 0, "desiredSize": 0, "maxSize": scaling["maxSize"]},
            )


def scale_groups(run):
    autoscaling = boto3.client("autoscaling")
    for group in _all(autoscaling, "describe_auto_scaling_groups", "AutoScalingGroups"):
        name = group["AutoScalingGroupName"]
        # Groups of managed node groups are scaled through EKS, which would undo a direct change.
        if name in run.managed_groups:
            continue
        if group["MinSize"] == 0 and group["DesiredCapacity"] == 0:
            continue
        run.act(
            f"scale Auto Scaling group {name} to zero",
            autoscaling.update_auto_scaling_group,
            AutoScalingGroupName=name,
            MinSize=0,
            DesiredCapacity=0,
        )


def stop_instances(run):
    ec2 = boto3.client("ec2")
    running = [{"Name": "instance-state-name", "Values": ["pending", "running"]}]
    for reservation in _all(ec2, "describe_instances", "Reservations", Filters=running):
        for instance in reservation["Instances"]:
            # Instances of an Auto Scaling group end with their group.
            if _has_tag(instance, "aws:autoscaling:groupName"):
                continue
            identifier = instance["InstanceId"]
            run.act(f"stop instance {identifier}", ec2.stop_instances, InstanceIds=[identifier])


def delete_nat_gateways(run):
    ec2 = boto3.client("ec2")
    present = [{"Name": "state", "Values": ["pending", "available"]}]
    for gateway in _all(ec2, "describe_nat_gateways", "NatGateways", Filter=present):
        identifier = gateway["NatGatewayId"]
        run.act(f"delete NAT gateway {identifier}", ec2.delete_nat_gateway, NatGatewayId=identifier)


def delete_load_balancers(run):
    current = boto3.client("elbv2")
    for balancer in _all(current, "describe_load_balancers", "LoadBalancers"):
        run.act(
            f"delete load balancer {balancer['LoadBalancerName']}",
            current.delete_load_balancer,
            LoadBalancerArn=balancer["LoadBalancerArn"],
        )
    classic = boto3.client("elb")
    for balancer in _all(classic, "describe_load_balancers", "LoadBalancerDescriptions"):
        name = balancer["LoadBalancerName"]
        run.act(f"delete classic load balancer {name}", classic.delete_load_balancer, LoadBalancerName=name)


def _delete_endpoint(ec2, identifier):
    # This call reports a refusal in its result.
    unsuccessful = ec2.delete_vpc_endpoints(VpcEndpointIds=[identifier]).get("Unsuccessful")
    if unsuccessful:
        raise RuntimeError(unsuccessful[0].get("Error", {}).get("Message", "not deleted"))


def delete_interface_endpoints(run):
    ec2 = boto3.client("ec2")
    interface = [{"Name": "vpc-endpoint-type", "Values": ["Interface"]}]
    for endpoint in _all(ec2, "describe_vpc_endpoints", "VpcEndpoints", Filters=interface):
        if endpoint.get("State", "").lower() in ("deleting", "deleted"):
            continue
        identifier = endpoint["VpcEndpointId"]
        run.act(f"delete VPC endpoint {identifier}", _delete_endpoint, ec2=ec2, identifier=identifier)


def release_addresses(run):
    ec2 = boto3.client("ec2")
    # Wait only when this run deleted something whose addresses are about to become free.
    deleted = any(label.startswith("delete ") for label in run.done)
    deadline = time.monotonic() + (ADDRESS_WAIT_SECONDS if deleted else 0)
    while True:
        attached = 0
        for address in ec2.describe_addresses()["Addresses"]:
            identifier = address.get("AllocationId", address.get("PublicIp"))
            if "AssociationId" not in address:
                run.act(f"release address {identifier}", ec2.release_address, AllocationId=identifier)
            elif "InstanceId" not in address:
                attached += 1
        if not attached or time.monotonic() >= deadline:
            break
        time.sleep(15)
    if attached:
        print(f"{attached} addresses are attached to a network interface and were kept.")


def retry_node_groups(run):
    while (any(label.startswith(NODE_GROUP) for label in run.failed)
           and run.time_left() > RESERVE_SECONDS + RETRY_SECONDS):
        time.sleep(RETRY_SECONDS)
        run.failed = [label for label in run.failed if not label.startswith(NODE_GROUP)]
        run.step(scale_node_groups)


def report(stage, run):
    state = "incomplete" if run.failed else "completed"
    lines = [f"Stage {stage} of the spend limit in {os.environ.get('AWS_REGION')} is {state}."]
    lines += [f"FAILED: {label}" for label in run.failed] + [f"Done: {label}" for label in run.done]
    lines += [f"Skipped: {label}" for label in run.skipped]
    if run.failed:
        lines.append("The run is repeated twice. Check what is still running if a later report is incomplete too.")
    try:
        boto3.client("sns").publish(
            TopicArn=REPORT_TOPIC, Subject=f"{NAME}: stage {stage} {state}"[:100], Message="\n".join(lines))
    except Exception as error:
        run.fail("send the report", error)


STAGE_1 = [block_deployments, block_deploy_function, scale_node_groups, scale_groups, stop_instances]
STAGE_2 = STAGE_1 + [delete_nat_gateways, delete_load_balancers, delete_interface_endpoints, release_addresses]


def _stage(event):
    if "stage" in event:
        return event["stage"]
    try:
        return STAGE_TOPICS.get(event["Records"][0]["Sns"]["TopicArn"])
    except (KeyError, IndexError, TypeError):
        return None


def handler(event, context):
    stage = _stage(event)
    if stage not in (1, 2):
        print("Ignored an event that names no stage.")
        return None
    run = Run(bool(event.get("dry_run")), context)
    print(f"Stage {stage}{' (dry run)' if run.dry_run else ''} in {os.environ.get('AWS_REGION')}.")
    for step in STAGE_2 if stage == 2 else STAGE_1:
        run.step(step)
    retry_node_groups(run)
    if not run.dry_run:
        report(stage, run)
    summary = {"stage": stage, "dry_run": run.dry_run, "done": run.done, "failed": run.failed}
    print(json.dumps(summary))
    if run.failed:
        raise RuntimeError(f"not completed: {', '.join(run.failed)}")
    return summary
