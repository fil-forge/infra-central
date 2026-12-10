# Setting up the prod payer on Filecoin mainnet

Forge's prod storage runs on Filecoin mainnet and is paid in axlUSDC from the payer wallet, which its owner controls
outside Forge. The payer keeps a balance in FilecoinPay, lets Forge's warm storage contract (FWSS) charge it within
limits the payer sets, and lets Forge's signing service sign upload requests for it for 90 days at a time.

The setup is one pass of five steps, the last a reply to the Forge Eng Team. Steps 2 to 4 are four contract calls. A
Safe signs them as one Transaction Builder batch; a single-key wallet sends them with `cast`. Every month the payer tops
up the deposit and renews the session key, as [Every month](#every-month-top-up-and-renew-the-session-key) describes.

| Item | Value |
|---|---|
| Network | Filecoin mainnet, chain id 314 |
| axlUSDC (6 decimals) | `0xEB466342C4d449BC9f53A865D5Cb90586f405215` |
| FilecoinPay | `0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa` |
| SessionKeyRegistry | `0x74FD50525A958aF5d484601E252271f9625231aB` |
| Forge's FWSS | `0xE1Ee0a4c050db89882Feabffd421085084BbDe4e` |
| Forge's signing key | `0xEe6ca2269beD33c6BFb8234E683C9C3abe910CE6` |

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
storage node starts its daily proof. If the balance or the lockup allowance below can no longer cover a charge, that
call fails: the node stops proving its data, and FWSS deletes a data set that goes 30 days without a proof. The Forge
Eng Team watches both and asks for a top-up well before either runs out.

## Choosing the amounts

The payer sets three numbers. The first is money; the other two are caps on what FWSS may charge, and setting them
moves no funds.

- **Deposit.** The axlUSDC moved into FilecoinPay. It must cover the storage charges for the period, one more 30 days
  of storage held locked, the reserve and the upload charges:

  ```text
  deposit ≥ (4.250607 × TiB stored + 0.12) × months + (4.250607 × TiB stored + 0.12) + 0.525 + F × TiB uploaded
  ```

- **Monthly cap (rate allowance).** The most FWSS may charge per 30 days in storage and data-set fees. Uploads stop
  once storage would exceed it. FilecoinPay counts it per epoch (30 seconds), so the call takes this many units:

  ```text
  rate allowance = ceil(monthly cap × 1,000,000 / 86,400)
  ```

- **Lockup allowance.** The most FWSS may lock or charge in one-off fees. It must cover 30 days at the monthly cap,
  the reserve and creation fee, and every upload charge for as long as the approval stands, because FilecoinPay
  subtracts each upload charge from it for good:

  ```text
  lockup allowance ≥ monthly cap + 0.525 + F × TiB uploaded
  ```

  Removal requests draw on it too. Add a margin above the minimum, because running out stops the node's proofs, and
  plan to raise it as uploads grow.

The maximum lockup period is fixed at 86,400 epochs (30 days), the minimum FWSS accepts.

**Worked example: 90 days, with all data uploaded in the period and *F* = 17.21.** The values are minimums, rounded
up to whole axlUSDC, before the payer's margin.

| Number | Calculation | 1 PiB (1,024 TiB) | 10 PiB | 100 PiB |
|---|---|---|---|---|
| Storage per 30 days | 4.250607 × TiB + 0.12 | 4,352.74 | 43,526.34 | 435,262.28 |
| Monthly cap | the storage per 30 days, in units per epoch | 50,379 | 503,778 | 5,037,758 |
| Upload charges | *F* × TiB | 17,626.83 | 176,268.29 | 1,762,682.88 |
| Deposit | storage per 30 days × 4 + 0.525 + upload charges | 35,039 | 350,375 | 3,503,733 |
| Lockup allowance | monthly cap × 86,400 / 1,000,000 + 0.525 + upload charges | 21,981 | 219,796 | 2,197,946 |

### Calculating your own amounts

The payer wallet owner chooses four inputs and the block below computes the three numbers, in axlUSDC and in the
units the contracts take. Paste it into a terminal (macOS Terminal works) after changing the first four lines:

- `STORED_TIB`: the most data, in whole TiB, the payer will pay to store.
- `UPLOADED_TIB`: the data, in whole TiB, uploaded during the period.
- `MONTHS`: how many 30-day periods the deposit pays for.
- `MARGIN_PERCENT`: the margin added to every amount.

```bash
STORED_TIB=1024
UPLOADED_TIB=1024
MONTHS=3
MARGIN_PERCENT=20
STORAGE_PER_MONTH=$(( 4250607 * STORED_TIB + 120000 ))
UPLOAD_CHARGES=$(( 17213700 * UPLOADED_TIB ))
RATE_ALLOWANCE=$(( (STORAGE_PER_MONTH * (100 + MARGIN_PERCENT) / 100 + 86399) / 86400 ))
DEPOSIT=$(( (STORAGE_PER_MONTH * (MONTHS + 1) + 525000 + UPLOAD_CHARGES) * (100 + MARGIN_PERCENT) / 100 ))
LOCKUP_ALLOWANCE=$(( RATE_ALLOWANCE * 86400 + (525000 + UPLOAD_CHARGES) * (100 + MARGIN_PERCENT) / 100 ))
axlusdc() { printf '%d.%06d axlUSDC, %d units' $(( $1 / 1000000 )) $(( $1 % 1000000 )) "$1"; }
echo "deposit:          $(axlusdc "$DEPOSIT")"
echo "rate allowance:   $RATE_ALLOWANCE units per epoch, at most $(( RATE_ALLOWANCE * 86400 / 1000000 )) axlUSDC per 30 days"
echo "lockup allowance: $(axlusdc "$LOCKUP_ALLOWANCE")"
```

The block uses the measured upload charge of 17.2137 axlUSDC per TiB. With `MARGIN_PERCENT=0` it prints the minimums
in the worked example. A single-key wallet runs it in the same terminal as the commands below, which read
`DEPOSIT`, `RATE_ALLOWANCE` and `LOCKUP_ALLOWANCE` from it.

## Step 1: fund the wallet

Send to the payer wallet:

- **axlUSDC:** the deposit.
- **FIL:** a single-key wallet needs about 1 FIL for gas. A Safe pays no gas itself; the signer
  who executes the batch needs about 1 FIL in their own wallet.

**Check:** a Safe shows both balances on its Assets page. A single-key wallet sets the variables from
[From a single-key wallet](#from-a-single-key-wallet) and runs:

```bash
cast balance "$PAYER" --ether
cast call "$AXLUSDC" 'balanceOf(address)(uint256)' "$PAYER"
```

The first line is the FIL balance. The second is the axlUSDC balance in units of 0.000001.

## Steps 2 to 4

- **Step 2, approve and deposit.** axlUSDC's `approve` lets FilecoinPay take the deposit, and FilecoinPay's `deposit`
  moves it into the payer's account.
- **Step 3, approve FWSS.** FilecoinPay's `setOperatorApproval` lets Forge's FWSS charge the payer within the caps:

  ```text
  setOperatorApproval(axlUSDC, FWSS, true, rate allowance, lockup allowance, 86400)
  ```

- **Step 4, grant the session key.** SessionKeyRegistry's `login` lets Forge's signing service sign three kinds of
  request for the payer until the expiry, 90 days on:

  ```text
  login(signing key, expiry, permissions, "prod")
  ```

  The permissions are CreateDataSet, AddPieces and SchedulePieceRemovals, named by their typehashes in
  [signing-key-rotation.md](signing-key-rotation.md#the-grant). The key cannot withdraw or transfer the payer's
  funds, but the uploads it signs are charged to the payer up to the caps and the deposit.

### From a Safe

The Safe batch is a file, `forge-prod-payer.json`, attached to the Forge Eng Team's request message. It exists only
there: the Forge Eng Team builds it for each request, as [Preparing the request](#preparing-the-request-forge-eng-team)
describes, and this repository does not store it. The batch holds four transactions:

| # | Contract | Call | What the Safe shows |
|---|---|---|---|
| 1 | axlUSDC | `approve` | spender FilecoinPay, amount = the deposit in units |
| 2 | FilecoinPay | `deposit` | token axlUSDC, to = **your Safe**, amount = the deposit in units |
| 3 | FilecoinPay | `setOperatorApproval` | token axlUSDC, operator = Forge's FWSS, approved true, rateAllowance = the rate allowance in units, lockupAllowance = the lockup allowance in units, maxLockupPeriod 86400 |
| 4 | SessionKeyRegistry | `login` | signer = Forge's signing key, the expiry as a Unix time, the three typehashes, origin `prod` |

1. Open the file in a text editor and replace `PASTE_THE_SAFE_ADDRESS_HERE` with the Safe's address. FilecoinPay
   credits the deposit to the address in that field, so it must be the Safe itself.

   The file carries the amounts in the Forge Eng Team's request. To use other amounts, run the block in [Calculating
   your own amounts](#calculating-your-own-amounts) and put the units it prints into the file: the deposit into `amount`
   in transactions 1 and 2, the rate allowance into `rateAllowance` and the lockup allowance into `lockupAllowance` in
   transaction 3. Tell the Forge Eng Team the new amounts in the reply.
2. In [safe.filecoin.io](https://safe.filecoin.io), open the Safe on Filecoin mainnet, then Apps, then Transaction
   Builder, and drop the file onto it. The builder warns that the file was modified since it was generated; that is
   expected, because the file carries no checksum.
3. Compare each transaction with the table above and with the values in the Forge Eng Team's request. Transaction 2 must
   show `deposit` with the Safe's address; anything else means the paste in step 1 went wrong, so start again from the
   file attached to the Forge Eng Team's request. The batch's description gives the session key's expiry date.
4. Create the batch, collect the signatures and execute it. All four land in one transaction.

### From a single-key wallet

Run the block in [Calculating your own amounts](#calculating-your-own-amounts) first, in the same terminal, with the
amounts you chose. `cast` comes with [Foundry](https://getfoundry.sh). Each `cast send` asks the
wallet to sign and prints the transaction hash. Keep the hashes for the reply.

```bash
export ETH_RPC_URL=https://api.node.glif.io/rpc/v1
SIGNER=(--ledger)
AXLUSDC=0xEB466342C4d449BC9f53A865D5Cb90586f405215
FILECOIN_PAY=0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa
REGISTRY=0x74FD50525A958aF5d484601E252271f9625231aB
PERMISSIONS='[0x25ebf20299107c91b4624d5bac3a16d32cabf0db23b450ee09ab7732983b1dc9,0x954bdc254591a7eab1b73f03842464d9283a08352772737094d710a4428fd183,0x5415701e313bb627e755b16924727217bb356574fe20e7061442c200b0822b22]'
FWSS=0xE1Ee0a4c050db89882Feabffd421085084BbDe4e
SIGNING_KEY=0xEe6ca2269beD33c6BFb8234E683C9C3abe910CE6
EXPIRY=$(( $(date +%s) + 90*24*3600 ))
PAYER=$(cast wallet address "${SIGNER[@]}")
echo "payer $PAYER, deposit $DEPOSIT, rate $RATE_ALLOWANCE, lockup $LOCKUP_ALLOWANCE, expiry $(date -r "$EXPIRY")"
```

`SIGNER` signs with a Ledger. For a Foundry keystore account, set it to the account's name instead:

```bash
SIGNER=(--account payer)
```

On Linux, the last line prints the expiry with this instead:

```bash
echo "payer $PAYER, deposit $DEPOSIT, rate $RATE_ALLOWANCE, lockup $LOCKUP_ALLOWANCE, expiry $(date -d "@$EXPIRY")"
```

Check the printed line, then send:

```bash
cast send "${SIGNER[@]}" "$AXLUSDC" 'approve(address,uint256)' "$FILECOIN_PAY" "$DEPOSIT"
cast send "${SIGNER[@]}" "$FILECOIN_PAY" 'deposit(address,address,uint256)' "$AXLUSDC" "$PAYER" "$DEPOSIT"
cast send "${SIGNER[@]}" "$FILECOIN_PAY" 'setOperatorApproval(address,address,bool,uint256,uint256,uint256)' \
  "$AXLUSDC" "$FWSS" true "$RATE_ALLOWANCE" "$LOCKUP_ALLOWANCE" 86400
cast send "${SIGNER[@]}" "$REGISTRY" 'login(address,uint256,bytes32[],string)' \
  "$SIGNING_KEY" "$EXPIRY" "$PERMISSIONS" prod
```

Send them in this order: the deposit fails without the approval before it.

## Checking the result

These reads change nothing and need no signature. Set the variables from the block above, with `PAYER` set to the
Safe's address for a Safe.

**Step 2.** The first number is the deposit in units:

```bash
cast call "$FILECOIN_PAY" 'accounts(address,address)(uint256,uint256,uint256,uint256)' "$AXLUSDC" "$PAYER"
```

**Step 3.** The output is `true`, the rate allowance, the lockup allowance, 0, 0 and 86400:

```bash
cast call "$FILECOIN_PAY" \
  'operatorApprovals(address,address,address)(bool,uint256,uint256,uint256,uint256,uint256)' \
  "$AXLUSDC" "$PAYER" "$FWSS"
```

**Step 4.** Each of the three lines is the expiry:

```bash
for permission in $(tr -d '[]' <<<"$PERMISSIONS" | tr ',' ' '); do
  cast call "$REGISTRY" 'authorizationExpiry(address,address,bytes32)(uint256)' \
    "$PAYER" "$SIGNING_KEY" "$permission"
done
```

## Step 5: reply to the Forge Eng Team

Reply with:

- the payer address;
- the transaction hash of the Safe batch, or of each of the four `cast send` calls;
- the deposit, rate allowance and lockup allowance actually sent, if they differ from the Forge Eng Team's proposal.

The Forge Eng Team runs the checks above and confirms.

## Every month: top up and renew the session key

The Forge Eng Team sends a request each month, and the payer repeats steps 2 to 4 with that month's values:

- **Step 2** deposits the month's axlUSDC: the next month's storage charges and its expected upload charges.
- **Step 3** raises the caps with FilecoinPay's `increaseOperatorApproval`, which adds to the current caps:

  ```text
  increaseOperatorApproval(axlUSDC, FWSS, rate increase, lockup increase)
  ```

  The rate increase covers the storage added this month, and the lockup increase covers 30 days of that and the
  month's upload charges.
- **Step 4** renews the session key with a new expiry, 90 days from the request. `login` overwrites the old expiry, so
  nothing needs revoking. Renewing monthly keeps the grant at least 60 days ahead of its expiry; once it expires,
  uploads stop.

The block below computes the month's amounts from three inputs:

- `STORED_TIB`: the data, in whole TiB, stored at the end of the coming month.
- `ADDED_TIB`: the data, in whole TiB, uploaded during the coming month.
- `MARGIN_PERCENT`: the margin added to every amount.

```bash
STORED_TIB=1024
ADDED_TIB=100
MARGIN_PERCENT=20
UPLOAD_CHARGES=$(( 17213700 * ADDED_TIB ))
DEPOSIT=$(( (4250607 * STORED_TIB + 120000 + UPLOAD_CHARGES) * (100 + MARGIN_PERCENT) / 100 ))
RATE_INCREASE=$(( (4250607 * ADDED_TIB * (100 + MARGIN_PERCENT) / 100 + 86399) / 86400 ))
LOCKUP_INCREASE=$(( RATE_INCREASE * 86400 + UPLOAD_CHARGES * (100 + MARGIN_PERCENT) / 100 ))
axlusdc() { printf '%d.%06d axlUSDC, %d units' $(( $1 / 1000000 )) $(( $1 % 1000000 )) "$1"; }
echo "deposit:          $(axlusdc "$DEPOSIT")"
echo "rate increase:    $RATE_INCREASE units per epoch"
echo "lockup increase:  $(axlusdc "$LOCKUP_INCREASE")"
```

**A Safe** gets `forge-prod-monthly.json`, attached to the month's request, a batch with four transactions: `approve`
and `deposit` as in the first setup, then `increaseOperatorApproval` and `login`. Sign it as in [From a
Safe](#from-a-safe), pasting the Safe's address into the deposit the same way. To use other amounts, put the units the
block prints into the file: the deposit into `amount` in transactions 1 and 2, and the two increases into
`rateAllowanceIncrease` and `lockupAllowanceIncrease` in transaction 3.

**A single-key wallet** runs the block above, sets the variables from [From a single-key
wallet](#from-a-single-key-wallet) in the same terminal, then runs:

```bash
cast send "${SIGNER[@]}" "$AXLUSDC" 'approve(address,uint256)' "$FILECOIN_PAY" "$DEPOSIT"
cast send "${SIGNER[@]}" "$FILECOIN_PAY" 'deposit(address,address,uint256)' "$AXLUSDC" "$PAYER" "$DEPOSIT"
cast send "${SIGNER[@]}" "$FILECOIN_PAY" 'increaseOperatorApproval(address,address,uint256,uint256)' \
  "$AXLUSDC" "$FWSS" "$RATE_INCREASE" "$LOCKUP_INCREASE"
cast send "${SIGNER[@]}" "$REGISTRY" 'login(address,uint256,bytes32[],string)' \
  "$SIGNING_KEY" "$EXPIRY" "$PERMISSIONS" prod
```

Check with [Checking the result](#checking-the-result): the account's funds and both caps went up by the month's
amounts, and all three expiries equal the new one. Reply with the transaction hashes.

## Preparing the request (Forge Eng Team)

Compute the proposed amounts with the block in [Calculating your own amounts](#calculating-your-own-amounts).
[prod-mainnet.md](prod-mainnet.md) records the FWSS proxy and the signing key. Check that the proxy runs FWSS 1.7.0
with this registry and this FilecoinPay before sending:

```bash
export ETH_RPC_URL=https://api.node.glif.io/rpc/v1
cast call "$FWSS" 'VERSION()(string)' # "1.7.0"
cast call "$FWSS" 'sessionKeyRegistry()(address)' # 0x74FD50525A958aF5d484601E252271f9625231aB
cast call "$FWSS" 'paymentsContractAddress()(address)' # 0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa
```

Build the Safe batch in the same terminal, with the variables from [From a single-key wallet](#from-a-single-key-wallet)
except `PAYER` and `SIGNER`. Set `EXPIRY` to 90 days from the day the payer wallet owner is expected to sign:

```bash
for address in "$FWSS" "$SIGNING_KEY"; do cast to-check-sum-address "$address" >/dev/null; done
jq -n --arg axlusdc "$AXLUSDC" --arg pay "$FILECOIN_PAY" --arg registry "$REGISTRY" \
  --arg fwss "$FWSS" --arg deposit "$DEPOSIT" --arg expiry "$EXPIRY" \
  --arg rate "$RATE_ALLOWANCE" --arg lockup "$LOCKUP_ALLOWANCE" \
  --arg login "$(cast calldata 'login(address,uint256,bytes32[],string)' \
    "$SIGNING_KEY" "$EXPIRY" "$PERMISSIONS" prod)" \
  '{version: "1.0", chainId: "314", createdAt: (now * 1000 | floor),
    meta: {name: "Forge prod payer setup",
      description: ("Session key valid until " + ($expiry | tonumber | todate))},
    transactions: [
      {to: $axlusdc, value: "0", data: null,
        contractMethod: {name: "approve", payable: false, inputs: [
          {internalType: "address", name: "spender", type: "address"},
          {internalType: "uint256", name: "amount", type: "uint256"}]},
        contractInputsValues: {spender: $pay, amount: $deposit}},
      {to: $pay, value: "0", data: null,
        contractMethod: {name: "deposit", payable: true, inputs: [
          {internalType: "contract IERC20", name: "token", type: "address"},
          {internalType: "address", name: "to", type: "address"},
          {internalType: "uint256", name: "amount", type: "uint256"}]},
        contractInputsValues: {token: $axlusdc, to: "PASTE_THE_SAFE_ADDRESS_HERE", amount: $deposit}},
      {to: $pay, value: "0", data: null,
        contractMethod: {name: "setOperatorApproval", payable: false, inputs: [
          {internalType: "contract IERC20", name: "token", type: "address"},
          {internalType: "address", name: "operator", type: "address"},
          {internalType: "bool", name: "approved", type: "bool"},
          {internalType: "uint256", name: "rateAllowance", type: "uint256"},
          {internalType: "uint256", name: "lockupAllowance", type: "uint256"},
          {internalType: "uint256", name: "maxLockupPeriod", type: "uint256"}]},
        contractInputsValues: {token: $axlusdc, operator: $fwss, approved: "true",
          rateAllowance: $rate, lockupAllowance: $lockup, maxLockupPeriod: "86400"}},
      {to: $registry, value: "0", data: $login}]}' > forge-prod-payer.json
```

The first three transactions carry their arguments instead of calldata, and the Transaction Builder encodes them on
import. The deposit's `to` is the payer's own address, which the Forge Eng Team learns only from the reply, and the
payer wallet owner may change the amounts.

For the monthly request, run the block in [Every month](#every-month-top-up-and-renew-the-session-key) with the
expected growth, set `EXPIRY` to 90 days from the request, build the batch above again, then swap its operator
approval for the increase:

```bash
jq --arg rate "$RATE_INCREASE" --arg lockup "$LOCKUP_INCREASE" \
  '.transactions[2].contractMethod = {name: "increaseOperatorApproval", payable: false, inputs: [
      {internalType: "contract IERC20", name: "token", type: "address"},
      {internalType: "address", name: "operator", type: "address"},
      {internalType: "uint256", name: "rateAllowanceIncrease", type: "uint256"},
      {internalType: "uint256", name: "lockupAllowanceIncrease", type: "uint256"}]}
   | .transactions[2].contractInputsValues = {token: .transactions[2].contractInputsValues.token,
      operator: .transactions[2].contractInputsValues.operator,
      rateAllowanceIncrease: $rate, lockupAllowanceIncrease: $lockup}
   | .meta.name = "Forge prod monthly top-up"' forge-prod-payer.json > forge-prod-monthly.json
```

Attach the file to the request message. Every value in it also goes into the message in words (the deposit, the caps,
the expiry date), so the payer's signers can compare what the Safe shows against something other than the file.
