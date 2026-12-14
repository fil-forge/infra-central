# Non-secret per-stage configuration. Every secret in this project lives in SSM
# and is minted by the provision Lambda, so this file is safe to commit.
#
# provision_image_digest is absent here on purpose: `make publish` writes it to
# image.auto.tfvars, so iterating on the Lambda never means editing this file by
# hand.

# The shared staging zones are delegated to Route53 in the sandbox account.
zone_name = "staging.fil-forge.com"

# Service labels follow the Forge identity RFC (upload, auth, revoke, signer,
# delegator and indexer). Ingot uses the parallel filonecontent.com namespace.
hostname_suffix       = "staging.fil-forge.com"
ingot_hostname_suffix = "staging.filonecontent.com"

# Calibration testnet proxy addresses, carried over from smelt's
# environments/staging/smart-contracts.env. Public on-chain addresses, and a
# contract redeployment should arrive as a reviewable diff.
#
# Owned by this workspace rather than by apps, so the services and the fund
# phase read the same values. Sources:
#   fwss: Forge's proxy, recorded in fwss/josuke.json and run from the
#   FilOzone/filecoin-services release fwss/upstream.env pins, or a Forge
#   build of it that fwss/forge-builds.json records (docs/fwss-upgrade.md).
#   filecoin_pay, service_provider_registry, usdfc_token: the shared contracts
#   that proxy was deployed against, which its paymentsContractAddress(),
#   serviceProviderRegistry() and usdfcTokenAddress() return.
chain = {
  rpc_url  = "https://api.calibration.node.glif.io/rpc/v1"
  chain_id = 314159

  contracts = {
    fwss                      = "0x2f4748eD901Cc9Ba95208a8aA078994f957B0651"
    filecoin_pay              = "0x09a0fDc2723fAd1A7b8e3e00eE5DF73841df55a0"
    service_provider_registry = "0x839e5c9988e4e9977d40708d0094103c0839Ac9D"
    usdfc_token               = "0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0"
  }
}

# Tokens the fund phase can fund besides USDFC. FFTT is the Fil Forge Test
# Token, a 6-decimal stand-in for axlUSDC on Calibration:
#   https://github.com/fil-forge/testnet-token
payment_tokens = {
  fftt = { address = "0xCaBab4e06A411c374d7BCFC8DF0f84D87f5c0d13", decimals = 6 }
}

# The appliances this stage serves: each region label and its machines, each
# named by one letter and mapped to its egress IPv4 address. Adding a region
# creates the transit key its node's OpenBao seals against and the IAM user it
# writes backups as. Each machine's unseal token is bound to its address, and
# the signing service admits only the listed addresses, since it signs for the
# payer, as the Safe's session key, for whoever reaches it. Removing a machine revokes its token.
# Retiring a region moves its label to retired_appliance_regions, which destroys
# the key and the user and revokes every machine's token; a retired label stays
# in that list. docs/appliance-onboarding.md is the procedure for each.
#
# eu-central-3 is the Servers.com host in fil-forge/infra-nodes
# (terraform/envs/staging/eu-central-3/main.tf). Machine a is the active
# machine and b its standby.
appliances = {
  eu-central-3 = {
    a = "23.83.66.244"
    b = "172.255.232.182"
  }
}
retired_appliance_regions = ["pilot-mad"]
