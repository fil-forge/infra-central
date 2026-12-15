# DNS for the Servers.com staging appliance, managed in infra-nodes until
# 2026-12. The appliance's checkout and compose files live in
# fil-forge/infra-nodes, under nodes/staging/eu-central-3.

data "aws_route53_zone" "appliance_forge" {
  name         = var.zone_name
  private_zone = false
}

data "aws_route53_zone" "appliance_content" {
  name         = var.ingot_hostname_suffix
  private_zone = false
}

locals {
  # The records point at the active machine, a. Failing over to the standby
  # means changing this to b.
  eu_central_3_appliance_ip = var.appliances["eu-central-3"].a
}

# One record per Piri, the services in infra-nodes'
# nodes/staging/eu-central-3/apps/compose.yml.
resource "aws_route53_record" "appliance_piri" {
  for_each = toset(["piri-0", "piri-1", "piri-2"])

  zone_id = data.aws_route53_zone.appliance_forge.zone_id
  name    = "${each.key}.eu-central-3.staging.fil-forge.com"
  type    = "A"
  ttl     = 300
  records = [local.eu_central_3_appliance_ip]
}

resource "aws_route53_record" "appliance_ingot" {
  zone_id = data.aws_route53_zone.appliance_content.zone_id
  name    = "s3.eu-central-3.staging.filonecontent.com"
  type    = "A"
  ttl     = 300
  records = [local.eu_central_3_appliance_ip]
}

# Adopts the records infra-nodes created. Remove once the import is applied.
import {
  for_each = toset(["piri-0", "piri-1", "piri-2"])
  to       = aws_route53_record.appliance_piri[each.key]
  id       = "${data.aws_route53_zone.appliance_forge.zone_id}_${each.key}.eu-central-3.staging.fil-forge.com_A"
}

import {
  to = aws_route53_record.appliance_ingot
  id = "${data.aws_route53_zone.appliance_content.zone_id}_s3.eu-central-3.staging.filonecontent.com_A"
}
