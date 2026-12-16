#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

locals {
  hostname = lower(coalesce(var.hostname, "${var.environment}.${var.dns_zone_name}"))
}

# The account setup owns the zone; this configuration only changes records in it.
data "aws_route53_zone" "this" {
  name         = var.dns_zone_name
  private_zone = false
}

resource "aws_route53_record" "hostname" {
  zone_id = data.aws_route53_zone.this.zone_id
  name    = local.hostname
  type    = "A"
  ttl     = 300
  records = aws_eip.load_balancer[*].public_ip

  lifecycle {
    precondition {
      condition     = endswith(local.hostname, ".${trimsuffix(lower(var.dns_zone_name), ".")}")
      error_message = "The hostname must be a name inside the hosted zone."
    }
  }
}
