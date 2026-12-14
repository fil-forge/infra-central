# Prod on Filecoin mainnet

Prod (central in us-east-2 and the node `prod/us-east-2`) stores data on Filecoin mainnet (chain 314). It uses Forge's
own FWSS proxy, owned by the mainnet Safe, which runs the zero piece-fee build of v1.7.0 and charges nothing to add or
remove pieces ([fwss-upgrade.md](fwss-upgrade.md#the-zero-piece-fee-build)). The Payer wallet pays for storage in
axlUSDC, under a custom storage-terms record, and gives the signing service a 90-day session key, so the signing
service holds no funds.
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
| Payer | 0x34f143468CAF0961f0b700aB3A07b20963166719, a Safe multisig controlled by the Payer wallet owner |
| Payee | 0xB28216B189c41dc5d95657Dd43ff93171f5ecbCD |
| Signing-service session key | 0xEe6ca2269beD33c6BFb8234E683C9C3abe910CE6, held as `signing-key-next` until the cutover ([next-keys.md](next-keys.md)) |
| Delegator transactor | 0xb4A130B9756fd8d2b6b3A548aAA00cd07D6eeaE3, held as `transactor-key-next` until the cutover |
| piri-0 owner wallet | 0xA3A280bdb5c82Ecc9eD9ed44CF7656Da04E28078, provider 62 in ServiceProviderRegistry |

## Storage terms

| Field | Value |
|---|---|
| Token | axlUSDC, 0xEB466342C4d449BC9f53A865D5Cb90586f405215 |
| Token decimals | 6 |
| Price | 4250607, which is 4.250607 axlUSDC per TiB per 30 days |
| Salt | 0xa3f700d758af240ebfa3d466fa299db533ee5dd3160b7f05e1457975bd3e7741 |
| Terms id | 0x39ff8622ce536fab3f350aad305483707b714419cf8c312e44addbde8a343e16 |

The Piri node's `pdp.storage_terms_id` is the terms id. [`fwss/storage-terms.json`](../fwss/storage-terms.json)
holds the same record.

### Check the record

Each value above can be checked against sources outside this repository, with read-only calls.

**The token is Axelar's USDC on Filecoin.** Axelar's asset registry lists the address for USDC on Filecoin, and the
contract reports 6 decimals:

```bash
curl -s https://api.axelarscan.io/api/getAssets \
  | jq -r '.[] | select(.denom == "uusdc") | .addresses.filecoin.address'   # 0xEB466342C4d449BC9f53A865D5Cb90586f405215
export ETH_RPC_URL=https://api.node.glif.io/rpc/v1
cast call 0xEB466342C4d449BC9f53A865D5Cb90586f405215 'decimals()(uint8)'    # 6
```

**The price is the agreed 4.250607 axlUSDC per TiB.** The record stores it in the token's smallest unit, so the
agreed price times 10^6 must equal the record's price. FWSS bills it per 86,400 epochs, which is 30 days.

```bash
echo '4.250607 * 10^6' | bc                                                   # 4250607.000000
```

**The proxy holds the record, enabled, and the id is derived from these four fields.** The terms id is
`keccak256(abi.encode(keccak256("filecoin.FWSS.StorageTerms.v1"), token, decimals, salt, price))`, so the same four
fields always give the same id, and any other field gives another id:

```bash
FWSS=0xE1Ee0a4c050db89882Feabffd421085084BbDe4e
TOKEN=0xEB466342C4d449BC9f53A865D5Cb90586f405215 DECIMALS=6 PRICE=4250607
SALT=0xa3f700d758af240ebfa3d466fa299db533ee5dd3160b7f05e1457975bd3e7741
TERMS_ID=0x39ff8622ce536fab3f350aad305483707b714419cf8c312e44addbde8a343e16
cast keccak "$(cast abi-encode 'f(bytes32,address,uint8,bytes32,uint96)' \
  "$(cast keccak 'filecoin.FWSS.StorageTerms.v1')" "$TOKEN" "$DECIMALS" "$SALT" "$PRICE")"   # equals TERMS_ID
cast call "$FWSS" 'getStorageTermsId((address,uint8,bytes32,uint96))(bytes32)' \
  "($TOKEN,$DECIMALS,$SALT,$PRICE)"                                          # equals TERMS_ID
cast call "$FWSS" 'getStorageTerms(bytes32)((address,uint8,bytes32,uint96),bool)' "$TERMS_ID"
# (0xEB466342C4d449BC9f53A865D5Cb90586f405215, 6, 0xa3f7…7741, 4250607) and true
```

**The owner Safe registered it.** The registration transaction was sent to the Safe, which called the proxy. Its
receipt carries the proxy's `StorageTermsRegistered` event with the terms id as the indexed topic:

```bash
cast receipt 0x6216d699979142a2475e36984f0cefca0162164eab9b7dc1e6c020f6dabff541 --json \
  | jq -r '.to, (.logs[] | select(.address == "0xe1ee0a4c050db89882feabffd421085084bbde4e") | .topics[1])'
# 0xf1520cb7b4ef6ded9177cf9fb4f939a2618f3b11, then the terms id
cast call "$FWSS" 'owner()(address)'                                         # 0xF1520Cb7b4EF6deD9177cF9Fb4f939a2618F3B11
```

## Transactions

| Step | Transaction |
|---|---|
| FWSS deployment | 19 contract creations from the deployer, nonces 0 to 18, blocks 6619942 to 6619979. The first is 0xc143a934160c450d6f6f828d5e5bd1eb24386336a9d90d1898fdbe07fe22dbda; the proxy's is 0x1a3ffa62cbf63b93ecff7d6aeb2a634b41bc777ba689370be65d555249645590. [`fwss/josuke.json`](../fwss/josuke.json) records each module's creation transaction |
| Ownership transfer to the Safe | 0x45020368db97d0cafb73a1ed4693256048aac7f5b446c47b12893f702303814e (block 6620287) |
| Storage-terms registration | 0x6216d699979142a2475e36984f0cefca0162164eab9b7dc1e6c020f6dabff541 (block 6620319), executed by the Safe |
| Zero piece-fee upgrade | Two modules and the migration from the deployer, nonces 20 to 22, block 6623381. Announced in 0x8eb59431cb0db716a3c7dc5600a626eb8f3d53c3e602ec546f25db9816dc4e64 (block 6623399) and migrated in 0x3dd9376ea63324e9109599ac7d5d59b49a068614dc0185a0db8dca95f13e6397 (block 6623427), both executed by the Safe |
| Payer deposit, operator approval, session-key grant | 0x133499d6e8eeacdf95e2e02b1a1a52a775b40f19b5ae11b53f71af688c400095 (block 6623712), executed by the Payer Safe |
| piri-0 provider registration | 0x4900e258d4b7a8613fab533c04bb2b33614aa1eb5da8bfffcbd5a323c3ef5d6a (block 6626518), sent by the owner wallet; provider id 62 |
| First data set | 0x9d61a949629f0e07973e96456a227bcdcb94e9bb0d9a495d98c669e6f9e125ad (block 6626520), piri-0 as service provider and the Payer Safe as payer, after the zero piece-fee upgrade |
