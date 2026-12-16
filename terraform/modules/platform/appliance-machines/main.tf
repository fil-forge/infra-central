# Derives what the rest of the platform needs from a stage's appliances. It
# holds no resources, so its tests plan without a provider.

variable "appliances" {
  description = "Region label to its machines, each a one-letter suffix and that machine's egress IPv4 address."
  type        = map(map(string))
}

output "regions" {
  description = "The live region labels, sorted."
  value       = sort(keys(var.appliances))
}

output "machines" {
  description = "Each live region's machine suffixes, sorted."
  value       = { for region, machines in var.appliances : region => keys(machines) }
}

output "vault_input" {
  description = "What the vault phase's input gains: each live region's machines."
  value       = { appliance_machines = { for region, machines in var.appliances : region => keys(machines) } }
}

output "signer_sources" {
  description = "The addresses the signing service admits, keyed by <region>-<machine>."
  value = merge([
    for region, machines in var.appliances : { for machine, address in machines : "${region}-${machine}" => address }
  ]...)
}
