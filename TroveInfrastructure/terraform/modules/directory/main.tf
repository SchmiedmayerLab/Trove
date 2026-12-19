#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Settings of the server's directory lookup for the invitation form, from
# var.directory. The bind password never passes through here: the deployment's
# secret store holds it under directory-credentials, and the directory component
# (infrastructure/components/directory) mounts it at the file that
# DIRECTORY_BIND_PASSWORD_FILE names. ../../aws-cluster applies the settings as
# site values, and ../../gke outputs them for its overlay.

terraform {
  required_version = ">= 1.10"
}

locals {
  directory  = var.directory
  configured = local.directory != null
  url        = local.configured ? regex("^(ldaps?)://([^:/]+)(?::([0-9]+))?/?$", local.directory.url) : null
  port       = local.configured ? coalesce(local.url[2], local.url[0] == "ldaps" ? "636" : "389") : "636"

  server_settings = local.configured ? {
    DIRECTORY_URL                = local.directory.url
    DIRECTORY_BIND_DN            = local.directory.bind_dn
    DIRECTORY_BIND_PASSWORD_FILE = "/run/secrets/directory/password"
    DIRECTORY_SEARCH_BASE        = local.directory.search_base
    DIRECTORY_IDENTITY_ATTRIBUTE = local.directory.identity_attribute
    DIRECTORY_NAME_ATTRIBUTE     = local.directory.name_attribute
    DIRECTORY_EMAIL_ATTRIBUTE    = local.directory.email_attribute
    DIRECTORY_OBJECT_CLASS       = local.directory.object_class
    DIRECTORY_RESULT_FIELDS      = join(",", local.directory.result_fields)
  } : {}
}
