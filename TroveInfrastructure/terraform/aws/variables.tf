#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variable "environment" {
  description = "Environment name. Every name starts with trove-<environment>-, matching the account setup."
  type        = string
  default     = "dev"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,15}$", var.environment))
    error_message = "The environment is 2 to 16 lowercase letters and digits, starting with a letter."
  }
}

variable "runtime_enabled" {
  description = "Provision the replaceable AWS runtime. Disable only after applying the runtime access fence and removing the cluster-root resources."
  type        = bool
  default     = true
  nullable    = false

  validation {
    condition     = var.runtime_enabled || var.runtime_access_fenced
    error_message = "Disabling the runtime requires runtime_access_fenced to be true."
  }
}

variable "runtime_access_fenced" {
  description = "Withhold the public DNS record and deployment-function cluster access, restrict artifact and backup bucket writes to the provisioning role, and close recovery journal workload access."
  type        = bool
  default     = false
  nullable    = false
}

variable "recovery_policy" {
  description = "Application recovery policy. Bounded recovery uses a positive whole number of days for the database recovery window. Disposable development omits the managed backup workloads. Changing the policy keeps the existing storage and key resources."
  type = object({
    mode        = string
    window_days = optional(number)
  })
  default  = { mode = "bounded", window_days = 14 }
  nullable = false

  validation {
    condition = try(
      var.recovery_policy.mode == "bounded" ? (
        var.recovery_policy.window_days > 0 && floor(var.recovery_policy.window_days) == var.recovery_policy.window_days
        ) : (
        var.recovery_policy.mode == "disposable" && var.environment == "dev" && var.recovery_policy.window_days == null
      ), false
    )
    error_message = "Bounded recovery requires a positive whole number of days. Disposable recovery is available only in dev and has no recovery window."
  }
}

# This candidate binding is for isolated qualification only. The operator
# refuses a bound journal until independently verified activation is supported.
variable "recovery_journal_binding" {
  description = "Exact journal namespace for bounded development qualification. Null keeps every workload excluded."
  type = object({
    environment_id     = string
    dataset_generation = string
  })
  default = null

  validation {
    condition = var.recovery_journal_binding == null ? true : (
      var.environment == "dev" && var.recovery_policy.mode == "bounded" &&
      alltrue([
        for value in [var.recovery_journal_binding.environment_id, var.recovery_journal_binding.dataset_generation] :
        can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", value))
      ])
    )
    error_message = "A journal binding requires two canonical lowercase UUIDs and bounded development recovery."
  }
}

variable "archive_generation" {
  description = "Persistent archive generation approved in a separate bounded dev recovery transition. Null preserves legacy names."
  type        = string
  default     = null

  validation {
    condition = var.archive_generation == null ? true : (
      var.environment == "dev" && var.recovery_policy.mode == "bounded" &&
      can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.archive_generation))
    )
    error_message = "An archive generation requires a canonical lowercase UUID and bounded dev recovery."
  }
}

variable "region" {
  description = "AWS region of every resource. The account setup permits one region."
  type        = string
  default     = "us-west-2"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. CloudNativePG image volumes need 1.35 or later."
  type        = string
  default     = "1.35"

  validation {
    condition = (
      can(regex("^1\\.[0-9]+$", var.kubernetes_version)) &&
      try(tonumber(split(".", var.kubernetes_version)[1]) >= 35, false)
    )
    error_message = "The Kubernetes version is 1.35 or later, written as major.minor."
  }
}

variable "api_access" {
  description = "Kubernetes API endpoint access: development (private, plus a public endpoint for listed addresses) or production (private only, reached through a Session Manager instance)."
  type        = string
  default     = "development"

  validation {
    condition     = contains(["development", "production"], var.api_access)
    error_message = "The API access is development or production."
  }
}

variable "api_allowed_cidrs" {
  description = "IPv4 ranges that reach the public Kubernetes API endpoint in the development setting."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.api_allowed_cidrs : can(cidrnetmask(cidr)) && try(tonumber(split("/", cidr)[1]) >= 8, false)])
    error_message = "Each entry is an IPv4 CIDR block with a prefix of /8 or longer."
  }

  validation {
    condition     = var.api_access != "development" || length(var.api_allowed_cidrs) > 0
    error_message = "The development setting needs at least one allowed CIDR block."
  }
}

variable "dns_zone_name" {
  description = "Name of the existing public Route 53 hosted zone that the account setup created."
  type        = string
}

variable "hostname" {
  description = "Deployment hostname in that zone. Defaults to <environment>.<dns_zone_name>."
  type        = string
  default     = null

  validation {
    condition = var.hostname == null ? true : (
      var.environment != "tlsrehearsal" && !startswith(lower(var.hostname), "tlsrehearsal.")
    )
    error_message = "The disposable tlsrehearsal environment requires its default hostname. Other environments cannot use that hostname."
  }

  validation {
    condition     = var.hostname == null || var.hostname == "" || try(endswith(trimsuffix(lower(var.hostname), "."), ".${trimsuffix(lower(var.dns_zone_name), ".")}"), false)
    error_message = "The hostname must be a name inside the hosted zone."
  }
}

variable "secret_recovery_window_days" {
  description = "Days Secrets Manager keeps a deleted secret recoverable. Defaults to 0 for the dev environment and 7 otherwise. Managed secret containers are protected from accidental destroy."
  type        = number
  default     = null

  validation {
    condition     = var.secret_recovery_window_days == null || try(var.secret_recovery_window_days == 0 || (var.secret_recovery_window_days >= 7 && var.secret_recovery_window_days <= 30), false)
    error_message = "The recovery window is 0 or 7 to 30 days."
  }
}

variable "certificate_secret_arn" {
  description = "Exact ARN of the independently provisioned TLS certificate store. Null only for tlsrehearsal."
  type        = string
  default     = null

  validation {
    condition = var.environment == "tlsrehearsal" ? var.certificate_secret_arn == null : (
      can(regex("^arn:aws:secretsmanager:${var.region}:[0-9]{12}:secret:tls-certificate-[A-Za-z0-9]{6}$", var.certificate_secret_arn))
    )
    error_message = "Trusted environments require an exact certificate store ARN in the configured region; tlsrehearsal must omit it."
  }
}

variable "certificate_publisher_generation" {
  description = "Independently allocated certificate generation for this EKS runtime. Allocate a fresh generation for each replacement. Omit only in tlsrehearsal."
  type        = string
  default     = null

  validation {
    condition = var.environment == "tlsrehearsal" ? var.certificate_publisher_generation == null : try(
      can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$", var.certificate_publisher_generation)) &&
      lower(var.certificate_publisher_generation) != "disabled", false
    )
    error_message = "Trusted infrastructure requires a fresh, independently allocated certificate publisher generation; tlsrehearsal must omit it."
  }
}
