# The fund phase refuses a payer other than the signing key, so the provision
# function has to see the stage's raw payer_address. These runs plan the
# provision module on its own, because a test of the platform module cannot
# read a child module's resources.
mock_provider "aws" {
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::000000000000:role/any" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
}

variables {
  stage                        = "any-stage"
  region                       = "us-east-2"
  account_id                   = "000000000000"
  image_repository_url         = "000000000000.dkr.ecr.us-east-2.amazonaws.com/any"
  image_digest                 = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
  subnet_ids                   = ["subnet-any"]
  security_group_id            = "sg-any"
  hostname_suffix              = "any.example"
  ingot_hostname_suffix        = "ingot.any.example"
  db_host                      = "db.any.example"
  db_master_secret_arn         = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any"
  db_master_secret_kms_key_arn = "arn:aws:kms:us-east-2:000000000000:key/any"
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

run "leaves_the_payer_out_of_the_function_when_unset" {
  command = plan

  module {
    source = "./provision"
  }

  assert {
    condition     = !contains(keys(aws_lambda_function.this.environment[0].variables), "FORGE_PAYER_ADDRESS")
    error_message = "With no payer_address, the provision function should get no FORGE_PAYER_ADDRESS, so the fund phase keeps treating the signing key as the payer."
  }
}

run "passes_the_configured_payer_to_the_function" {
  command = plan

  module {
    source = "./provision"
  }

  variables {
    payer_address = "0x2222222222222222222222222222222222222222"
  }

  assert {
    condition     = aws_lambda_function.this.environment[0].variables["FORGE_PAYER_ADDRESS"] == "0x2222222222222222222222222222222222222222"
    error_message = "The provision function's FORGE_PAYER_ADDRESS should be the configured payer_address."
  }
}
