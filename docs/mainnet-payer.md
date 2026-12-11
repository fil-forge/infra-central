# Setting up the prod payer on Filecoin mainnet

Forge's prod storage runs on Filecoin mainnet and is paid in axlUSDC from the payer, a Safe that its owner controls
outside Forge. The Safe keeps a balance in FilecoinPay, lets Forge's warm storage contract (FWSS) charge it within caps
the Safe sets, and lets Forge's signing service sign upload requests for it for 90 days at a time.

The Forge Eng Team prepares every change as a Safe Transaction Builder batch, a JSON file attached to its request
message. The payer wallet owner imports the file into the Safe, checks it and executes it. The first batch sets the
payer up; after that a top-up batch arrives every week or every month.

| Item | Value |
|---|---|
| Network | Filecoin mainnet, chain id 314 |
| axlUSDC (6 decimals) | `0xEB466342C4d449BC9f53A865D5Cb90586f405215` |
| FilecoinPay | `0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa` |
| SessionKeyRegistry | `0x74FD50525A958aF5d484601E252271f9625231aB` |
| Forge's FWSS | `0xE1Ee0a4c050db89882Feabffd421085084BbDe4e` |
| Forge's signing key | `0xEe6ca2269beD33c6BFb8234E683C9C3abe910CE6` |

## What a batch does

Every batch holds four transactions, which land together in one Safe transaction. Amounts are in units of 0.000001
axlUSDC; the request message gives each one in axlUSDC too.

| # | Contract | Call | What the Safe shows |
|---|---|---|---|
| 1 | axlUSDC | `approve` | spender FilecoinPay, amount = the deposit |
| 2 | FilecoinPay | `deposit` | token axlUSDC, to = **the Safe**, amount = the deposit |
| 3 | FilecoinPay | `setOperatorApproval` in the setup, `increaseOperatorApproval` in a top-up | token axlUSDC, operator = Forge's FWSS, and the caps or the increases to them |
| 4 | SessionKeyRegistry | `login` | signer = Forge's signing key, expiry as a Unix time, three permissions, origin `prod` |

- **Transactions 1 and 2** move the deposit from the Safe into its FilecoinPay account. FilecoinPay credits the
  address in `to`, so it must be the Safe itself.
- **Transaction 3 in the setup** approves Forge's FWSS to charge the Safe within two caps: `rateAllowance`, the most it
  may charge per epoch (30 seconds) in storage fees, and `lockupAllowance`, the most it may lock or charge in one-off
  fees. `maxLockupPeriod` is 86400 epochs (30 days).
- **Transaction 3 in a top-up** adds `rateAllowanceIncrease` and `lockupAllowanceIncrease` to the current caps.
- **Transaction 4** lets Forge's signing service sign three kinds of request for the Safe until the expiry: creating a
  data set, adding pieces and scheduling piece removals. The permissions are their typehashes, listed in
  [signing-key-rotation.md](signing-key-rotation.md#the-grant). Each batch moves the expiry to a new date, usually 90
  days ahead, and uploads stop once it passes. The key cannot withdraw or transfer the Safe's funds, but the uploads it
  signs are charged to the Safe up to the caps and the deposit.

## Signing a batch (payer wallet owner)

The same steps apply to the setup and to every top-up.

1. Fund the Safe with the deposit in axlUSDC. The signer who executes the batch pays the gas from their own wallet and
   needs about 1 FIL there.
2. Save the JSON file attached to the request. If it contains `PASTE_THE_SAFE_ADDRESS_HERE`, open it in a text editor
   and replace that text with the Safe's address. Only the setup's first batch can carry it, when the Forge Eng Team
   does not know the address yet.
3. In [safe.filecoin.io](https://safe.filecoin.io), open the Safe on Filecoin mainnet, then Apps, then Transaction
   Builder, and drop the file onto it. The builder warns that the file was modified since it was generated; that is
   expected, because the file carries no checksum.
4. Compare each transaction with the table above and with the values in the request message. Transaction 2 must
   show the Safe's address in `to`. The batch's description gives the session key's expiry date. The builder imports
   a field it cannot read, such as a placeholder left in or a mistyped amount, without a warning, and sends that
   transaction with no call data. FilecoinPay rejects such a call, so the whole batch reverts when executed: nothing
   moves, but the gas is spent. If a value looks wrong, start again from the attached file.
5. Collect the signatures and execute the batch.
6. Reply to the Forge Eng Team with the transaction hash, and with the Safe's address after the first setup.

To use amounts other than the proposed ones, change them in the file before step 3 and say so in the reply. The
deposit goes into `amount` in both transaction 1 and transaction 2; the caps or increases are named fields of
transaction 3.

## What storage costs

FWSS charges the payer in axlUSDC:

| Charge | Amount |
|---|---|
| Storage | 4.250607 per TiB per 30 days |
| Data-set fee | 0.12 per data set per 30 days |
| Creating a data set | 0.025, once |
| Each upload batch (AddPieces call) | 0.008 |
| Each piece | 0.003 |
| Each piece removal request (SchedulePieceRemovals call) | 0.007 |
| Lifecycle reserve | 0.5 per data set, locked while the data set lives and returned when it ends |

Prod is set up with one storage node holding one data set. The upload charges depend on how many pieces a TiB is
split into, which follows the size of the stored objects. Forge's 100 TiB load test of large objects produced pieces
of 233 MiB on average, 4,495 pieces and 466 AddPieces calls per TiB: **17.21 axlUSDC per TiB uploaded**, four times
the monthly storage price. Call it *F* below. This is the low end. Objects under 8 MiB produce pieces of 8 to 16 MiB,
and *F* rises to between 249 and 498 axlUSDC per TiB.

FilecoinPay keeps 30 days of storage charges locked ahead at all times. FWSS collects the upload charges when the
storage node starts its daily proof. If the balance or the lockup allowance can no longer cover a charge, that call
fails: the node stops proving its data, and FWSS deletes a data set that goes 30 days without a proof. The Forge Eng
Team watches both and sends a top-up well before either runs out.

## Choosing the amounts (Forge Eng Team)

The setup sets three numbers. The deposit is money; the two caps limit what FWSS may charge and move no funds.

- **Deposit.** It must cover the storage charges for the period, one more 30 days of storage held locked, the reserve
  and the upload charges:

  ```text
  deposit ≥ (4.250607 × TiB stored + 0.12) × months + (4.250607 × TiB stored + 0.12) + 0.525 + F × TiB uploaded
  ```

- **Monthly cap (rate allowance).** The most FWSS may charge per 30 days in storage and data-set fees. Uploads stop
  once storage would exceed it.
- **Lockup allowance.** It must cover 30 days at the monthly cap, the reserve and creation fee, and every upload charge
  for as long as the approval stands, because FilecoinPay subtracts each upload charge from it for good. Removal
  requests draw on it too.

  ```text
  lockup allowance ≥ monthly cap + 0.525 + F × TiB uploaded
  ```

Add a margin above each minimum, because running out stops the node's proofs.

**Worked example: 90 days, with all data uploaded in the period and *F* = 17.21.** The values are minimums, rounded
up to whole axlUSDC, before the margin.

| Number | Calculation | 1 PiB (1,024 TiB) | 10 PiB | 100 PiB |
|---|---|---|---|---|
| Storage per 30 days | 4.250607 × TiB + 0.12 | 4,352.74 | 43,526.34 | 435,262.28 |
| Upload charges | *F* × TiB | 17,626.83 | 176,268.29 | 1,762,682.88 |
| Deposit | storage per 30 days × 4 + 0.525 + upload charges | 35,039 | 350,375 | 3,503,733 |
| Monthly cap | storage per 30 days | 4,353 | 43,527 | 435,263 |
| Lockup allowance | storage per 30 days + 0.525 + upload charges | 21,981 | 219,796 | 2,197,946 |

A top-up covers the next week or month:

- **Deposit:** the storage charges for the period (a week is 7/30 of the monthly figure) and the upload charges
  expected in it.
- **Rate increase:** 4.250607 axlUSDC per 30 days for each TiB that storage will grow past the current monthly cap;
  0 when it will not.
- **Lockup increase:** the rate increase, for the 30 days FilecoinPay keeps locked, plus the upload charges expected in
  the period.

## Preparing a batch (Forge Eng Team)

[prod-mainnet.md](prod-mainnet.md) records the FWSS proxy and the signing key. Before the setup, check that the proxy
runs FWSS 1.7.0 with this registry and this FilecoinPay:

```bash
export ETH_RPC_URL=https://api.node.glif.io/rpc/v1
FWSS=0xE1Ee0a4c050db89882Feabffd421085084BbDe4e
cast call "$FWSS" 'VERSION()(string)'
cast call "$FWSS" 'sessionKeyRegistry()(address)'
cast call "$FWSS" 'paymentsContractAddress()(address)'
```

The three lines must read `"1.7.0"`, SessionKeyRegistry's address and FilecoinPay's address from the table above.

[scripts/payer-safe-batch.sh](../scripts/payer-safe-batch.sh) writes the batch. It takes amounts in axlUSDC and
converts them to units; the monthly cap and the rate increase are axlUSDC per 30 days, and the batch carries them per
epoch, rounded up. `--from` sets the day the 90-day session key counts from, which should be the day the payer wallet
owner is expected to sign. The script prints a summary of every value for the request message.

The setup, before the Safe's address is known:

```bash
scripts/payer-safe-batch.sh setup --deposit 42050 --monthly-cap 5225 --lockup-allowance 26380 \
  --from 2027-01-04 -o forge-prod-setup.json
```

The deposit then holds `PASTE_THE_SAFE_ADDRESS_HERE`. With `--safe`, the script puts the address in and reads the
Safe's state first: it refuses a Safe that already approved FWSS, because `setOperatorApproval` would overwrite the
caps, and a Safe holding less axlUSDC than the deposit. Use `--safe` once the Safe holds the deposit; before that,
leave it out.

```bash
printf "The payer's Safe address: "
read -r SAFE
scripts/payer-safe-batch.sh setup --safe "$SAFE" --deposit 42050 --monthly-cap 5225 --lockup-allowance 26380 \
  --from 2027-01-04 -o forge-prod-setup.json
```

A top-up always needs the Safe's address:

```bash
scripts/payer-safe-batch.sh topup --safe "$SAFE" --deposit 1100 --rate-increase 0 --lockup-increase 420 \
  --from 2027-02-01 -o forge-prod-topup.json
```

Before writing a top-up, the script prints the Safe's account funds, locked funds and both caps, now and after the
top-up. It refuses the batch when FWSS is not approved yet, or when the unused lockup allowance after the top-up would
exceed the funds not yet locked.

Attach the file to the request message. Every value in it also goes into the message in words (the deposit, the caps
or increases, the expiry date), so the payer's signers can compare what the Safe shows against something other than
the file.

## Checking the result (Forge Eng Team)

These reads change nothing. They use `ETH_RPC_URL`, `FWSS` and `SAFE` from the blocks above.

```bash
AXLUSDC=0xEB466342C4d449BC9f53A865D5Cb90586f405215
FILECOIN_PAY=0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa
REGISTRY=0x74FD50525A958aF5d484601E252271f9625231aB
SIGNING_KEY=0xEe6ca2269beD33c6BFb8234E683C9C3abe910CE6
```

**Deposit.** The first number is the Safe's funds in FilecoinPay, in units:

```bash
cast call "$FILECOIN_PAY" 'accounts(address,address)(uint256,uint256,uint256,uint256)' "$AXLUSDC" "$SAFE"
```

**Caps.** The output is `true`, the rate allowance, the lockup allowance, the two amounts in use and 86400:

```bash
cast call "$FILECOIN_PAY" \
  'operatorApprovals(address,address,address)(bool,uint256,uint256,uint256,uint256,uint256)' \
  "$AXLUSDC" "$SAFE" "$FWSS"
```

**Session key.** Each of the three lines is the expiry:

```bash
for permission in 0x25ebf20299107c91b4624d5bac3a16d32cabf0db23b450ee09ab7732983b1dc9 \
  0x954bdc254591a7eab1b73f03842464d9283a08352772737094d710a4428fd183 \
  0x5415701e313bb627e755b16924727217bb356574fe20e7061442c200b0822b22; do
  cast call "$REGISTRY" 'authorizationExpiry(address,address,bytes32)(uint256)' "$SAFE" "$SIGNING_KEY" "$permission"
done
```
