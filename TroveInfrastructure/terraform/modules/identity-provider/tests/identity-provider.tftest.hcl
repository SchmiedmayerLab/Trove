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

run "initial_teams_reach_the_server_as_json" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [
      { name = "Cardiology Lab", administrators = ["jdoe", "asmith"] },
      { name = "Sleep", administrators = ["bchen"] },
    ]
  }

  assert {
    condition = jsondecode(output.server_initial_teams) == [
      { name = "Cardiology Lab", administrators = ["jdoe", "asmith"] },
      { name = "Sleep", administrators = ["bchen"] },
    ]
    error_message = "The server receives the initial teams as a JSON array of names and administrators."
  }
}

run "no_initial_teams_by_default" {
  command = plan

  assert {
    condition     = output.server_initial_teams == ""
    error_message = "Without initial teams the server receives an empty value."
  }
}

run "initial_teams_name_email_addresses_without_an_identity_provider" {
  command = plan

  variables {
    initial_teams = [{ name = "Lab", administrators = ["jane@example.edu"] }]
  }

  assert {
    condition     = jsondecode(output.server_initial_teams)[0].administrators == ["jane@example.edu"]
    error_message = "Without an identity provider the administrators are email addresses."
  }
}

run "initial_teams_require_email_addresses_without_an_identity_provider" {
  command = plan

  variables {
    initial_teams = [{ name = "Lab", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_require_an_administrator" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "Lab", administrators = [] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_repeated_administrators" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "Lab", administrators = ["jdoe", "JDoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_spaces_in_identities" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "Lab", administrators = ["j doe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_repeated_names" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "Lab", administrators = ["jdoe"] }, { name = "Lab", administrators = ["asmith"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_a_slash_in_names" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "A/B", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_surrounding_spaces" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = " Lab", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_zero_width_characters_in_names" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "Zero\u200BWidth", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_line_breaks_in_names" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "A\u0085B", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_other_spaces_in_names" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "No\u00A0Break", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_variation_selectors_in_names" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "\u2764\uFE0F Lab", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_hangul_fillers_in_names" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "A\u3164B", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_names_over_100_scalars" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = join("", [for index in range(51) : "e\u0301\u0302"]), administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_more_than_50_teams" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [for index in range(51) : { name = "Lab ${index}", administrators = ["jdoe"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_more_than_20_administrators" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "Lab", administrators = [for index in range(21) : "admin${index}"] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_refuse_identities_over_255_characters" {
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
      administrators    = ["admin1"]
    }
    initial_teams = [{ name = "Lab", administrators = [join("", [for index in range(256) : "a"])] }]
  }

  expect_failures = [var.initial_teams]
}

run "initial_teams_accept_the_bounds" {
  command = plan

  variables {
    initial_teams = concat(
      [{ name = join("", [for index in range(100) : "e\u0301"]), administrators = [for index in range(20) : "admin${index}@example.edu"] }],
      [for index in range(49) : { name = "Lab ${index}", administrators = ["jane@example.edu"] }],
    )
  }

  assert {
    condition     = length(jsondecode(output.server_initial_teams)) == 50
    error_message = "Fifty teams of names with 100 scalars after NFC and 20 administrators pass."
  }
}
