# Prod on Filecoin mainnet

Prod (central in us-east-2 and the node `prod/us-east-2`) stores data on Filecoin mainnet (chain 314). It uses Forge's
own FWSS v1.7.0 proxy, owned by the mainnet Safe. The Payer wallet pays for storage in axlUSDC, under a custom
storage-terms record, and gives the signing service a 90-day session key, so the signing service holds no funds.
[mainnet-payer.md](mainnet-payer.md) is the Payer wallet owner's runbook for setting up the Payer and renewing the key.

## Contracts

| Contract | Address |
|---|---|
| FWSS proxy (Forge) | 0xE1Ee0a4c050db89882Feabffd421085084BbDe4e |
| FWSS view (Forge) | 0xE1Ee0a4c050db89882Feabffd421085084BbDe4e, the proxy itself (`viewContractAddress()`) |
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
| Owner Safe (also the FilBeam controller and beneficiary) | 0xF1520Cb7b4EF6deD9177cF9Fb4f939a2618F3B11 |
| Deployer (`fwss-mainnet-deployer`) | 0xF63a18037fC783f61978E3a6230dE491a8446104 |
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
| Salt | 0xa3f700d758af240ebfa3d466fa299db533ee5dd3160b7f05e1457975bd3e7741 |
| Terms id | 0x39ff8622ce536fab3f350aad305483707b714419cf8c312e44addbde8a343e16 |

## Transactions

| Step | Transaction |
|---|---|
| FWSS deployment | 19 contract creations from the deployer, nonces 0 to 18, blocks 6619942 to 6619979. The first is 0xc143a934160c450d6f6f828d5e5bd1eb24386336a9d90d1898fdbe07fe22dbda; the proxy's is 0x1a3ffa62cbf63b93ecff7d6aeb2a634b41bc777ba689370be65d555249645590. [`fwss/josuke.json`](../fwss/josuke.json) records each module's creation transaction |
| Ownership transfer to the Safe | 0x45020368db97d0cafb73a1ed4693256048aac7f5b446c47b12893f702303814e (block 6620287) |
| Storage-terms registration | 0x6216d699979142a2475e36984f0cefca0162164eab9b7dc1e6c020f6dabff541 (block 6620319), executed by the Safe |
| Payer deposit, operator approval, session-key grant | _pending_ |
| piri-0 provider registration | _pending_ |
