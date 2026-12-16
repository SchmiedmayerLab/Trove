#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Realm settings for sign-in through var.identity_provider. The realm import
# reads them from its environment (infrastructure/components/identity-provider);
# without an identity provider the realm keeps its local accounts.

locals {
  identity_provider = var.identity_provider
  configured        = local.identity_provider != null

  researcher_sign_in_flow = "trove-researcher-sign-in"
  first_sign_in_flow      = "trove-identity-provider-first-sign-in"
  platform_admin_role     = "trove-platform-admin"
  # Keycloak reads the client secret from the file trove_<key> of its vault
  # (infrastructure/components/identity-provider), never from the import.
  client_secret_vault_key = "identity-provider-client-secret"

  # A mapper matches any of the listed values as literal text.
  claim_patterns = local.configured ? {
    for name, values in merge(
      { researchers = local.identity_provider.researcher_groups, administrators = local.identity_provider.administrators },
      { for path, groups in local.identity_provider.groups : "group ${path}" => groups },
    ) : name => "^(?:${join("|", [for value in values : replace(value, "/([.^$|?*+()\\[\\]{}])/", "\\$1")])})$"
  } : {}

  # Each mapper re-evaluates its claim at every sign-in (syncMode FORCE), so a
  # role or group follows the identity provider's current values. One mapper
  # per role or group, because two mappers of the same role would undo each other.
  identity_provider_mappers = local.configured ? concat(
    [
      for mapper in [
        { name = "researcher role", claim = local.identity_provider.groups_claim, pattern = "researchers", role = "trove-researcher" },
        { name = "platform administrators", claim = local.identity_provider.identity_claim, pattern = "administrators", role = local.platform_admin_role },
        ] : {
        name                   = mapper.name
        identityProviderAlias  = local.identity_provider.alias
        identityProviderMapper = "oidc-advanced-role-idp-mapper"
        config = {
          syncMode                 = "FORCE"
          claims                   = jsonencode([{ key = mapper.claim, value = local.claim_patterns[mapper.pattern] }])
          "are.claim.values.regex" = "true"
          role                     = mapper.role
        }
      }
    ],
    [
      for path in sort(keys(local.identity_provider.groups)) : {
        name                   = "group ${path}"
        identityProviderAlias  = local.identity_provider.alias
        identityProviderMapper = "oidc-advanced-group-idp-mapper"
        config = {
          syncMode                 = "FORCE"
          claims                   = jsonencode([{ key = local.identity_provider.groups_claim, value = local.claim_patterns["group ${path}"] }])
          "are.claim.values.regex" = "true"
          group                    = path
        }
      }
    ],
  ) : []

  identity_provider_settings = local.configured ? {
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
    # Researcher clients redirect to the identity provider; an existing
    # session continues. A first sign-in creates the user only if no account
    # has the same username or email address; it does not link to an existing
    # account, and the realm disables the account-linking action.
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
    # Tokens of the participant app carry only the participant role.
    PARTICIPANT_APP_FULL_SCOPE = "false"
  } : {}
}
