# Non-secret per-stage configuration. Every secret lives in SSM and is minted
# by the provision Lambda, so this file is safe to commit.

# Production has its own account and its own delegated zones, so it needs no
# stage label. Service and Ingot names follow the Forge identity RFC. There is
# no zone_name: each service name is a Route53 zone of its own; see main.tf.
hostname_suffix       = "fil-forge.com"
ingot_hostname_suffix = "filonecontent.com"

# Pinned by digest rather than tag, so the image can never move underneath a
# deploy. `make publish STAGE=prod` prints the line to paste here.
provision_image_digest = "sha256:3b3e88505bd9e2f88001584f29a9eb0b6e39b6fb8a9731846bada210080e2193"

# Filecoin mainnet, with Forge's own FWSS proxy, owned by the mainnet Safe.
# Central reads the chain through Glif's anonymous endpoint, as staging does on
# Calibration.
#
# Public on-chain addresses, and a contract redeployment should arrive as a
# reviewable diff. Sources:
#   fwss: Forge's mainnet proxy, recorded in fwss/josuke.json and run from the
#   FilOzone/filecoin-services release fwss/upstream.env pins
#   (docs/fwss-upgrade.md).
#   filecoin_pay, service_provider_registry, usdfc_token: the shared contracts
#   that proxy was deployed against, which its paymentsContractAddress(),
#   serviceProviderRegistry() and usdfcTokenAddress() return.
chain = {
  rpc_url  = "https://api.node.glif.io/rpc/v1"
  chain_id = 314

  contracts = {
    # PLACEHOLDER: the zero address stands in for Forge's mainnet FWSS proxy
    # until it is deployed. Do not merge with it.
    fwss                      = "0x0000000000000000000000000000000000000000"
    filecoin_pay              = "0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa"
    service_provider_registry = "0xf55dDbf63F1b55c3F1D4FA7e339a68AB7b64A5eB"
    usdfc_token               = "0x80B98d3aa09ffff255c3ba4A241111Ff1262F045"
  }
}

# Tokens the fund phase can fund besides USDFC. Prod pays in axlUSDC, Axelar's
# bridged USDC, which prod's storage terms record names.
payment_tokens = {
  axlusdc = { address = "0xEB466342C4d449BC9f53A865D5Cb90586f405215", decimals = 6 }
}

# The appliances this stage serves: each region label and its machines, each
# named by one letter and mapped to its egress IPv4 address. Adding a region
# creates the transit key its node's OpenBao seals against and the IAM user it
# writes backups as. Each machine's unseal token is bound to its address, and
# the signing service admits only the listed addresses, since it signs for the
# payer, as the payer's session key, for whoever reaches it. Removing a machine
# revokes its token.
# Retiring a region moves its label to retired_appliance_regions, which destroys
# the key and the user and revokes every machine's token; a retired label stays
# in that list. docs/appliance-onboarding.md is the procedure for each.
#
# us-east-2 is the IST-1 host's address behind its provider's NAT, the same
# public_ip its pandora VPN site uses (modules/shared/constants).
appliances = {
  us-east-2 = {
    a = "162.43.174.98"
  }
}
