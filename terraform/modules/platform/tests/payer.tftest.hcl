# Each case plans only the seed phase, whose result carries the address of the
# key the signing service signs with, against a mock AWS. The seed phase does
# not read payer_address, but an output does, which is enough for its
# validation to run.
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

run "falls_back_to_the_signing_key_address_when_payer_address_is_unset" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.seed]
  }

  override_resource {
    target = aws_lambda_invocation.seed
    values = { result = "{\"addresses\":{\"signing-service/signing-key\":\"0x1111111111111111111111111111111111111111\",\"delegator/transactor-key\":\"0x3333333333333333333333333333333333333333\"}}" }
  }

  variables {
    enable_log_forwarding = false
  }

  assert {
    condition = {
      payer_address               = output.payer_address
      signing_service_key_address = output.signing_service_key_address
      wallet_addresses            = output.wallet_addresses
      } == {
      payer_address               = "0x1111111111111111111111111111111111111111"
      signing_service_key_address = "0x1111111111111111111111111111111111111111"
      wallet_addresses = {
        "signing-service/signing-key" = "0x1111111111111111111111111111111111111111"
        "delegator/transactor-key"    = "0x3333333333333333333333333333333333333333"
      }
    }
    error_message = "With no payer_address, the payer should be the signing key's address and wallet_addresses should list every wallet the seed phase minted."
  }
}

run "uses_the_configured_payer_address" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.seed]
  }

  override_resource {
    target = aws_lambda_invocation.seed
    values = { result = "{\"addresses\":{\"signing-service/signing-key\":\"0x1111111111111111111111111111111111111111\",\"delegator/transactor-key\":\"0x3333333333333333333333333333333333333333\"}}" }
  }

  variables {
    enable_log_forwarding = false
    payer_address         = "0x2222222222222222222222222222222222222222"
  }

  # wallet_addresses leaves out the session key, so a lookup of the payer by
  # its key fails rather than returning an account that pays nothing.
  assert {
    condition = {
      payer_address               = output.payer_address
      signing_service_key_address = output.signing_service_key_address
      wallet_addresses            = output.wallet_addresses
      } == {
      payer_address               = "0x2222222222222222222222222222222222222222"
      signing_service_key_address = "0x1111111111111111111111111111111111111111"
      wallet_addresses = {
        "delegator/transactor-key" = "0x3333333333333333333333333333333333333333"
      }
    }
    error_message = "A configured payer_address should be the payer, with the signing key's address reported apart and left out of wallet_addresses."
  }
}

# A seed run by a provision image from before the rename lists the signing key
# as payer-key.
run "reads_the_signing_key_address_under_its_former_name" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.seed]
  }

  override_resource {
    target = aws_lambda_invocation.seed
    values = { result = "{\"addresses\":{\"signing-service/payer-key\":\"0x1111111111111111111111111111111111111111\",\"delegator/transactor-key\":\"0x3333333333333333333333333333333333333333\"}}" }
  }

  variables {
    enable_log_forwarding = false
  }

  assert {
    condition     = output.signing_service_key_address == "0x1111111111111111111111111111111111111111"
    error_message = "The signing key's address should come from payer-key where the seed lists no signing-key."
  }
}

run "leaves_the_signing_key_under_its_former_name_out_of_wallet_addresses" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.seed]
  }

  override_resource {
    target = aws_lambda_invocation.seed
    values = { result = "{\"addresses\":{\"signing-service/payer-key\":\"0x1111111111111111111111111111111111111111\",\"delegator/transactor-key\":\"0x3333333333333333333333333333333333333333\"}}" }
  }

  variables {
    enable_log_forwarding = false
    payer_address         = "0x2222222222222222222222222222222222222222"
  }

  assert {
    condition     = output.wallet_addresses == { "delegator/transactor-key" = "0x3333333333333333333333333333333333333333" }
    error_message = "Where payer_address is set, wallet_addresses should leave out the signing key under either name."
  }
}

run "rejects_a_payer_address_without_the_0x_prefix" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.seed]
  }

  variables {
    enable_log_forwarding = false
    payer_address         = "2222222222222222222222222222222222222222"
  }

  expect_failures = [var.payer_address]
}

run "rejects_a_payer_address_of_the_wrong_length" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.seed]
  }

  variables {
    enable_log_forwarding = false
    # 19 bytes.
    payer_address = "0x22222222222222222222222222222222222222"
  }

  expect_failures = [var.payer_address]
}

run "rejects_a_payer_address_with_a_non_hex_digit" {
  command = plan

  plan_options {
    target = [aws_lambda_invocation.seed]
  }

  variables {
    enable_log_forwarding = false
    payer_address         = "0x222222222222222222222222222222222222222g"
  }

  expect_failures = [var.payer_address]
}
