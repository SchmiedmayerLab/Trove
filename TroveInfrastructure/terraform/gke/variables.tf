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
  description = "OpenID Connect identity provider for researcher sign-in, as described in TroveServer/README.md under Teams and Study Grants and in AWS.md under Initial Teams. Null keeps local accounts. The identity-provider module validates it."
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
  description = "Teams that the server creates at the first start after they are listed, each with the identities of its first administrators, as described in TroveInfrastructure/README.md under Identity Provider. The identity-provider module validates it."
  type = list(object({
    name           = string
    administrators = list(string)
  }))
  default  = []
  nullable = false
}
