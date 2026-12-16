# Replacing the wallets ahead of a chain move

When a stage moves to another chain, its two wallets, `signing-service/signing-key`
and `delegator/transactor-key`, are replaced, so activity on the new chain has
no link to the old keys. Where the payer grants the signing service a session
key, the payer needs the new signing key's address before the cutover, while
the stage keeps signing on the old chain with the old key until then.

Two phases of the provision Lambda handle this, and no key leaves AWS:

- `make mint-next` mints the replacements beside the live keys and prints
  their addresses.
- `make promote-next` swaps them in at the cutover and redeploys the two
  services that read them.

Rotating the signing key on the same chain is a different procedure:
[signing-key-rotation.md](signing-key-rotation.md).

## What the phases do

**mint-next** creates two secrets in Secrets Manager, each in the encoding its
service reads:

| Secret                                                   | Encoding               |
| -------------------------------------------------------- | ---------------------- |
| `forge-central/<stage>/signing-service/signing-key-next` | 64 hex digits, no `0x` |
| `forge-central/<stage>/delegator/transactor-key-next`    | `0x` and 64 hex digits |

It publishes each address in SSM as
`/forge-central/<stage>/<service>/<key>-next.address`, and returns only the
addresses. It refuses to run while any `-next` secret or address exists, so it
never replaces a key whose address may have been handed out.

The `-next` secrets get no DR replica. They hold no funds and live only until
the cutover. If one is lost, mint again and have the payer grant the new
address.

**promote-next** first checks every `-next` key against the address published
beside it, which is the one the payer granted, and refuses before writing
anything if one differs. Then, for each wallet:

1. It writes the `-next` value onto the live secret and reads it back.
2. It overwrites the live `<key>.address`. The seed phase never overwrites an
   existing address, so nothing else would correct it.
3. It deletes the `-next` secret, with no recovery window, and its address
   parameter.

The live secret keeps its ARN, and the old key stays readable as its
`AWSPREVIOUS` version. The live secret's DR replica follows the new value. A
run that fails part-way can run again: it finishes what the first run left and
skips a wallet it already promoted.

## Procedure

1. **Mint the replacements.** Type `mint` at the prompt:

   ```bash
   make mint-next STAGE=prod
   ```

   The payer grants the printed signing key address on the new chain, with
   the `login` call in
   [signing-key-rotation.md](signing-key-rotation.md#the-grant). Its commands
   read the live key and the chain the stage runs on today, so set the
   variables they need from the replacement key and the new chain instead.
   `fwss/josuke.json` records each FWSS proxy under its chain ID:

   ```bash
   STAGE=prod
   RPC_URL=https://api.node.glif.io/rpc/v1
   CHAIN_ID=$(cast chain-id --rpc-url "$RPC_URL")
   FWSS=$(jq -r --arg chain "$CHAIN_ID" '[.[] | select(.deployments[$chain]) | .address]
     | if length == 1 then .[0] else error("expected one FWSS proxy on chain \($chain), found \(length)") end' \
     fwss/josuke.json)
   REGISTRY=$(cast call "$FWSS" 'sessionKeyRegistry()(address)' --rpc-url "$RPC_URL")
   KEY=$(aws ssm get-parameter --region us-east-2 \
     --name "/forge-central/$STAGE/signing-service/signing-key-next.address" \
     --query Parameter.Value --output text)
   echo "${KEY:?the replacement signing key address is missing}"
   ```

   With these set, build the `login` calldata and run the expiry check from
   that section, with `PAYER` set to the payer's address on the new chain.
   Every expiry must be in the future before step 2.

   Read both addresses again at any time:

   ```bash
   STAGE=prod
   for parameter in signing-service/signing-key-next delegator/transactor-key-next; do
     aws ssm get-parameter --region us-east-2 \
       --name "/forge-central/$STAGE/$parameter.address" \
       --query Parameter.Value --output text
   done
   ```

   Check that the Lambda may delete the `-next` keys and nothing else. The
   first time that grant is used is the cutover. The first line must read
   `allowed` and the second `implicitDeny`:

   ```bash
   ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
   for key in signing-service/signing-key-next signing-service/signing-key; do
     arn=$(aws secretsmanager describe-secret --region us-east-2 \
       --secret-id "forge-central/$STAGE/$key" --query ARN --output text)
     aws iam simulate-principal-policy \
       --policy-source-arn "arn:aws:iam::${ACCOUNT}:role/fc-${STAGE}-provision" \
       --action-names secretsmanager:DeleteSecret --resource-arns "$arn" \
       --query 'EvaluationResults[0].EvalDecision' --output text
   done
   ```

2. **Promote them at the cutover**, once the stage's configuration points at
   the new chain. Type `promote` at the prompt:

   ```bash
   make promote-next STAGE=prod
   ```

   Once the keys are swapped, the script redeploys `signing-service` and
   `delegator` and waits for the cluster to settle. ECS reads a secret only
   when a task starts, and no apply redeploys them, because the secret's ARN
   is the same. Until the new tasks run, the old ones sign with the old keys.

   If a delete fails, the swap itself is complete and the `-next` copies are
   left behind. Running `promote-next` again deletes them and redeploys again.
   If a redeploy fails, the script says so and stops; redeploy by hand:

   ```bash
   STAGE=prod
   for service in signing-service delegator; do
     aws ecs update-service --region us-east-2 --cluster "fc-$STAGE" \
       --service "fc-$STAGE-$service" --force-new-deployment
   done
   AWS_REGION=us-east-2 scripts/wait-services-stable.sh "fc-$STAGE"
   ```

3. **Check the signing key is the one the payer granted.** The value must equal
   the address from step 1:

   ```bash
   aws ssm get-parameter --region us-east-2 \
     --name "/forge-central/$STAGE/signing-service/signing-key.address" \
     --query Parameter.Value --output text
   ```

   Then run the expiry check in
   [signing-key-rotation.md](signing-key-rotation.md#the-grant).

The platform root's `wallet_addresses` output keeps the old addresses until the
seed phase next runs, because Terraform records the seed's result only when its
input changes. Read the addresses from SSM instead, as
`scripts/check-prod-wallet-balances.sh` does.

## Rolling back a promotion

The old key is the live secret's `AWSPREVIOUS` version. To make it current
again, move the `AWSCURRENT` label back to it:

```bash
SECRET=forge-central/prod/signing-service/signing-key
aws secretsmanager list-secret-version-ids --region us-east-2 --secret-id "$SECRET" \
  --query 'Versions[].[VersionId,join(`,`,VersionStages)]' --output text
```

```bash
aws secretsmanager update-secret-version-stage --region us-east-2 \
  --secret-id "$SECRET" --version-stage AWSCURRENT \
  --move-to-version-id "$PREVIOUS_VERSION_ID" --remove-from-version-id "$CURRENT_VERSION_ID"
```

`PREVIOUS_VERSION_ID` and `CURRENT_VERSION_ID` are the IDs the listing marks
`AWSPREVIOUS` and `AWSCURRENT`. The new key then becomes `AWSPREVIOUS`, and
the next write to the secret discards it. Write the old address back to
`signing-key.address` with `aws ssm put-parameter --overwrite`, and redeploy
by hand as step 2 shows. The delegator's `transactor-key` rolls back the same
way.

## Clearing a failed mint

A `mint-next` run that fails part-way leaves some `-next` keys behind, and the
next run refuses. Delete them and run it again, but only if nobody has been
given their addresses. A grant to a deleted key cannot be used.

```bash
STAGE=prod
for key in signing-service/signing-key-next delegator/transactor-key-next; do
  aws secretsmanager delete-secret --region us-east-2 \
    --secret-id "forge-central/$STAGE/$key" --force-delete-without-recovery
done
aws ssm delete-parameters --region us-east-2 --names \
  "/forge-central/$STAGE/signing-service/signing-key-next.address" \
  "/forge-central/$STAGE/delegator/transactor-key-next.address"
```

The forced delete cannot be undone. Check `$STAGE` before running it. A secret
that is already gone is harmless here.

Secrets Manager finishes a forced delete in the background. For a few seconds
afterwards the name reads as marked for deletion, and a `mint-next` or
`promote-next` run fails on it. Wait and run it again.
