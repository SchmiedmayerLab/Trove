#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variable "region" {
  description = "AWS region of the cluster and the state bucket."
  type        = string
  default     = "us-west-2"
}

variable "state_bucket" {
  description = "State bucket of the account setup, trove-<environment>-tofu-state-<account id>."
  type        = string
}

variable "infrastructure_state_key" {
  description = "State key of the ../aws configuration in the state bucket."
  type        = string
  default     = "aws/terraform.tfstate"
}

variable "overlay" {
  description = "AWS overlay for the infrastructure and apps Applications: aws-dev (development sizing) or aws."
  type        = string
  default     = "aws-dev"

  validation {
    condition     = contains(["aws", "aws-dev"], var.overlay)
    error_message = "The overlay is aws or aws-dev."
  }
}

variable "initial_revision" {
  description = "Commit that root-aws starts from. Used only when the root is created; a deployment sets the revision afterwards."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.initial_revision))
    error_message = "The initial revision is a full 40-character lowercase commit hash."
  }
}

variable "kubernetes_api_url" {
  description = "API address to use instead of the cluster endpoint, such as https://127.0.0.1:8443 for the port forward of the production API setting."
  type        = string
  default     = null

  validation {
    condition     = var.kubernetes_api_url == null || can(regex("^https://", var.kubernetes_api_url))
    error_message = "The API address starts with https://."
  }
}

variable "identity_provider" {
  description = "OpenID Connect identity provider for researcher sign-in, as described in AWS.md under Identity Provider. The value of identity_claim becomes the Keycloak username, which the server reads for team invitations from the preferred_username claim of researcher tokens. Null keeps local accounts."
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

  # The realm import substitutes $(...) in the settings, and Keycloak resolves ${...}.
  validation {
    condition = var.identity_provider == null || alltrue([
      for value in flatten(values(var.identity_provider)) : !strcontains(value, "$(") && !strcontains(value, "$${")
    ])
    error_message = "No identity provider value contains $( or $${."
  }

  validation {
    condition     = var.identity_provider == null || can(regex("^[a-z][a-z0-9-]{0,39}$", var.identity_provider.alias))
    error_message = "The identity provider alias starts with a lowercase letter and has at most 40 lowercase letters, digits and hyphens."
  }

  validation {
    condition = var.identity_provider == null || alltrue([
      for url in [var.identity_provider.issuer, var.identity_provider.authorization_url, var.identity_provider.token_url, var.identity_provider.jwks_url, var.identity_provider.user_info_url] :
      can(regex("^https://[^[:space:][:cntrl:]\"\\\\]+$", url))
    ])
    error_message = "The issuer and the endpoints of the identity provider are https:// addresses."
  }

  validation {
    condition = var.identity_provider == null || alltrue([
      for value in concat([var.identity_provider.display_name, var.identity_provider.client_id], var.identity_provider.administrators) :
      can(regex("^[^[:cntrl:]\"\\\\]+$", value)) && trimspace(value) == value
    ])
    error_message = "The display name, client identifier and administrators are non-empty, without surrounding spaces, quotes, backslashes or control characters."
  }

  validation {
    condition = var.identity_provider == null || (
      contains(var.identity_provider.scopes, "openid") &&
      alltrue([for scope in var.identity_provider.scopes : can(regex("^[!#-\\[\\]-~]+$", scope))])
    )
    error_message = "The scopes include openid and are scope tokens without spaces."
  }

  validation {
    condition     = var.identity_provider == null || can(regex("^[A-Za-z_][A-Za-z0-9_:-]*$", var.identity_provider.identity_claim))
    error_message = "The identity claim is a top-level claim name of letters, digits, underscores, colons and hyphens."
  }

  # These standard claims of OpenID Connect describe the account holder's profile, which the account holder can often
  # edit at the provider, so none of them names an account; the server refuses the same claims for
  # KEYCLOAK_IDENTITY_CLAIM. The standard claim preferred_username is allowed.
  validation {
    condition = var.identity_provider == null || !contains([
      "email", "email_verified", "name", "given_name", "family_name", "middle_name", "nickname", "profile", "picture",
      "website", "gender", "birthdate", "zoneinfo", "locale", "phone_number", "phone_number_verified", "address", "updated_at",
    ], var.identity_provider.identity_claim)
    error_message = "The identity claim is not an editable standard claim, such as email, name, nickname, locale or phone_number."
  }

  validation {
    condition     = var.identity_provider == null || length(var.identity_provider.administrators) > 0
    error_message = "The identity provider lists at least one administrator."
  }
}

variable "team_invitation_domains" {
  description = "Email domains that team invitations may name, as described in AWS.md under Team Invitations. When empty, an invited value with @ must be the identity of a person who has signed in before."
  type        = list(string)
  default     = []

  validation {
    condition = length(var.team_invitation_domains) <= 64 && alltrue([
      for domain in var.team_invitation_domains :
      length(domain) <= 253 && can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$", domain))
    ])
    error_message = "The team invitation domains are at most 64 lowercase domain names with at least two labels, such as example.edu."
  }
}
