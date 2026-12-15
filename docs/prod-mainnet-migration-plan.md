# Move prod to a Forge-owned mainnet FWSS

## Context

Prod (central in us-east-2, one Piri `piri-0` on node `prod/us-east-2`) runs on Calibration. It uses the legacy FWSS proxy `0x5532…`, pays in USDFC, and its signing-service key is also the payer. Prod moves to Filecoin mainnet with the following setup:

- **FWSS.** Our own FWSS v1.7.0 deployment, owned by a new mainnet Safe. The Safe is also the FilBeam controller and beneficiary.
- **Storage terms.** A custom record: 4.250607 axlUSDC per TiB per 30 days.
- **Payer.** A wallet controlled by the Payer wallet owner, who grants the signing service a session key for 90 days, covering CreateDataSet, AddPieces and SchedulePieceRemovals.
- **Payee.** `0xB28216B189c41dc5d95657Dd43ff93171f5ecbCD`.
- **New on-chain keys.** The signing-service key, the delegator transactor and the Piri owner wallet are replaced. Mainnet activity then has no link to the Calibration identities. Off-chain DIDs and infra secrets stay.
  - The two central keys are minted inside AWS ahead of time, by a new provision-Lambda phase.
  - The Piri wallet is minted at cutover.
- **RPC.**
  - Central uses anonymous Glif mainnet (`https://api.node.glif.io/rpc/v1`), as staging does on Calibration.
  - The node uses the chain.love mainnet websocket with its own token.
- **Data.** Prod's Calibration data is wiped at cutover using the production reset in `docs/reset-apps.md` ("Resetting production"), plus the Piri content in the IST-1 S3 backend. No on-chain cleanup is needed.
- **No staging rehearsal.**

The Payer wallet owner gets **one request**. Everything we can do without them happens first, paid from your burner and MetaMask. The cutover follows their reply.

The plan exists for this one migration. It lives in its own PR, which is closed unmerged when the migration ends. Addresses and transaction hashes go into evergreen docs through the records PR, fil-forge/infra-central#601, which can merge before the migration ends.

### Facts checked on-chain or in code

| Item | Value |
|---|---|
| Upstream mainnet FWSS `0x8408…1A9f` | `VERSION()` = 1.7.0 |
| Mainnet PDPVerifier `0xBADd…557F` | 3.6.0, same version as Calibration's |
| Mainnet FilecoinPay | `0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa` |
| Mainnet SessionKeyRegistry | `0x74FD50525A958aF5d484601E252271f9625231aB` |
| Mainnet ServiceProviderRegistry | `0xf55dDbf63F1b55c3F1D4FA7e339a68AB7b64A5eB` |
| axlUSDC | `0xEB466342C4d449BC9f53A865D5Cb90586f405215`, 6 decimals |
| Storage-terms price | `4250607` |
| Proving | 2880-epoch period (one day), 60-epoch challenge window |
| Provider registration fee | 5 FIL |
| Data-set fee | 0.1 FIL, hardcoded in Piri |
| Proof fee | 0.00023 FIL per TiB per daily proof |
| FWSS deployment gas | 1.18B gas in 19 transactions, about 0.0003 FIL at today's price |

### What the payer pays (FWSS v1.7.0, in axlUSDC)

- **Storage:** 4.250607 per TiB per 30 days, plus 0.12 per data set per 30 days.
- **Per operation:**
  - 0.025 for each data set created
  - 0.008 for each AddPieces call
  - 0.003 for each piece
- **Lifecycle reserve:** 0.5 is locked per data set.
- **Pieces per TiB.** The staging pieces are 8 to 256 MiB. That is 4,096 to 131,072 pieces per TiB, or about 12 to 390 axlUSDC per TiB ingested in per-piece fees alone.
  - The piece fee can exceed the monthly storage price, and Piri's aggregate size decides it.
  - Step 1e measures the real piece size from the 100 TiB test run, and the Payer numbers use that measurement.
- **Operator-approval minimums:**
  - `maxLockupPeriod` of at least 86,400 epochs
  - lockup allowance of at least 0.62 per data set, plus about 4.25 per TiB
  - rate allowance of at least (0.12 + 4.250607 × TiB) / 86,400 per epoch

### FIL

| Wallet | Amount | Source |
|---|---|---|
| Deployer (`fwss-mainnet-deployer`) | 0.01 FIL (deploy, ownership transfer) | your burner |
| MetaMask | 0.1 FIL (create the Safe, execute two Safe transactions) | you |
| Piri owner wallet | 6 FIL: registration, the data-set fee, and a week of gas and proof fees | The Payer wallet owner sends 7 FIL to your burner; you forward 6 at cutover |
| Signing key, delegator transactor | none | none |
| Payer wallet | gas for three or four calls | Payer wallet owner |

**Why 0.01 FIL covers deployment.**
- The deployment plus the ownership transfer uses about 1.2B gas. At today's mainnet gas price of about 200,000 attoFIL per gas unit, that comes to roughly 0.00025 FIL.
- Filecoin accepts a message only if the sender's balance covers `gasLimit × gasFeeCap`. For the largest transaction (the proxy, about 175M gas once the limit is padded) that is about 0.00004 FIL.
- So 0.01 FIL is about 40 times the expected spend.
- If the base fee rises more than 40-fold, the broadcast stops partway with the remaining transactions unsent. Topping up and rerunning with `--resume` continues it.
- The dry run prints the estimate first. If it shows more than 0.005 FIL, top up before broadcasting.
- The Safe's creation and its two transactions cost about the same, so 0.1 FIL in MetaMask is plenty; 0.01 FIL would also do.

## Phase 0: first step

Claude posts a comment on [sc-313](https://app.shortcut.com/filone/story/313), opening with "_Written by Claude._". It explains the new direction:
- The Payer wallet owner controls the mainnet payer.
- The signing key holds no funds and acts only through a 90-day session key.
- Its replacement is minted inside AWS.

## Phase 1: preparation (no Payer involvement)

Steps 1a to 1e run in parallel, and Claude starts **a separate session for each one**. Each session gets a brief with:
- this plan's facts table;
- its step's text;
- what done looks like.

Each session follows the git conventions in its own instructions, and every PR targets `main`. This session tracks the five sessions and gathers their results for the Payer request. Waits are on you only.

**1a. Contracts (a session; you hold the keys, the session prepares the commands and checks the results)**
1. Create the mainnet Safe on safe.filecoin.io with four signers (your MetaMask, your Ledger, Srdjan's burner, Ash's burner) and a threshold of 1.
2. Deploy FWSS v1.7.0 following `docs/fwss-upgrade.md`:483-615:
   1. `scripts/fwss-checkout.sh`
   2. `scripts/fwss-deploy-env.sh <SAFE>` against mainnet
   3. `make erc8167`
   4. `DEPLOYER=$(cast wallet address --account fwss-mainnet-deployer)`, then `forge script script/FWSSDeploy.s.sol --rpc-url "$ETH_RPC_URL" --sender "$DEPLOYER"` as a dry run, which prints the gas estimate
   5. Rerun it with `--account fwss-mainnet-deployer --broadcast --skip-simulation`

   This is the same flow as the Calibration deployment, but with a new account. Calibration used `fwss-deployer`, and reusing it on mainnet would link the two networks. So first create a new account in cast's default keystore with `cast wallet new ~/.foundry/keystores fwss-mainnet-deployer`, which asks for a new password. When the script starts you type that password once, and forge then signs all 19 transactions on its own. The session never sees the password.
3. Send `transferOwnership(SAFE)` with `cast send --account fwss-mainnet-deployer`, which asks for the password once. Verify `owner()`, and accept from the Safe if the contract requires it.
4. Run `scripts/fwss-record-deploy.sh`, `josuke verify` and `josuke check`.
5. The Safe registers `registerStorageTerms((axlUSDC, 6, salt, 4250607))`. A second person recomputes the terms id and the calldata. Verify the record on-chain.

**1b. Central keys (a session: an infra-central PR, then you deploy it)**
1. Add one-off provision phases to `cmd/provision`, with a Make target modelled on `fund-payer`:
   - **`mint-next`** creates `forge-central/prod/signing-service/signing-key-next` and `forge-central/prod/delegator/transactor-key-next` inside AWS. It uses the encodings in `internal/keygen/wallet.go` and publishes only the `…-next.address` parameters.
   - **`promote-next`** copies each `-next` value onto the live secret, overwrites the live `…address` parameter (the seed's `EnsurePublic` won't), and removes the `-next` secrets.
   - Also: extend the Lambda's IAM, bump prod's `provision_image_digest` so prod gets the phases, check what reads the seed's `wallet_addresses` output, and document both phases next to `docs/signing-key-rotation.md`.
2. Run `mint-next` on prod. The new signing-key address goes into the Payer request.

**1c. Images and config (a session)**
1. Bring prod's images up to staging's: the signing service needs `CreateDataSetWithStorageTerms`, and Piri needs `payment_token`, `payee_address` and `storage_terms_id`.
   - Merge the infra-central and infra-nodes promotion PRs.
   - Confirm that the prod Piri digest equals staging's.
2. Draft the infra-central prod tfvars PR against `main`.
   - Set chain 314, the Glif mainnet RPC, the new FWSS proxy and `payment_tokens` for axlUSDC.
   - Mirror every key that fil-forge/infra-central#586 changed for staging.
   - Fix the stale "matches staging" comments.

   **Do not merge.**
3. Draft the infra-nodes PR for `nodes/prod/us-east-2/node.env` and the template:
   - the mainnet contracts, the FWSS view and the chain id;
   - the chain.love wss RPC;
   - `PAYMENT_TOKEN_ADDRESS`, `PAYEE_ADDRESS`, `STORAGE_TERMS_ID`;
   - the `payee_address` and `storage_terms_id` template lines.

   The PR targets `main`. Mirror every key that fil-forge/infra-nodes#489 changed for staging, and fix the stale RUNBOOK lines. `PAYER_ADDRESS` stays a placeholder until the Payer wallet owner replies. **Do not merge.** The `make fund-payer STAGE=prod` instructions no longer apply.
4. Create the node's chain.love mainnet token in the portal (you).

**1d. The Payer runbook (a session; an infra-central `docs/` PR against `main`).**
- It holds everything in the Payer request below.
- It is written for both a Safe (Transaction Builder JSON with calldata) and an EOA (`cast`).
- It covers verification and the 90-day renewal.
- The addresses come in once 1a and 1b finish; the cost numbers come in once 1e finishes.

**1e. Measure piece sizes from the 100 TiB test run (a read-only session).**
- Find the test run's proof sets on-chain.
- Read their piece counts and leaf counts from PDPVerifier, and cross-check them against the IST-1 node's records (Piri logs, database, aggregation config).
- Report the distribution of piece sizes, the maximum aggregate size, and the AddPieces calls per TiB.
- From that, give the per-TiB operation fees and the lockup and rate allowances the Payer needs.

## Phase 2: the Payer request (one message, one reply)

Send it once 1a, 1b, 1d and 1e are finished. It asks the Payer wallet owner to:

1. **Choose the payer wallet** and fund it with FIL for gas and with axlUSDC.
2. **Approve and deposit** axlUSDC into FilecoinPay `0x23b1…4DAa`, using the cost formula above. The Payer wallet owner chooses the amount.
3. **Approve FWSS as operator:** `setOperatorApproval(axlUSDC, <our FWSS>, true, rate, lockup, 86400)`, with the values computed from their budget.
4. **Grant the session key:** `SessionKeyRegistry.login(<new signing key>, <expiry, 90 days>, [three typehashes], "prod")`.
5. **Send 7 FIL to your burner.**
6. **Reply with the payer address and the transaction hashes.**

Claude then checks the result on-chain:
- `accounts(axlUSDC, payer)`
- the operator approval
- `authorizationExpiry` for all three typehashes
- your burner's balance

## Phase 3: finish and cut over (no Payer involvement)

This follows the order in `docs/fwss-upgrade.md` path B and `docs/reset-apps.md` "Resetting production".

1. Put `PAYER_ADDRESS` into the infra-nodes PR. Announce downtime and stop uploads.
2. **Merge the infra-central tfvars PR** and wait for prod's apply. Before the reset, the provision Lambda, the delegator and the signing service must point at mainnet.
3. **Swap the central keys:** run `promote-next`, then `force-new-deployment` on `signing-service` and `delegator`. Check that SSM `signing-key.address` equals the address the Payer granted.
4. **Reset the node.**
   1. Run `scripts/host/reset-apps.sh --production` and type `reset-prod`. It stops reconcile and clears Piri's databases and data directories, including the old keystore.
   2. Clear the Piri content in the IST-1 S3 backend by hand (RUNBOOK:1724-1734).
5. **Reset central:** `make reset-apps STAGE=prod RESET_ARGS=--production`.
6. **New Piri owner wallet.** Remove only `owner_wallet_key` and `owner_wallet_address` from the `piri-0` entry in node OpenBao; `identity_pem` and `sprue_proof` stay. Re-run `keygen.sh`, which fills only missing fields. Claude prints only the address.
7. **Fund and configure the node.**
   1. You forward 6 FIL from your burner to the new wallet.
   2. Write the chain.love token to `external#chain_rpc_token`.
8. **Merge the infra-nodes PR.** On the host:
   1. `git fetch && git reset --hard origin/main`
   2. Continue `docs/reset-apps.md` from step 3: `provision-apps.sh`, the onboarding request, `bin/reset-region-provisioning.ts`, then turn reconcile back on.
9. **Check the registration before any upload.** On-chain, the provider exists with payee `0xB282…cbCD` and the new owner address.
10. **Run `make smoke STAGE=prod` and upload more than 8 MiB.**
    - Within about 90 minutes a data set appears under the storage-terms id, with a rail from the payer to the payee at the expected rate.
    - The first proof can take up to a day.

## After cutover

1. Record the cutover's addresses and transaction hashes in `docs/prod-mainnet.md`, in the records PR if it is still open, otherwise in a follow-up PR. Then close this plan's PR.
2. You raise the Safe threshold.
3. Expiry alerts:
   - [sc-1610](https://app.shortcut.com/filone/story/1610) brings the session-key expiry alert. Until then, set a reminder for grant + 76 days.
   - [sc-110](https://app.shortcut.com/filone/story/110) covers balance and allowance alerts.
4. Later Payer requests are top-ups only: FIL for the Piri wallet after the first weeks, and axlUSDC as usage grows.
5. Staging still uses Glif for central, so no change is needed there.

## Verification

- **On-chain reads with `cast`:**
  - FWSS `owner()`, `VERSION()` and its dependencies.
  - The storage-terms record.
  - The provider's payee and owner.
  - The rail's payer, payee and rate.
  - `authorizationExpiry`.
  - The wallet balances.
- **Central:**
  - `make check` and the provision tests for `mint-next` and `promote-next`.
  - The signing-service logs and the SSM addresses.
- **Node:**
  - Piri logs show the registration, the data set and the first proof.
  - The Grafana dashboards are green.
  - `make smoke STAGE=prod` passes.
