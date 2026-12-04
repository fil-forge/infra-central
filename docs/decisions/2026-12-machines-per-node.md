# Each machine of a node holds its own unseal token

> **Update 2026-12-04:** Both stages finished the takeover, so central no longer reads or revokes a
> region's single token, and the `legacy_appliances` input is gone. Every stage lists its machines.
> The sections below on the single token and the per-stage migration record how the move was made.

A node can run more than one machine. [RFC 47] gives each appliance node an active machine and a
standby that replicates it, and a witness later. Each machine unseals its own OpenBao against
central, so each needs an unseal token that central will accept from wherever that machine
connects. Staging's standby connects from 172.255.232.182 and the active machine from 23.83.66.244.
Prod's two IST-1 machines will probably share one address.

Central gives each machine its own token and token role, bound to that machine's egress address.
The transit key and its policy stay per region, because both Raft members of a node seal against
the same key.

## Machines are listed per region, named by one letter

Each stage's platform tfvars list the machines of each region by a one-letter suffix:

```hcl
appliances = {
  eu-central-3 = {
    a = "23.83.66.244"
    b = "172.255.232.182"
  }
}
```

The suffix matches `^[a-z]$`: `a` and `b` for the two machines, `w` for the witness. Two machines
may list the same address. Machine `b` of `eu-central-3` is `eu-central-3-b`:

| What | Name |
| --- | --- |
| Token role | `auth/token/roles/appliance-unseal-eu-central-3-b` |
| Accessor | `/forge-central/<stage>/appliance/eu-central-3/b/unseal-token.accessor` |
| Transit key and policy | `appliance-unseal-eu-central-3`, shared by the region's machines |

A region label may not end in `-<letter>`. Without that rule, region `foo-a`'s single-machine role
would have the same name as region `foo`'s machine `a`.

A list of addresses with the name derived from the position was rejected. Removing the first entry
would renumber the second, and the next mint would treat the surviving machine as new and revoke
the token it is running on. Naming the token by its address was rejected because a shared address
gives two machines one name, and they would then share one token.

## Each machine is minted, reissued and revoked on its own

`make mint-appliance-credentials STAGE=… REGION=… MACHINE=a` mints machine `a`'s token through its
own role, bound to the address listed for `a`. The rules in
[region onboarding](2026-08-region-onboarding.md#only-the-accessor-is-stored) apply per machine: a
machine whose token is live is skipped, `--reissue-unseal-token` replaces it, and the old token is
revoked last.

The backup key stays per region. The standby reads it from the node's replicated OpenBao, so a mint
for `b` skips it once `a` holds it.

Removing a machine from the map makes the next apply revoke its token and delete its role and
accessor. A machine that is listed and has no token is left alone until someone mints for it.

Retiring a region revokes every machine's token and deletes every machine's role before deleting
the region's parameters.

## A region holds either its single token or per-machine tokens

Every node onboarded before this change holds one token minted through
`appliance-unseal-<region>`, with its accessor at `appliance/<region>/unseal-token.accessor`. That
token goes away only in a step that replaces it:

- **A plain mint while that token is live is refused**, for every machine of the region. The error
  names the command that takes it over, `MACHINE=<the machine running it>
  MINT_ARGS=--reissue-unseal-token`. Minting other machines around it would leave a token behind
  that nothing lists.
- **`--reissue-unseal-token` takes the token over.** It mints the machine's token, records its
  accessor, revokes any earlier token of the machine's own, then revokes the old token and deletes
  the old role and parameter. A machine can hold a token of its own here only when an earlier
  takeover failed to revoke the old one, and the same command finishes that takeover. The dry run
  says that it revokes the region's existing token, so a reissue aimed at the wrong machine is
  visible before it cuts the running machine off.
- **A recorded token that has lapsed** leaves nothing to revoke. A plain mint for any machine
  proceeds and deletes the old role and parameter.

The old role is deleted only together with its token. OpenBao refuses to renew a token whose role
no longer exists, so deleting the role alone would stop a running node from renewing.

The vault phase never treats the old role or accessor as a machine that was removed. A region whose
only token is the old one stays as it is until an operator takes it over.

## Each stage migrates in its own pull request

Staging and prod share the platform module and the operator scripts, and both apply on every merge.
Each stage moves to the per-machine shape in its own pull request, which changes that stage's
`appliances` and bumps its provision Lambda image together, so a stage never runs a Lambda that
does not understand its config. Staging goes first. Prod follows once staging's machines hold their
own tokens.

Until prod migrates, the module also takes the single-address shape in a temporary
`legacy_appliances` input. A stage passes exactly one of the two. A stage on `legacy_appliances`
gets the same vault-phase input, signer addresses and backup users it got before, so its plan stays
empty when staging's migration merges. Converting prod's map inside its root would instead send the
new input to prod's old Lambda. The input and the single-token paths are removed once neither stage
records a single-token accessor.

The vault phase echoes the machines it reconciled, and the Terraform invocation fails when a stage
on the new shape gets no echo, so a stage whose Lambda image lags its config fails its apply
instead of skipping the reconcile.

## Central allowlists that name a node's address

| Allowlist | Where | What changes |
| --- | --- | --- |
| Unseal token role | `token_bound_cidrs`, per machine | One role per machine, described above. |
| Signing service | ALB `source_ip` rules from `signer_allowed_sources` | Admits every machine's address. A shared address yields one rule value. |
| Jump host | `destination_cidrs` in `terraform/envs/jump-host` | Prod only. Two machines behind one address need `address:port` destinations, so the change waits for the second IST-1 machine ([sc-1418]). |
| Pandora site-to-site VPN | customer gateway on the site's `public_ip` | Prod only. A standby behind another address needs its own customer gateway; it waits for the same story. |

Three things a node reaches are not bound to its address. The backup bucket admits a region's IAM
key from anywhere, and binding that key to an address, a
[follow-up](2026-11-appliance-backup-target.md#each-region-writes-with-a-static-access-key), has to
admit every machine of the region. The delegator's allowlist is keyed by the Piri DID. Grafana
ingest authenticates with a token.

## Renewal failures on a running machine raise no alert

"OpenBao cannot unseal" fires when a machine's token is revoked or lapsed, but only at that
machine's next restart. A running machine whose renewal fails raises nothing, so the runbook tells
the operator to check renewal on the machine after each delivery. The alert groups by node; telling
two machines of one node apart needs the machine label from [sc-1552].

[RFC 47]: https://github.com/fil-one/RFC/pull/47
[sc-1418]: https://app.shortcut.com/filone/story/1418
[sc-1552]: https://app.shortcut.com/filone/story/1552
