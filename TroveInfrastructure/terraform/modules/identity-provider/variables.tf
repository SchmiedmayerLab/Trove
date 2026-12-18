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

variable "initial_teams" {
  description = "Teams that the server creates at the first start after they are listed, each with the identities of its first administrators, as described in TroveServer/README.md under Teams and Study Grants. With an identity provider the identities are values of its identity_claim; without one they are email addresses. Each listed identity receives a pending administrator invitation. Empty names no team."
  type = list(object({
    name           = string
    administrators = list(string)
  }))
  default  = []
  nullable = false

  validation {
    condition     = length(var.initial_teams) <= 50
    error_message = "At most 50 initial teams are listed."
  }

  # The rules of TeamSettings.name in the server, which checks the list again at start and decides. OpenTofu holds
  # strings in Unicode NFC, and regexall(".") counts their scalars, as the server counts a name after NFC. The class
  # refuses categories C and Z apart from the space, the slash, and the default ignorable code points outside C and Z:
  # U+034F, the Hangul fillers, U+17B4 and U+17B5, the Mongolian variation selectors, the variation selectors and the
  # tag block. A character that a newer Unicode version than OpenTofu's assigns or marks default ignorable can pass
  # here and stop the server at start.
  validation {
    condition = alltrue([
      for team in var.initial_teams :
      length(regexall("(?s).", team.name)) >= 1 && length(regexall("(?s).", team.name)) <= 100 &&
      trimspace(team.name) == team.name && !strcontains(team.name, "  ") &&
      can(regex("^(?:[^\\p{C}\\p{Z}/\\x{034F}\\x{115F}\\x{1160}\\x{17B4}\\x{17B5}\\x{180B}-\\x{180F}\\x{3164}\\x{FE00}-\\x{FE0F}\\x{FFA0}\\x{E0000}-\\x{E0FFF}]| )+$", team.name))
    ])
    error_message = "Each initial team name has 1 to 100 Unicode scalars, single spaces, no surrounding spaces, no slash, and no control, format, invisible or other space characters."
  }

  validation {
    condition     = length(distinct([for team in var.initial_teams : team.name])) == length(var.initial_teams)
    error_message = "Each initial team has its own name."
  }

  # Identities are ASCII and compared in lowercase, as the server compares invitations.
  validation {
    condition = alltrue([
      for team in var.initial_teams :
      length(team.administrators) >= 1 && length(team.administrators) <= 20 &&
      length(distinct([for identity in team.administrators : lower(identity)])) == length(team.administrators) &&
      alltrue([for identity in team.administrators : can(regex("^[!-~]{1,255}$", identity))])
    ])
    error_message = "Each initial team lists 1 to 20 distinct administrators, each of printable ASCII characters without spaces."
  }

  validation {
    condition = var.identity_provider != null || alltrue([
      for team in var.initial_teams : alltrue([
        for identity in team.administrators : can(regex("^[^@]{1,64}@[^@]+$", identity)) && length(identity) <= 254
      ])
    ])
    error_message = "Without an identity provider the administrators of initial teams are email addresses."
  }
}
