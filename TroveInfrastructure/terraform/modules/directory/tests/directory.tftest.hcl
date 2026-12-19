#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Checks of the directory lookup settings that every deployment renders.

run "without_a_directory_the_server_gets_no_settings" {
  command = plan

  assert {
    condition     = !output.configured && length(output.server_settings) == 0 && output.port == "636"
    error_message = "Without a directory nothing changes."
  }
}

run "a_directory_renders_the_server_settings" {
  command = plan

  variables {
    directory = {
      url           = "ldaps://directory.example.edu"
      bind_dn       = "cn=trove,ou=applications,dc=example,dc=edu"
      search_base   = "ou=people,dc=example,dc=edu"
      result_fields = ["name", "email"]
    }
  }

  assert {
    condition = output.configured && output.port == "636" && output.server_settings == tomap({
      DIRECTORY_URL                = "ldaps://directory.example.edu"
      DIRECTORY_BIND_DN            = "cn=trove,ou=applications,dc=example,dc=edu"
      DIRECTORY_BIND_PASSWORD_FILE = "/run/secrets/directory/password"
      DIRECTORY_SEARCH_BASE        = "ou=people,dc=example,dc=edu"
      DIRECTORY_IDENTITY_ATTRIBUTE = "uid"
      DIRECTORY_NAME_ATTRIBUTE     = "displayName"
      DIRECTORY_EMAIL_ATTRIBUTE    = "mail"
      DIRECTORY_OBJECT_CLASS       = "person"
      DIRECTORY_RESULT_FIELDS      = "name,email"
    })
    error_message = "The settings name the directory, the password file and the defaults, and no password."
  }
}

run "start_tls_and_a_port_are_read_from_the_url" {
  command = plan

  variables {
    directory = {
      url         = "ldap://directory.example.edu:3389"
      bind_dn     = "cn=trove,dc=example,dc=edu"
      search_base = "dc=example,dc=edu"
    }
  }

  assert {
    condition     = output.port == "3389" && output.server_settings.DIRECTORY_RESULT_FIELDS == ""
    error_message = "The egress policy allows the URL's port, and results hold only the identity by default."
  }
}

run "a_plaintext_or_other_url_is_refused" {
  command = plan

  variables {
    directory = {
      url         = "https://directory.example.edu"
      bind_dn     = "cn=trove,dc=example,dc=edu"
      search_base = "dc=example,dc=edu"
    }
  }

  expect_failures = [var.directory]
}

run "an_unknown_result_field_is_refused" {
  command = plan

  variables {
    directory = {
      url           = "ldaps://directory.example.edu"
      bind_dn       = "cn=trove,dc=example,dc=edu"
      search_base   = "dc=example,dc=edu"
      result_fields = ["name", "telephoneNumber"]
    }
  }

  expect_failures = [var.directory]
}

run "an_attribute_with_filter_syntax_is_refused" {
  command = plan

  variables {
    directory = {
      url                = "ldaps://directory.example.edu"
      bind_dn            = "cn=trove,dc=example,dc=edu"
      search_base        = "dc=example,dc=edu"
      identity_attribute = "uid)(objectClass=*"
    }
  }

  expect_failures = [var.directory]
}

run "a_port_with_a_leading_zero_is_refused" {
  command = plan

  variables {
    directory = {
      url         = "ldaps://directory.example.edu:0636"
      bind_dn     = "cn=trove,dc=example,dc=edu"
      search_base = "dc=example,dc=edu"
    }
  }

  expect_failures = [var.directory]
}
