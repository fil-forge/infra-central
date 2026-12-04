# Plans only the signing service, against a mock AWS: no credentials, and none
# of the mock values the other services would reject.
mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { region = "us-east-2" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "000000000000" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::000000000000:role/any" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:000000000000:targetgroup/any/0" }
  }
}

variables {
  stage                    = "any-stage"
  hostname_suffix          = "any.example"
  route53_zone_id          = "Z0000000000000"
  cluster_arn              = "arn:aws:ecs:us-east-2:000000000000:cluster/any"
  vpc_id                   = "vpc-00000000"
  subnet_ids               = ["subnet-00000000"]
  security_group_id        = "sg-00000000"
  listener_arn             = "arn:aws:elasticloadbalancing:us-east-2:000000000000:listener/app/any/0/0"
  alb_dns_name             = "any.example"
  alb_zone_id              = "Z0000000000001"
  namespace_id             = "ns-00000000"
  namespace_name           = "any.internal"
  bucket_names             = {}
  bucket_arns              = []
  openbao_internal_address = "http://openbao.any.internal:8200"
  indexer_did              = "did:web:indexer.any.example"
  etracker_did             = "did:web:etracker.any.example"
  image_digests = {
    sprue           = "sha256:0"
    hilt            = "sha256:0"
    swarf           = "sha256:0"
    delegator       = "sha256:0"
    signing_service = "sha256:0"
    plc             = "sha256:0"
  }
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
  secret_arns = {
    sprue             = { identity = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-a" }
    hilt              = { identity = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-b" }
    swarf             = { identity = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-c" }
    delegator         = { identity-multibase = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-d", transactor-key = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-e" }
    "signing-service" = { identity-multibase = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-f", signing-key = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-g" }
  }
}

run "admits_100_distinct_appliance_addresses" {
  command = plan

  plan_options {
    target = [module.signing_service]
  }

  variables {
    signer_allowed_sources = { for i in range(100) : "region-${i}" => "192.0.2.${i}" }
  }
}

run "rejects_a_101st_distinct_appliance_address" {
  command = plan

  plan_options {
    target = [module.signing_service]
  }

  variables {
    # One address more than the signer's priority range holds.
    signer_allowed_sources = { for i in range(101) : "region-${i}" => "192.0.2.${i}" }
  }

  expect_failures = [var.signer_allowed_sources]
}

run "admits_only_the_current_address_of_a_region_whose_address_changed" {
  command = plan

  plan_options {
    target = [module.signing_service]
  }

  variables {
    # The region's entry after its address moved; nothing else names the old one.
    signer_allowed_sources = { any-region = "198.51.100.9" }
  }

  assert {
    condition     = local.signer_cidrs == ["198.51.100.9/32"]
    error_message = "The signing service should admit the region's current address and nothing else."
  }
}

run "passes_the_signing_key_to_the_signing_service" {
  command = plan

  plan_options {
    target = [module.signing_service]
  }

  variables {
    signer_allowed_sources = { any-region = "203.0.113.7" }
  }

  assert {
    condition     = local.key["signing-service/signing-key"] == "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-g"
    error_message = "The signing service should sign with signing-service/signing-key."
  }
}

# A stage whose seed has not yet run an image that knows the new name.
run "falls_back_to_the_signing_key_under_its_former_name" {
  command = plan

  plan_options {
    target = [module.signing_service]
  }

  variables {
    signer_allowed_sources = { any-region = "203.0.113.7" }
    secret_arns = {
      sprue             = { identity = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-a" }
      hilt              = { identity = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-b" }
      swarf             = { identity = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-c" }
      delegator         = { identity-multibase = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-d", transactor-key = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-e" }
      "signing-service" = { identity-multibase = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-f", payer-key = "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-old" }
    }
  }

  assert {
    condition     = local.key["signing-service/signing-key"] == "arn:aws:secretsmanager:us-east-2:000000000000:secret:any-old"
    error_message = "The signing service should sign with payer-key where the seed lists no signing-key."
  }
}
