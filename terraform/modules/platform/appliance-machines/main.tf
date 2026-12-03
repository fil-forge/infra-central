# Derives what the rest of the platform needs from a stage's appliances, in
# either shape. It holds no resources, so its tests plan without a provider.
#
# legacy_appliances is the shape from before each machine had its own unseal
# token, kept until every stage has moved; see
# docs/decisions/2026-12-machines-per-node.md.

variable "appliances" {
  description = "Region label to its machines, each a one-letter suffix and that machine's egress IPv4 address."
  type        = map(map(string))
}

variable "legacy_appliances" {
  description = "Region label to its node's egress IPv4 address, for a stage that does not list machines yet."
  type        = map(string)
}

output "regions" {
  description = "The live region labels, sorted."
  value       = sort(concat(keys(var.appliances), keys(var.legacy_appliances)))
}

output "machines" {
  description = "Each live region's machine suffixes, sorted. Empty for a stage on legacy_appliances."
  value       = { for region, machines in var.appliances : region => keys(machines) }
}

output "vault_input" {
  description = "What the vault phase's input gains: the machines for a stage that lists them, nothing for one on legacy_appliances, whose provision image predates machines."
  value       = length(var.legacy_appliances) > 0 ? {} : { appliance_machines = { for region, machines in var.appliances : region => keys(machines) } }
}

output "signer_sources" {
  description = "The addresses the signing service admits, keyed by <region>-<machine>, or by region for a stage on legacy_appliances."
  value = length(var.legacy_appliances) > 0 ? var.legacy_appliances : merge([
    for region, machines in var.appliances : { for machine, address in machines : "${region}-${machine}" => address }
  ]...)
}
