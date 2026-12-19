#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variables {
  inference_provider = {
    base_url             = "https://gateway.example.edu/v1"
    model                = "gpt-example"
    data_handling_policy = "Requests stay within the institution's agreement with the provider."
  }
  team_names = ["Lab", "Sleep Study"]
  platform_vault = {
    aws = { region = "us-west-2", account_id = "111122223333", namespace = "trove-dev-inference-platform" }
  }
  credential_source = "aws-secrets-manager/us-west-2/inference-provider-key"
}

run "aws_route" {
  command = plan

  assert {
    condition = jsondecode(output.routes) == {
      version = 1
      routes = [{
        id                  = "provider"
        generation          = 1
        revision            = "generation-1"
        endpoint            = "https://gateway.example.edu/v1"
        model               = "gpt-example"
        upstreamAllowanceID = "deployment-provider"
        dataHandlingPolicy  = "Requests stay within the institution's agreement with the provider."
        storeResponses      = false
        # The server's InitialTeams.id(name:) of "Lab", and of "Sleep Study".
        platformTeamIDs = ["96e143f8-bcb0-5dea-9614-309f83667f04", uuidv5("1b671a64-40d5-491e-99b0-da01ff1f3341", "Sleep Study")]
        platformAWSSecret = {
          partition = "aws", region = "us-west-2", accountID = "111122223333", secretNamespace = "trove-dev-inference-platform"
        }
        inputBytes     = 262144
        outputBytes    = 131072
        inputTokens    = 131072
        outputTokens   = 32768
        wireBytes      = 524288
        timeoutSeconds = 120
      }]
    }
    error_message = "The route binds the initial teams and the AWS platform vault."
  }

  assert {
    condition = (
      jsondecode(output.settings.INFERENCE_ALLOWANCE_LIMITS) == [{ id = "deployment-provider", dailyInput = 5000000, dailyOutput = 1000000 }] &&
      output.settings.INFERENCE_CREDENTIAL_SOURCE == "aws-secrets-manager/us-west-2/inference-provider-key" &&
      output.settings["routes.json"] == output.routes
    )
    error_message = "The settings hold the route file, the allowance and the credential source."
  }
}

run "the_server_reaches_every_public_address_on_port_443_by_default" {
  command = plan

  assert {
    condition = (
      jsondecode(output.egress_peers) == [{ ipBlock = { cidr = "0.0.0.0/0", except = [
        "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
      ] } }] &&
      output.egress_port == 443
    )
    error_message = "Without address ranges the server reaches every public address on the base URL's port."
  }
}

run "the_site_narrows_the_egress_to_the_provider" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "https://gateway.example.edu:8443/v1"
      model                = "gpt-example"
      data_handling_policy = "Policy"
      egress_cidrs         = ["192.0.2.0/24", "10.20.0.5/32"]
    }
  }

  assert {
    condition = (
      jsondecode(output.egress_peers) == [{ ipBlock = { cidr = "192.0.2.0/24" } }, { ipBlock = { cidr = "10.20.0.5/32" } }] &&
      output.egress_port == 8443
    )
    error_message = "The provider's address ranges and the base URL's port replace the default."
  }
}

run "invalid_address_ranges" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "https://gateway.example.edu/v1"
      model                = "gpt-example"
      data_handling_policy = "Policy"
      egress_cidrs         = ["192.0.2.1/24", "0.0.0.0/0"]
    }
  }

  expect_failures = [var.inference_provider]
}

run "every_address_is_refused_as_a_range" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "https://gateway.example.edu/v1"
      model                = "gpt-example"
      data_handling_policy = "Policy"
      egress_cidrs         = ["::/0"]
    }
  }

  expect_failures = [var.inference_provider]
}

run "invalid_port" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "https://gateway.example.edu:70000/v1"
      model                = "gpt-example"
      data_handling_policy = "Policy"
    }
  }

  expect_failures = [var.inference_provider]
}

run "google_route_at_a_later_generation" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "https://gateway.example.edu/v1"
      model                = "gpt-example-2"
      data_handling_policy = "Requests stay within the institution's agreement with the provider."
      generation           = 2
      daily_input_tokens   = 100
      daily_output_tokens  = 10
    }
    platform_vault = {
      google = { project_number = 123456789, secret_id = "trove-inference-platform" }
    }
    credential_source = "projects/123456789/secrets/inference-provider-key"
  }

  assert {
    condition = (
      jsondecode(output.routes).routes[0].platformSecretProjectNumber == 123456789 &&
      jsondecode(output.routes).routes[0].platformSecretID == "trove-inference-platform" &&
      !contains(keys(jsondecode(output.routes).routes[0]), "platformAWSSecret") &&
      jsondecode(output.routes).routes[0].generation == 2 &&
      jsondecode(output.routes).routes[0].revision == "generation-2" &&
      jsondecode(output.settings.INFERENCE_ALLOWANCE_LIMITS)[0].dailyInput == 100
    )
    error_message = "The route names the Google platform vault and the next generation."
  }
}

run "without_a_provider" {
  command = plan

  variables {
    inference_provider = null
    credential_source  = ""
  }

  assert {
    condition     = !output.configured && output.routes == "" && length(output.settings) == 0
    error_message = "Without a provider nothing is rendered."
  }
}

run "the_provider_needs_initial_teams" {
  command = plan

  variables {
    team_names = []
  }

  expect_failures = [terraform_data.teams]
}

run "invalid_base_url" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "http://gateway.example.edu/v1/"
      model                = "gpt-example"
      data_handling_policy = "Policy"
    }
  }

  expect_failures = [var.inference_provider]
}

run "invalid_model_and_generation" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "https://gateway.example.edu/v1"
      model                = "two words"
      data_handling_policy = "Policy"
      generation           = 0
    }
  }

  expect_failures = [var.inference_provider]
}

run "one_platform_vault" {
  command = plan

  variables {
    platform_vault = {}
  }

  expect_failures = [var.platform_vault]
}
