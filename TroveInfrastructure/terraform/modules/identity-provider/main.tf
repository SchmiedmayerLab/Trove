#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Settings of the researcher realm trove-researchers for sign-in through
# var.identity_provider. The realm import reads them from its environment
# (infrastructure/components/identity-provider); without an identity provider
# the researcher realm keeps its local accounts. Every deployment renders them
# here: ../../aws-cluster applies them as site values, and ../../gke outputs
# them for its overlay.

terraform {
  required_version = ">= 1.10"
}

locals {
  identity_provider = var.identity_provider
  configured        = local.identity_provider != null

  researcher_sign_in_flow = "trove-researcher-sign-in"
  first_sign_in_flow      = "trove-identity-provider-first-sign-in"
  platform_admin_role     = "trove-platform-admin"
  # Keycloak reads the client secret from the file trove-researchers_<key> of
  # its vault (infrastructure/components/identity-provider), never from the
  # import.
  client_secret_vault_key = "identity-provider-client-secret"

  # The server reads the identity of team invitations from this claim of
  # researcher tokens. The trove-identity scope of the researcher realm carries
  # the Keycloak username in it, which the username mapper below sets.
  server_identity_claim = "preferred_username"

  # The first mapper sets the Keycloak username to the identity claim, without a
  # fallback to another claim such as the email address or the subject.
  # The second grants the platform administrator role to the listed identities,
  # matched as literal text. Both re-evaluate the claim at every sign-in
  # (syncMode FORCE), so the username and the role follow the identity
  # provider's current value.
  identity_provider_mappers = local.configured ? [{
    name                   = "username"
    identityProviderAlias  = local.identity_provider.alias
    identityProviderMapper = "oidc-username-idp-mapper"
    config = {
      syncMode = "FORCE"
      template = "$${CLAIM.${local.identity_provider.identity_claim}}"
      target   = "LOCAL"
    }
    }, {
    name                   = "platform administrators"
    identityProviderAlias  = local.identity_provider.alias
    identityProviderMapper = "oidc-advanced-role-idp-mapper"
    config = {
      syncMode = "FORCE"
      claims = jsonencode([{
        key   = local.identity_provider.identity_claim
        value = "^(?:${join("|", [for value in local.identity_provider.administrators : replace(value, "/([.^$|?*+()\\[\\]{}])/", "\\$1")])})$"
      }])
      "are.claim.values.regex" = "true"
      role                     = local.platform_admin_role
    }
  }] : []

  identity_provider_settings = local.configured ? {
    # With trustEmail, Keycloak takes the provider's email_verified claim when
    # the provider releases one. Without the claim, it marks the email address
    # verified when it creates the account and when the address changes.
    IDENTITY_PROVIDERS = jsonencode([{
      alias                     = local.identity_provider.alias
      displayName               = local.identity_provider.display_name
      providerId                = "oidc"
      enabled                   = true
      trustEmail                = true
      storeToken                = false
      linkOnly                  = false
      hideOnLogin               = true
      firstBrokerLoginFlowAlias = local.first_sign_in_flow
      config = {
        issuer               = local.identity_provider.issuer
        authorizationUrl     = local.identity_provider.authorization_url
        tokenUrl             = local.identity_provider.token_url
        jwksUrl              = local.identity_provider.jwks_url
        userInfoUrl          = local.identity_provider.user_info_url
        useJwksUrl           = "true"
        validateSignature    = "true"
        clientId             = local.identity_provider.client_id
        clientAuthMethod     = "client_secret_basic"
        clientSecret         = "$${vault.${local.client_secret_vault_key}}"
        defaultScope         = join(" ", local.identity_provider.scopes)
        pkceEnabled          = "true"
        pkceMethod           = "S256"
        syncMode             = "FORCE"
        backchannelSupported = "false"
      }
    }])
    IDENTITY_PROVIDER_MAPPERS = jsonencode(local.identity_provider_mappers)
    # The researcher realm's browser flow redirects to the identity provider; an
    # existing session continues. A first sign-in creates the user only if no
    # account has the same username or email address; it does not link to an
    # existing account, and the realm disables the account-linking action.
    AUTHENTICATION_FLOWS = jsonencode([
      {
        alias       = local.researcher_sign_in_flow
        description = "Researchers sign in through the identity provider."
        providerId  = "basic-flow"
        topLevel    = true
        builtIn     = false
        authenticationExecutions = [
          { authenticator = "auth-cookie", requirement = "ALTERNATIVE", priority = 10, authenticatorFlow = false, userSetupAllowed = false },
          { authenticator = "identity-provider-redirector", authenticatorConfig = local.researcher_sign_in_flow, requirement = "ALTERNATIVE", priority = 20, authenticatorFlow = false, userSetupAllowed = false },
        ]
      },
      {
        alias       = local.first_sign_in_flow
        description = "Creates the account of a first sign-in through the identity provider."
        providerId  = "basic-flow"
        topLevel    = true
        builtIn     = false
        authenticationExecutions = [
          { authenticator = "idp-create-user-if-unique", requirement = "REQUIRED", priority = 10, authenticatorFlow = false, userSetupAllowed = false },
        ]
      },
    ])
    AUTHENTICATOR_CONFIG    = jsonencode([{ alias = local.researcher_sign_in_flow, config = { defaultProvider = local.identity_provider.alias } }])
    RESEARCHER_SIGN_IN_FLOW = local.researcher_sign_in_flow
    # Accounts of the provider have no password, and no action lets them set one.
    RESEARCHER_UPDATE_PASSWORD = "false"
  } : {}
}
