#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variable "identity_provider" {
  description = "OpenID Connect identity provider for researcher sign-in, as described in TroveInfrastructure/README.md under Identity Provider. The value of identity_claim becomes the Keycloak username, which the server reads for team invitations from the preferred_username claim of researcher tokens. Null keeps local accounts."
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
