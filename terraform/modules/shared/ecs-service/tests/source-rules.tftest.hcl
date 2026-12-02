# Plans only the listener rules, against a mock AWS: no credentials, and none
# of the mock values the rest of the module would reject.
mock_provider "aws" {
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:000000000000:targetgroup/any/0" }
  }
}

variables {
  stage                = "any-stage"
  service              = "any-service"
  region               = "us-east-2"
  account_id           = "000000000000"
  image                = "any.example/image@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  container_port       = 8080
  cluster_arn          = "arn:aws:ecs:us-east-2:000000000000:cluster/any"
  vpc_id               = "vpc-00000000"
  subnet_ids           = ["subnet-00000000"]
  security_group_id    = "sg-00000000"
  health_check_command = "true"
  hostname             = "any.example"
  listener_arn         = "arn:aws:elasticloadbalancing:us-east-2:000000000000:listener/app/any/0/0"
  route53_zone_id      = "Z0000000000000"
  alb_dns_name         = "any.example"
  alb_zone_id          = "Z0000000000001"
}

run "fits_100_addresses_between_the_signers_priorities" {
  command = plan

  plan_options {
    target = [aws_lb_listener_rule.this, aws_lb_listener_rule.refuse]
  }

  variables {
    allowed_source_cidrs = [for i in range(100) : "192.0.2.${i}/32"]
    listener_priority    = 150
    refusal_priority     = 199
  }

  assert {
    condition     = [for rule in aws_lb_listener_rule.this : rule.priority] == [for priority in range(150, 184) : priority]
    error_message = "100 addresses should take the 34 forwarding rules at priorities 150 to 183."
  }
}

run "rejects_more_forwarding_rules_than_fit_below_the_refusal" {
  command = plan

  plan_options {
    target = [aws_lb_listener_rule.this, aws_lb_listener_rule.refuse]
  }

  variables {
    # Four addresses need two rules, at 150 and 151; the second lands on the refusal.
    allowed_source_cidrs = ["192.0.2.1/32", "192.0.2.2/32", "192.0.2.3/32", "192.0.2.4/32"]
    listener_priority    = 150
    refusal_priority     = 151
  }

  expect_failures = [aws_lb_listener_rule.refuse]
}

run "admits_exactly_the_given_addresses" {
  command = plan

  plan_options {
    target = [aws_lb_listener_rule.this, aws_lb_listener_rule.refuse]
  }

  variables {
    allowed_source_cidrs = ["192.0.2.1/32", "192.0.2.2/32", "192.0.2.3/32", "192.0.2.4/32"]
    listener_priority    = 150
    refusal_priority     = 159
  }

  assert {
    condition = toset(flatten([
      for rule in aws_lb_listener_rule.this : [
        for condition in rule.condition : condition.source_ip[0].values if length(condition.source_ip) > 0
      ]
    ])) == toset(["192.0.2.1/32", "192.0.2.2/32", "192.0.2.3/32", "192.0.2.4/32"])
    error_message = "The forwarding rules should admit every given address and no other."
  }
}
