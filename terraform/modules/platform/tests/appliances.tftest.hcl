# Each case plans only the appliance backups module, which reads appliances,
# against a mock AWS: no credentials, and none of the mock values the rest of
# the module would reject. A target leaves out the validations of variables it
# does not read, so it has to be one that reads appliances.
mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { region = "us-east-2", name = "us-east-2" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-2a", "us-east-2b", "us-east-2c"] }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::000000000000:role/any" }
  }
  mock_resource "aws_lb" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:000000000000:loadbalancer/app/any/0" }
  }
  mock_resource "aws_acm_certificate" {
    defaults = { arn = "arn:aws:acm:us-east-2:000000000000:certificate/any" }
  }
  mock_resource "aws_db_instance" {
    defaults = { master_user_secret = [{ kms_key_id = "any-key", secret_arn = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any", secret_status = "active" }] }
  }
  mock_resource "aws_lb_listener" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:000000000000:listener/app/any/0/0" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:000000000000:targetgroup/any/0" }
  }
  mock_resource "aws_lambda_invocation" {
    defaults = { result = "{}" }
  }
  mock_resource "aws_service_discovery_service" {
    defaults = { arn = "arn:aws:servicediscovery:us-east-2:000000000000:service/srv-any" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "000000000000" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
}

variables {
  stage                          = "any-stage"
  hostname_suffix                = "any.example"
  ingot_hostname_suffix          = "ingot.any.example"
  provision_image_repository_url = "000000000000.dkr.ecr.us-east-2.amazonaws.com/any"
  provision_image_digest         = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
  db_engine_version              = "16"
  appliance_backups              = { retention_days = 1 }
  chain = {
    rpc_url  = "https://rpc.any.example"
    chain_id = 1
    contracts = {
      fwss                      = "0x0000000000000000000000000000000000000001"
      filecoin_pay              = "0x0000000000000000000000000000000000000002"
      service_provider_registry = "0x0000000000000000000000000000000000000003"
      usdfc_token               = "0x0000000000000000000000000000000000000004"
    }
  }
}

run "accepts_bare_ipv4_addresses_for_live_regions" {
  command = plan

  plan_options {
    target = [module.appliance_backups]
  }

  variables {
    appliances                = { any-region = "203.0.113.7", other-region = "198.51.100.9" }
    retired_appliance_regions = ["retired-region"]
  }
}

run "rejects_an_appliance_address_with_a_prefix_length" {
  command = plan

  plan_options {
    target = [module.appliance_backups]
  }

  variables {
    # A CIDR, not a bare address.
    appliances = { any-region = "203.0.113.7/32" }
  }

  expect_failures = [var.appliances]
}

run "rejects_an_appliance_address_that_is_not_IPv4" {
  command = plan

  plan_options {
    target = [module.appliance_backups]
  }

  variables {
    # IPv6, which the signer's IPv4 load balancer never sees as a source.
    appliances = { any-region = "2001:db8::1" }
  }

  expect_failures = [var.appliances]
}

run "rejects_an_appliance_whose_region_is_also_retired" {
  command = plan

  plan_options {
    target = [module.appliance_backups]
  }

  variables {
    appliances = { any-region = "203.0.113.7" }
    # The same label in both lists.
    retired_appliance_regions = ["any-region"]
  }

  expect_failures = [var.appliances]
}

run "leaves_the_vault_phase_input_free_of_appliance_addresses" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.vault]
  }

  variables {
    appliances            = { any-region = "203.0.113.7" }
    enable_log_forwarding = false
  }

  # An address change must not re-invoke the vault phase, which never mints a
  # token anyway; reissuing one is the operator's step.
  assert {
    condition     = !strcontains(aws_lambda_invocation.vault.input, "203.0.113.7")
    error_message = "The vault phase input should name the appliance regions and not their addresses."
  }
}
