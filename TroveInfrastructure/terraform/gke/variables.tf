#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variable "project_id" {
  description = "GCP project ID"
  type        = string
  default     = "trove-dev"
}

variable "region" {
  description = "GCP region for all resources"
  type        = string
  default     = "us-west1"
}

variable "cluster_name" {
  description = "Name of the GKE cluster"
  type        = string
  default     = "trove-dev"
}

variable "zone" {
  description = "GCP zone for the GKE cluster"
  type        = string
  default     = "us-west1-a"
}

variable "domain" {
  description = "Domain for the platform (used in output instructions)"
  type        = string
  default     = "console.troveplatform.org"
}

variable "authorized_networks" {
  description = "CIDRs allowed to reach the GKE control plane"
  type = list(object({
    display_name = string
    cidr_block   = string
  }))
  default = [
    {
      display_name = "all"
      cidr_block   = "0.0.0.0/0"
    }
  ]
}

variable "identity_provider" {
  description = "OpenID Connect identity provider for researcher sign-in, as described in TroveInfrastructure/README.md under Identity Provider. Null keeps local accounts. The identity-provider module validates it."
  type = object({
    alias             = string
    display_name      = string
    issuer            = string
    authorization_url = string
    token_url         = string
    jwks_url          = string
    user_info_url     = string
    client_id         = string
    scopes            = list(string)
    identity_claim    = string
    administrators    = list(string)
  })
  default = null
}

variable "initial_teams" {
  description = "Teams that the server creates at the first start after they are listed, each with the identities of its first administrators, as described in TroveServer/README.md under Teams and Study Grants and in AWS.md under Initial Teams. The identity-provider module validates it."
  type = list(object({
    name           = string
    administrators = list(string)
  }))
  default  = []
  nullable = false
}

variable "inference_provider" {
  description = "The deployment's inference provider, as described in TroveServer/README.md under Inference Provider: base_url of an OpenAI-compatible Responses API, the model, the data handling policy that teams review, and optionally the generation, the daily token allowances and the provider's address ranges. The initial teams use it through the platform default. Null configures no provider. The inference-provider module validates it."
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
    condition     = var.inference_provider == null || length(var.initial_teams) > 0
    error_message = "The inference provider serves the initial teams; list at least one in initial_teams."
  }
}

variable "directory" {
  description = "LDAP directory that completes and checks identities in the invitation form, as described in TroveInfrastructure/README.md under Directory Lookup. The directory module validates it. The bind password is written to the Secret Manager secret directory-credentials, never here. Null turns the lookup off."
  type = object({
    url                = string
    bind_dn            = string
    search_base        = string
    identity_attribute = optional(string, "uid")
    name_attribute     = optional(string, "displayName")
    email_attribute    = optional(string, "mail")
    object_class       = optional(string, "person")
    result_fields      = optional(list(string), [])
  })
  default = null
}
