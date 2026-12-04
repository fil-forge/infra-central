locals {
  seed = jsondecode(aws_lambda_invocation.seed.result)

  # A seed run by a provision image from before the rename lists the signing
  # key as payer-key.
  signing_service_key_address = try(
    local.seed.addresses["signing-service/signing-key"],
    local.seed.addresses["signing-service/payer-key"],
    null,
  )
  payer_address = var.payer_address != null ? var.payer_address : local.signing_service_key_address

  # A lookup of the payer by this map's key fails once the payer is configured,
  # where it would otherwise return the session key's address.
  wallet_addresses = {
    for name, address in try(local.seed.addresses, {}) : name => address
    if !(var.payer_address != null && contains(["signing-service/signing-key", "signing-service/payer-key"], name))
  }
}

# --- Consumed by the apps root through terraform_remote_state ---

output "stage" {
  value = var.stage
}

output "hostname_suffix" {
  value = var.hostname_suffix
}

output "ingot_hostname_suffix" {
  value = var.ingot_hostname_suffix
}

output "cluster_arn" {
  value = aws_ecs_cluster.this.arn
}

output "vpc_id" {
  value = module.network.vpc_id
}

output "private_subnet_ids" {
  value = module.network.private_subnet_ids
}

output "service_security_group_id" {
  value = module.network.service_security_group_id
}

output "namespace_id" {
  value = module.network.namespace_id
}

output "namespace_name" {
  value = module.network.namespace_name
}

output "listener_arn" {
  value = module.ingress.listener_arn
}

# Still named for the load balancer, because that is the name the apps
# root reads them by. On a stage running Global
# Accelerator they carry the accelerator instead, and every service alias
# follows without the apps module knowing the difference.
output "alb_dns_name" {
  value = module.ingress.public_dns_name
}

output "alb_zone_id" {
  value = module.ingress.public_zone_id
}

output "route53_zone_id" {
  description = "The zone every public hostname shares, or null where each hostname has its own; see route53_zone_ids."
  value       = module.ingress.route53_zone_id
}

output "route53_zone_ids" {
  description = "Zone each public hostname's records go into, keyed by hostname."
  value       = module.ingress.route53_zone_ids
}

output "bucket_names" {
  value = module.storage.bucket_names
}

output "bucket_arns" {
  value = module.storage.bucket_arns
}

output "appliance_backup_bucket" {
  description = "The bucket appliances push their backups to, or null in a stage that takes none."
  value       = one(module.appliance_backups[*].bucket_name)
}

output "chain" {
  description = "Consumed by the apps workspace so chain configuration lives in one place per stage."
  value       = var.chain
}

output "signer_allowed_sources" {
  description = "Consumed by the apps workspace, which builds the signing service's route from it."
  value       = module.appliance_machines.signer_sources
}

output "openbao_internal_address" {
  value = module.openbao.internal_address
}

output "log_forwarding" {
  description = "The Firehose ARN and role the apps root passes to every service, so their log groups ship to Grafana the same way this root's do. Null when the stage does not forward logs."
  value       = local.log_forwarding
}

output "openbao_public_url" {
  value = module.openbao.public_url
}

# --- Public material returned by the provision Lambda ---

output "service_dids" {
  description = "Service name to did:key. Stable across task restarts, which is the point of injecting identity keys rather than letting services generate them."
  value       = try(local.seed.dids, {})
}

output "payer_address" {
  description = "The Filecoin Pay payer, the PAYER_ADDRESS of every Piri node: payer_address where the stage sets it, otherwise the address of signing-service/signing-key."
  value       = local.payer_address
}

output "signing_service_key_address" {
  description = "Address of signing-service/signing-key, the key the signing service signs with. It is the payer only where the stage sets no payer_address; otherwise it is a session key the payer grants, and it holds no funds."
  value       = local.signing_service_key_address
}

output "wallet_addresses" {
  description = "Wallet name to EIP-55 address, for the wallets the seed phase minted. Each needs FIL for gas, tFIL on Calibration. Where the stage sets payer_address, the signing-service/signing-key entry is left out, because that key is no longer the payer; payer_address and signing_service_key_address name both."
  value       = local.wallet_addresses
}

output "secret_arns" {
  description = "Service to key name to the full ARN of the Secrets Manager secret holding it. Empty until the seed phase has run a build that keeps the keys there."
  value       = try(local.seed.secrets, {})
}

output "databases" {
  value = try(local.seed.databases, [])
}

output "created_parameters" {
  description = "Parameters minted by the most recent apply. Empty on a steady-state apply, which is how you confirm nothing was regenerated."
  value       = try(local.seed.created, [])
}

output "openbao_initialised" {
  value = try(jsondecode(aws_lambda_invocation.vault.result).initialised, false)
}

output "appliance_keys" {
  description = "Transit key names this stage holds, one per live appliance region. Empty after adding a region label means the vault phase did not run or did not see the label."
  value       = try(jsondecode(aws_lambda_invocation.vault.result).appliance_keys, [])
}

output "retired_appliances" {
  description = "Regions the last vault run destroyed keys for. Those nodes can never unseal again. The result stays in state until the next run, so a non-empty list records that retirement and does not mean this apply destroyed anything."
  value       = try(jsondecode(aws_lambda_invocation.vault.result).retired_appliances, [])
}

output "removed_appliance_machines" {
  description = "Machines, as <region>-<machine>, whose unseal token the last vault run revoked because appliances no longer lists them. The result stays in state until the next run, so a non-empty list records that removal and does not mean this apply revoked anything."
  value       = try(jsondecode(aws_lambda_invocation.vault.result).removed_machines, [])
}

# What a compatibility server site's operator needs to bring the tunnels up.
# The addresses are public, and the key ARNs grant nothing on their own.
output "pandora_vpn_connections" {
  value = module.pandora_vpn.connections
}
