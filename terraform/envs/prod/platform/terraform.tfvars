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

# Calibration testnet, with the proxy addresses staging uses, for the
# first prod stack's test run. Prod moves to mainnet with the Forge contracts
# from FIL-1277; see docs/decisions/2026-10-prod-first-stack.md.
#
# Public on-chain addresses, and a contract redeployment should arrive as a
# reviewable diff. Sources:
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
    fwss                      = "0x55325AB46CDAB0FbDef559c810cd6bc95cBFEfFd"
    filecoin_pay              = "0x09a0fDc2723fAd1A7b8e3e00eE5DF73841df55a0"
    service_provider_registry = "0x839e5c9988e4e9977d40708d0094103c0839Ac9D"
    usdfc_token               = "0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0"
  }
}

# The appliances this stage serves: each region label and its machines, each
# named by one letter and mapped to its egress IPv4 address. Adding a region
# creates the transit key its node's OpenBao seals against and the IAM user it
# writes backups as. Each machine's unseal token is bound to its address, and
# the signing service admits only the listed addresses, since it signs with the
# payer key for whoever reaches it. Removing a machine revokes its token.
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
