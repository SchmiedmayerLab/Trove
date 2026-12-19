#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variable "inference_provider" {
  description = "The deployment's inference provider, as described in TroveServer/README.md under Inference Provider: an OpenAI-compatible Responses endpoint at base_url, the model that hosted authoring uses, and the data handling policy that teams review. Changing the endpoint, model or policy requires the next generation. egress_cidrs lists the provider's address ranges, which the server's NetworkPolicy admits instead of every public address. Null configures no provider."
  type = object({
    base_url             = string
    model                = string
    data_handling_policy = string
    generation           = optional(number, 1)
    daily_input_tokens   = optional(number, 5000000)
    daily_output_tokens  = optional(number, 1000000)
    egress_cidrs         = optional(list(string))
  })
  default = null

  validation {
    condition = var.inference_provider == null || (
      can(regex("^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%!$&'()*+,;=:@-]+)*$", var.inference_provider.base_url))
    )
    error_message = "The base URL is an https URL without user information, query, fragment or trailing slash, such as https://gateway.example.edu/v1."
  }

  validation {
    condition = var.inference_provider == null || (
      tonumber(coalesce(regex("^https://[^/:]+(?::([0-9]+))?", var.inference_provider.base_url)[0], "443")) >= 1 &&
      tonumber(coalesce(regex("^https://[^/:]+(?::([0-9]+))?", var.inference_provider.base_url)[0], "443")) <= 65535
    )
    error_message = "The base URL's port is from 1 to 65535."
  }

  validation {
    condition = var.inference_provider == null || try(
      length(var.inference_provider.egress_cidrs) >= 1 && length(var.inference_provider.egress_cidrs) <= 50 &&
      alltrue([for range in var.inference_provider.egress_cidrs : can(cidrhost(range, 0)) && cidrsubnet(range, 0, 0) == range && !endswith(range, "/0")]),
      var.inference_provider.egress_cidrs == null
    )
    error_message = "The provider's address ranges are 1 to 50 CIDR blocks in canonical form with a prefix length above 0, such as 192.0.2.0/24; leave egress_cidrs unset to admit every public address."
  }

  validation {
    condition     = var.inference_provider == null || can(regex("^[!-~]{1,120}$", var.inference_provider.model))
    error_message = "The model identifier has 1 to 120 printable ASCII characters without spaces."
  }

  validation {
    condition = var.inference_provider == null || (
      length(var.inference_provider.data_handling_policy) >= 1 &&
      # The server counts UTF-8 bytes; a character outside ASCII counts here as four.
      length(var.inference_provider.data_handling_policy) + 3 * length(regexall("[^\\x00-\\x7F]", var.inference_provider.data_handling_policy)) <= 1024 &&
      !can(regex("\\p{Cc}", var.inference_provider.data_handling_policy))
    )
    error_message = "The data handling policy has 1 to 1024 bytes in UTF-8 and no control characters."
  }

  validation {
    condition = var.inference_provider == null || alltrue([
      for value in [var.inference_provider.generation, var.inference_provider.daily_input_tokens, var.inference_provider.daily_output_tokens] :
      floor(value) == value && value >= 1 && value <= 2147483647
    ])
    error_message = "The generation and the daily token allowances are whole numbers from 1 to 2147483647."
  }
}

variable "team_names" {
  description = "Names of the initial teams, which may use the provider through the platform default."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "platform_vault" {
  description = "Secret store of the platform credentials: aws with the region, account and secret name prefix, or google with the project number and secret ID."
  type = object({
    aws = optional(object({
      region     = string
      account_id = string
      namespace  = string
    }))
    google = optional(object({
      project_number = number
      secret_id      = string
    }))
  })

  validation {
    condition     = (var.platform_vault.aws == null) != (var.platform_vault.google == null)
    error_message = "The platform vault is either an AWS or a Google secret store."
  }
}

variable "credential_source" {
  description = "Secret that holds the provider's key, as the server reads INFERENCE_CREDENTIAL_SOURCE."
  type        = string
  default     = ""
  nullable    = false
}
