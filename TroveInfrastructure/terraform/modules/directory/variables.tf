#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variable "directory" {
  description = "LDAP directory that completes and checks identities in the invitation form, as described in TroveInfrastructure/README.md under Directory Lookup. url is ldaps://host[:port], or ldap://host[:port] for StartTLS. result_fields lists the fields besides the identity that results may contain: name, email or both. The bind password is written to the secret directory-credentials, never here. Null turns the lookup off."
  type = object({
    url                = string
    bind_dn            = string
    search_base        = string
    identity_attribute = optional(string, "uid")
    name_attribute     = optional(string, "displayName")
    email_attribute    = optional(string, "mail")
    object_class       = optional(string, "person")
    result_fields      = optional(list(string), [])
  })
  default = null

  validation {
    condition = var.directory == null || (
      can(regex("^ldaps?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[1-9][0-9]{0,4})?/?$", var.directory.url)) &&
      try(tonumber(regex(":([0-9]+)/?$", var.directory.url)[0]) <= 65535 && tonumber(regex(":([0-9]+)/?$", var.directory.url)[0]) >= 1, true)
    )
    error_message = "The directory URL is ldaps://host[:port] or ldap://host[:port]."
  }

  validation {
    condition = var.directory == null || alltrue([
      for value in [var.directory.bind_dn, var.directory.search_base] :
      can(regex("^[^[:cntrl:]\"\\\\]+=[^[:cntrl:]\"\\\\]+$", value)) && length(value) <= 1024
    ])
    error_message = "The bind DN and the search base are distinguished names without quotes, backslashes or control characters."
  }

  validation {
    condition = var.directory == null || alltrue([
      for value in [var.directory.identity_attribute, var.directory.name_attribute, var.directory.email_attribute, var.directory.object_class] :
      can(regex("^([A-Za-z][A-Za-z0-9-]{0,127}|[0-9]+(\\.[0-9]+)+)$", value))
    ])
    error_message = "Attribute names and the object class are LDAP descriptors or numeric object identifiers."
  }

  validation {
    condition     = var.directory == null || (alltrue([for field in var.directory.result_fields : contains(["name", "email"], field)]) && length(distinct(var.directory.result_fields)) == length(var.directory.result_fields))
    error_message = "The result fields are name and email, each at most once."
  }
}
