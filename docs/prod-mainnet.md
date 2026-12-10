# Prod on Filecoin mainnet

Prod (central in us-east-2 and the node `prod/us-east-2`) stores data on Filecoin mainnet (chain 314). It uses Forge's
own FWSS v1.7.0 proxy, owned by the mainnet Safe. The Payer wallet pays for storage in axlUSDC, under a custom
storage-terms record, and gives the signing service a 90-day session key, so the signing service holds no funds.
[mainnet-payer.md](mainnet-payer.md) is the Payer wallet owner's runbook for setting up the Payer and renewing the key.

## Contracts

| Contract | Address |
|---|---|
| FWSS proxy (Forge) | _pending deployment_ |
| FWSS view (Forge) | _pending deployment_ |
| FilecoinPay (upstream) | 0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa |
| PDPVerifier (upstream, v3.6.0) | 0xBADd0B92C1c71d02E7d520f64c0876538fa2557F |
| ServiceProviderRegistry (upstream) | 0xf55dDbf63F1b55c3F1D4FA7e339a68AB7b64A5eB |
| SessionKeyRegistry (upstream) | 0x74FD50525A958aF5d484601E252271f9625231aB |
| axlUSDC (6 decimals) | 0xEB466342C4d449BC9f53A865D5Cb90586f405215 |

Forge's proxy reads the upstream contracts from upstream's FWSS proxy `0x8408502033C418E1bbC97cE9ac48E5528F371A9f`.
It proves every 2,880 epochs with a 60-epoch challenge window.

## Accounts

| Role | Address |
|---|---|
| Owner Safe (also the FilBeam controller and beneficiary) | _pending_ |
| Deployer (`fwss-mainnet-deployer`) | _pending_ |
| Payer | _pending_ |
| Payee | 0xB28216B189c41dc5d95657Dd43ff93171f5ecbCD |
| Signing-service session key | _pending_ |
| Delegator transactor | _pending_ |
| piri-0 owner wallet | _pending_ |

## Storage terms

| Field | Value |
|---|---|
| Token | axlUSDC, 6 decimals |
| Price | 4250607, which is 4.250607 axlUSDC per TiB per 30 days |
| Terms id | _pending registration_ |

## Transactions

| Step | Transaction |
|---|---|
| FWSS deployment | _pending_ |
| Ownership transfer to the Safe | _pending_ |
| Storage-terms registration | _pending_ |
| Payer deposit, operator approval, session-key grant | _pending_ |
| piri-0 provider registration | _pending_ |
