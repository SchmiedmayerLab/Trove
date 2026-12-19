#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Checks of the identity provider settings that every deployment renders.

run "settings_match_the_expectation_of_the_deployment_tests" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin.two"]
    }
  }

  assert {
    condition     = jsonencode(output.settings) == jsonencode(jsondecode(file("tests/identity-provider-settings.json")))
    error_message = "The realm settings are those that the deployment tests expect."
  }

  assert {
    condition     = output.configured && output.server_identity_claim == "preferred_username" && output.platform_admin_role == "trove-platform-admin"
    error_message = "With an identity provider the server reads the username claim and the administrators mapper grants the platform role."
  }
}

run "no_settings_without_an_identity_provider" {
  command = plan

  assert {
    condition     = !output.configured && length(output.settings) == 0 && output.server_identity_claim == ""
    error_message = "Without an identity provider the realm import receives no settings."
  }
}

run "identity_provider_requires_openid" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_requires_an_administrator" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = []
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_requires_https_endpoints" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "http://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_substitutions" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-$(env:KEYCLOAK_USER)"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_vault_references" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example $${vault.other}"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_quotes" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example \"University\""
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_malformed_aliases" {
  command = plan

  variables {
    identity_provider = {
      alias             = "Institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_nested_claims" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "realm.username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_the_editable_profile_claim_email" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "email"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_the_editable_profile_claim_nickname" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "nickname"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_the_editable_profile_claim_locale" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "locale"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_substitutions_in_administrators" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "$(env:X)"]
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_substitutions_in_scopes" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "$(env:X)"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin2"]
    }
  }

  expect_failures = [var.identity_provider]
}
