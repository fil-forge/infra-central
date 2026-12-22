# Rotating the signing service's session key

This runbook is for a stage whose payer, a hardware wallet or a Safe multisig,
grants piri-signing-service a session key in the SessionKeyRegistry. Staging's
payer is a Safe, managed through https://safe.filecoin.io/. The signing
service holds that key as `signing-service/signing-key` in Secrets Manager. Each
Piri sends the service's signatures to warm storage (FWSS), which accepts them
only while the payer's grant to the key is in force.

In a stage where `signing-service/signing-key` is the payer itself, rotating the
key means changing the payer, which this runbook does not cover.

To replace the key as part of a move to another chain, mint the new key ahead
of the cutover with `make mint-next` instead, as [next-keys.md](next-keys.md)
describes. The payer grants it before it goes live, so the signing service
never runs without a grant.

## The grant

The payer grants the key three permissions, named by their EIP-712 typehashes.
CreateDataSet covers data sets created under storage terms too: FWSS checks a
`CreateDataSetWithStorageTerms` signature against the same permission.

| Permission            | Typehash                                                             |
| --------------------- | -------------------------------------------------------------------- |
| CreateDataSet         | `0x25ebf20299107c91b4624d5bac3a16d32cabf0db23b450ee09ab7732983b1dc9` |
| AddPieces             | `0x954bdc254591a7eab1b73f03842464d9283a08352772737094d710a4428fd183` |
| SchedulePieceRemovals | `0x5415701e313bb627e755b16924727217bb356574fe20e7061442c200b0822b22` |

Do not grant TerminateService. Piri never asks for it.

A Safe sends each `login` and `revoke` below as a Safe transaction. Build its
calldata on each signer's machine, with `$STAGE`, `$REGISTRY` and `$KEY` set
by the commands below, and propose it in the Transaction Builder with
`$REGISTRY` as the target and a value of 0:

```bash
EXPIRY=$(( $(date +%s) + 90*24*3600 ))
cast calldata 'login(address,uint256,bytes32[],string)' "$KEY" "$EXPIRY" \
  '[0x25ebf20299107c91b4624d5bac3a16d32cabf0db23b450ee09ab7732983b1dc9,0x954bdc254591a7eab1b73f03842464d9283a08352772737094d710a4428fd183,0x5415701e313bb627e755b16924727217bb356574fe20e7061442c200b0822b22]' \
  "$STAGE"
```

The revoke is `cast calldata 'revoke(address,bytes32[],string)'` with the old
key, the same list and the stage.

The grant expires. Once it does, FWSS rejects every AddPieces signature, and
every Piri of the stage stops adding pieces at once. Each Piri retries a batch
for about 3.5 hours and then gives up on it, and its blobs wait unproven until
the batch is freed. infra-nodes' runbook covers that under "Piri is not adding
aggregates on chain".

Read the registry's address from FWSS, so it is the one FWSS checks:

```bash
STAGE=staging
CHAIN=$(tofu -chdir=terraform/envs/$STAGE/platform output -json platform | jq .chain)
RPC_URL=$(jq -r .rpc_url <<<"$CHAIN")
FWSS=$(jq -r .contracts.fwss <<<"$CHAIN")
REGISTRY=$(cast call "$FWSS" 'sessionKeyRegistry()(address)' --rpc-url "$RPC_URL")
# The payer is the wallet every node names as PAYER_ADDRESS in
# infra-nodes, checked out beside this repository. It must be one address.
PAYER=$(sed -n 's/^PAYER_ADDRESS=//p' ../infra-nodes/nodes/"$STAGE"/*/node.env | sort -u)
KEY=$(aws ssm get-parameter --region us-east-2 \
  --name "/forge-central/$STAGE/signing-service/signing-key.address" \
  --query Parameter.Value --output text)
echo "${KEY:?the signing key address is missing}"
```

Every stage runs in us-east-2. Without `--region`, the CLI looks in the
profile's region and reports `ParameterNotFound`.

Check when the grant expires. The registry keeps one expiry per permission, as
a Unix timestamp, and 0 means no grant:

```bash
for permission in \
  0x25ebf20299107c91b4624d5bac3a16d32cabf0db23b450ee09ab7732983b1dc9 \
  0x954bdc254591a7eab1b73f03842464d9283a08352772737094d710a4428fd183 \
  0x5415701e313bb627e755b16924727217bb356574fe20e7061442c200b0822b22; do
  cast call "$REGISTRY" 'authorizationExpiry(address,address,bytes32)(uint256)' \
    "$PAYER" "$KEY" "$permission" --rpc-url "$RPC_URL"
done
```

## Renewing the grant

Renew before the expiry: the payer calls `login` again for the
same key, with a later expiry. `login` overwrites the expiry of each permission
it names, so nothing needs revoking and the signing service needs no deploy.

```text
SessionKeyRegistry.login(KEY, NEW_EXPIRY, [CreateDataSet, AddPieces, SchedulePieceRemovals], ORIGIN)
```

`ORIGIN` is a free-form label, such as the stage name. The registry records it
in its `AuthorizationsUpdated` event and checks nothing about it. Run the
expiry check above afterwards.

Prod's payer is a Safe on mainnet that its owner controls outside Forge. Every
weekly or monthly top-up batch renews its grant, as
[mainnet-payer.md](mainnet-payer.md#what-a-batch-does) describes.

## Rotating the key

1. **Record the old key's address.** The rotation destroys the key, and step 6
   needs its address. Save `$KEY` from the commands above somewhere that
   outlives this shell. If `$KEY` equals `$PAYER`, stop: the key is the payer
   and holds the stage's funds, and deleting it loses them.

2. **Mint the new key.** The seed phase never replaces a key that exists, so
   delete the secret first, exactly as in [Rotating a service
   identity](../README.md#rotating-a-service-identity). In a stage with a DR
   replica, remove the replica first:

   ```bash
   aws secretsmanager remove-regions-from-replication \
     --secret-id "forge-central/$STAGE/signing-service/signing-key" \
     --remove-replica-regions eu-central-1
   aws secretsmanager delete-secret \
     --secret-id "forge-central/$STAGE/signing-service/signing-key" \
     --force-delete-without-recovery
   ```

   The forced delete cannot be undone. Check `$STAGE` before running it. Then
   bump `seed_trigger` in `terraform/envs/<stage>/platform/main.tf` and merge,
   as [Forcing a provision phase to
   re-run](../README.md#forcing-a-provision-phase-to-re-run) describes.

3. **Deploy the signing service.** The merge does this. The platform job mints
   the key and rewrites `signing-service/signing-key.address` in SSM, and the
   apps job that follows it in the same run redeploys the signing service with
   the new secret. From that moment until step 4 lands, the service signs with
   a key that holds no grant, and AddPieces fails on every Piri. Have the
   payer's signers ready before merging. Once the apps job finishes,
   read the new address into `$KEY` again.

4. **Grant the new key.** The payer calls `login` for the new
   address, with all three permissions:

   ```text
   SessionKeyRegistry.login(NEW_KEY, EXPIRY, [CreateDataSet, AddPieces, SchedulePieceRemovals], ORIGIN)
   ```

   Run the expiry check against the new key. All three values must be in the
   future.

5. **Check a Piri can still add pieces.** On a node host, AddRoots must keep
   confirming after the grant landed:

   ```sh
   docker logs "filone-piri-${n:?}" 2>&1 | grep -e 'AddRoots transaction confirmed successfully' | tail -3
   ```

   A Piri with no recent uploads has nothing to add, so pick one that is
   taking traffic. If the batches that failed between steps 3 and 4 do not
   land, follow "Piri is not adding aggregates on chain" in infra-nodes'
   runbook.

6. **Revoke the old key.** The payer calls `revoke` for the
   address recorded in step 1:

   ```text
   SessionKeyRegistry.revoke(OLD_KEY, [CreateDataSet, AddPieces, SchedulePieceRemovals], ORIGIN)
   ```

   Run the expiry check against the old address. All three values must be 0.
