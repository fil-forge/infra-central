# Re-exported wholesale so the apps root can read them through
# terraform_remote_state.

output "platform" {
  value = {
    stage                     = module.platform.stage
    hostname_suffix           = module.platform.hostname_suffix
    ingot_hostname_suffix     = module.platform.ingot_hostname_suffix
    cluster_arn               = module.platform.cluster_arn
    vpc_id                    = module.platform.vpc_id
    private_subnet_ids        = module.platform.private_subnet_ids
    service_security_group_id = module.platform.service_security_group_id
    namespace_id              = module.platform.namespace_id
    namespace_name            = module.platform.namespace_name
    listener_arn              = module.platform.listener_arn
    alb_dns_name              = module.platform.alb_dns_name
    alb_zone_id               = module.platform.alb_zone_id
    route53_zone_id           = module.platform.route53_zone_id
    route53_zone_ids          = module.platform.route53_zone_ids
    bucket_names              = module.platform.bucket_names
    bucket_arns               = module.platform.bucket_arns
    openbao_internal_address  = module.platform.openbao_internal_address
    chain                     = module.platform.chain
    signer_allowed_sources    = module.platform.signer_allowed_sources
    log_forwarding            = module.platform.log_forwarding
    secret_arns               = module.platform.secret_arns
  }
}

output "service_dids" {
  description = "did:key per service, stable across restarts."
  value       = module.platform.service_dids
}

output "payer_address" {
  description = "The Filecoin Pay payer, the PAYER_ADDRESS of every Piri node of this stage: payer_address where terraform.tfvars sets it, otherwise the address of signing-service/signing-key."
  value       = module.platform.payer_address
}

output "signing_service_key_address" {
  description = "Address of signing-service/signing-key, the key the signing service signs with. The payer only where payer_address is unset."
  value       = module.platform.signing_service_key_address
}

output "wallet_addresses" {
  description = "Wallets the seed phase minted, each to fund with gas. Leaves out signing-service/signing-key where payer_address is set."
  value       = module.platform.wallet_addresses
}

output "created_parameters" {
  description = "Empty on a steady-state apply. A non-empty list after the first apply means something was regenerated; check it before assuming a wallet is intact."
  value       = module.platform.created_parameters
}

output "openbao_public_url" {
  value = module.platform.openbao_public_url
}

output "appliance_backup_bucket" {
  description = "The bucket appliances push their backups to, or null in a stage that takes none."
  value       = module.platform.appliance_backup_bucket
}

output "appliance_keys" {
  description = "Transit key names this stage holds, one per live appliance region. This is what confirms a committed region label reached OpenBao."
  value       = module.platform.appliance_keys
}

output "retired_appliances" {
  description = "Regions the last vault run destroyed keys for. Those nodes can never unseal again. The result stays in state until the next run, so a non-empty list records that retirement and does not mean this apply destroyed anything."
  value       = module.platform.retired_appliances
}

output "removed_appliance_machines" {
  description = "Machines whose unseal token the last vault run revoked because appliances no longer lists them."
  value       = module.platform.removed_appliance_machines
}

output "pandora_vpn_connections" {
  description = "Each compatibility server site's VPN connection, tunnel addresses and the ARN of the Secrets Manager secret holding its pre-shared keys. docs/pandora-vpn.md says what to send the site's operator."
  value       = module.platform.pandora_vpn_connections
}
