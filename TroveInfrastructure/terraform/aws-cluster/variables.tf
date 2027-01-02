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

variable "archive_generation" {
  description = "Applied archive generation of the infrastructure. Null exactly when recovery is disposable."
  type        = string
  default     = null

  validation {
    condition = var.archive_generation == null ? true : (
      can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.archive_generation)) &&
      var.archive_generation != "00000000-0000-0000-0000-000000000000"
    )
    error_message = "Archive generation must be a canonical lowercase UUID other than the all-zero one."
  }
}

variable "recovery_bootstrap" {
  description = "After a restore, the databases created from the archive of an earlier generation. A null source_archive_generation names the archives without a generation. Null for databases that started empty."
  type = object({
    source_archive_generation = optional(string)
    clusters                  = set(string)
  })
  default = null

  validation {
    condition = var.recovery_bootstrap == null ? true : (
      length(var.recovery_bootstrap.clusters) > 0 &&
      length(setsubtract(var.recovery_bootstrap.clusters, ["trove-db", "keycloak-db"])) == 0 &&
      (var.recovery_bootstrap.source_archive_generation == null ? true :
      can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.recovery_bootstrap.source_archive_generation)))
    )
    error_message = "The recovery bootstrap names trove-db, keycloak-db or both, and its source generation as a canonical lowercase UUID."
  }
}

variable "staging_certificate" {
  description = "Use the untrusted Let's Encrypt staging issuer only in tlsrehearsal. Trove staging uses trusted TLS."
  type        = bool
  default     = false
  nullable    = false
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
  description = "OpenID Connect identity provider for researcher sign-in, as described in AWS.md under Identity Provider. The value of identity_claim becomes the Keycloak username, which the server reads for team invitations from the preferred_username claim of researcher tokens. Null keeps local accounts. The identity-provider module validates it."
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

variable "initial_teams" {
  description = "Teams that the server creates at the first start after they are listed, each with the identities of its first administrators, as described in AWS.md under Initial Teams. The identity-provider module validates it."
  type = list(object({
    name           = string
    administrators = list(string)
  }))
  default  = []
  nullable = false

  # The server refuses an administrator with @ outside the listed domains; check it before the rollout.
  validation {
    condition = length(var.team_invitation_domains) == 0 || alltrue(flatten([
      for team in var.initial_teams : [
        for identity in team.administrators :
        !strcontains(identity, "@") || contains(var.team_invitation_domains, lower(element(split("@", identity), length(split("@", identity)) - 1)))
      ]
    ]))
    error_message = "With team_invitation_domains, every administrator of an initial team with @ is in one of the listed domains."
  }
}

variable "inference_provider" {
  description = "The deployment's inference provider, as described in AWS.md under Inference Provider: base_url of an OpenAI-compatible Responses API, the model, the data handling policy that teams review, and optionally the generation, the daily token allowances and the provider's address ranges. The initial teams use it through the platform default. Null configures no provider. The inference-provider module validates it."
  type = object({
    base_url             = string
    model                = string
    data_handling_policy = string
    generation           = optional(number, 1)
    daily_input_tokens   = optional(number, 5000000)
    daily_output_tokens  = optional(number, 1000000)
    egress_cidrs         = optional(list(string))
  })
  default = null

  validation {
    condition     = var.inference_provider == null || length(var.initial_teams) > 0
    error_message = "The inference provider serves the initial teams; list at least one in initial_teams."
  }
}

variable "directory" {
  description = "LDAP directory that completes and checks identities in the invitation form, as described in AWS.md under Directory Lookup. The directory module validates it. The bind password is written to the Secrets Manager secret directory-credentials, never here. Null turns the lookup off."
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
}

variable "certificate_generation" {
  description = "Operator-registered active generation after independent TLS bootstrap. Null leaves trusted issuance and publication disabled."
  type        = string
  default     = null

  validation {
    condition = var.certificate_generation == null ? true : (
      !var.staging_certificate && lower(var.certificate_generation) != "disabled" &&
      can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$", var.certificate_generation))
    )
    error_message = "A trusted certificate generation is a nonempty identifier of up to 64 characters and is forbidden in tlsrehearsal."
  }
}

variable "certificate_serving_ready" {
  description = "Open trusted consumer traffic and unsuspend renewal after the operator verifies the ready registration and serving pair."
  type        = bool
  default     = false
  nullable    = false
}

variable "public_access" {
  description = "Open the consumers to the public and start the server. While false, a ready site runs Keycloak and holds the server configuration without a public route, so the operator can restore, reconcile and verify the databases."
  type        = bool
  default     = false
  nullable    = false
}

variable "certificate_candidate" {
  description = "Independently verified immutable publication candidate used for certificate activation. The existing root, infrastructure Application and staged publisher must agree with it."
  type = object({
    revision                  = string
    server_digest             = string
    web_digest                = string
    fhir_validator_digest     = string
    document_extractor_digest = string
    fhir_validator_identity   = string
  })
  default = null

  validation {
    condition = var.certificate_candidate == null ? true : (
      can(regex("^[0-9a-f]{40}$", var.certificate_candidate.revision)) &&
      var.certificate_candidate.revision != "0000000000000000000000000000000000000000" &&
      alltrue([for digest in [var.certificate_candidate.server_digest, var.certificate_candidate.web_digest,
        var.certificate_candidate.fhir_validator_digest, var.certificate_candidate.document_extractor_digest,
        var.certificate_candidate.fhir_validator_identity] :
        can(regex("^sha256:[0-9a-f]{64}$", digest)) && digest != "sha256:0000000000000000000000000000000000000000000000000000000000000000"
      ])
    )
    error_message = "The certificate candidate requires an immutable nonzero revision, four nonzero SHA-256 image digests and validator identity."
  }
}
