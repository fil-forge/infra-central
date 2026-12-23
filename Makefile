# Build and publish the provision Lambda image.
#
# The image is pushed by digest and carries no tag at all. The digest is derived
# from the image itself, so it is correct whether or not anything is committed,
# and an identical rebuild produces no Terraform diff. A git SHA names the last
# commit rather than the code that was just built, so two builds against a dirty
# tree would claim the same tag; nothing reads a tag here, so there is none.
#
# There is no CI for this yet: an operator runs the target on their own machine
# with credentials for the target account, then commits the digest it writes.

# .SHELLFLAGS only takes effect on GNU Make 3.82+. macOS ships 3.81 (Apple
# stopped updating make over the license change) and silently ignores it, so
# a recipe whose correctness depends on -e or pipefail sets `set -euo pipefail`
# itself rather than depending on this line.
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

# AWS_ACCOUNT and its derivatives expand lazily so that only the targets that
# reference them (publish, login) call the AWS CLI; `make test` and `make
# check` stay offline.
#
# A value set in this file is not exported, so every target whose script calls
# the AWS CLI passes AWS_REGION explicitly. Otherwise the CLI uses the region of
# the operator's profile, or none at all when credentials come from the
# environment, and cannot find the stage's provision Lambda.
AWS_REGION  ?= us-east-2
AWS_ACCOUNT ?= $(shell aws sts get-caller-identity --query Account --output text)
ECR_REPO    ?= forge-central/provision
ECR_HOST    = $(AWS_ACCOUNT).dkr.ecr.$(AWS_REGION).amazonaws.com
IMAGE       = $(ECR_HOST)/$(ECR_REPO)

# Where the digest is recorded. The file is committed: the stage is planned by a
# workflow, which sees only what is in version control. Staging reads
# image.auto.tfvars, which `make publish` writes. Prod pins its digest in
# terraform.tfvars, so for prod `make publish` prints the line to paste there
# instead. Prod is a separate account with its own ECR repository, so its digest
# comes from publishing there, not from copying staging's.
#
# Staging is the default for every target, and the scripts they call default to
# it too when run directly.
STAGE       ?= staging
ifeq ($(STAGE),prod)
TFVARS      := terraform/envs/$(STAGE)/platform/terraform.tfvars
else
TFVARS      := terraform/envs/$(STAGE)/platform/image.auto.tfvars
endif

METADATA    := build/metadata.json

# Docker Desktop's default builder uses the `docker` driver, which cannot push
# by digest. A dedicated docker-container builder can, and it also cross-builds
# for arm64 from any host.
BUILDER     ?= forge-central

# Lambda reads only a single Docker Image Manifest V2 Schema 2. Left to itself
# buildx writes OCI media types and attaches a provenance attestation, which
# turns the pushed digest into a manifest index; Lambda rejects both.
.PHONY: publish
publish: login builder
	docker buildx build \
	  --builder $(BUILDER) \
	  --platform linux/arm64 \
	  --file build/provision.Dockerfile \
	  --provenance=false \
	  --sbom=false \
	  --output type=image,name=$(IMAGE),push=true,push-by-digest=true,name-canonical=true,oci-mediatypes=false \
	  --metadata-file $(METADATA) \
	  .
	@set -euo pipefail; \
	  digest=$$(jq -r '."containerimage.digest"' $(METADATA)); \
	  if [[ -z "$$digest" || "$$digest" == "null" ]]; then \
	    echo "no digest in $(METADATA); did the push succeed?" >&2; exit 1; \
	  fi; \
	  line=$$(printf 'provision_image_digest = "%s"' "$$digest"); \
	  echo; \
	  echo "  image  $(IMAGE)@$$digest"; \
	  if [[ "$(STAGE)" == prod ]]; then \
	    echo; \
	    echo "Replace the provision_image_digest line in $(TFVARS) with:"; \
	    echo; \
	    echo "  $$line"; \
	    echo; \
	    echo "Commit $(TFVARS) so the deploy workflow for $(STAGE) picks up the new image."; \
	  else \
	    echo "$$line" > $(TFVARS); \
	    echo "  wrote  $(TFVARS)"; \
	    echo; \
	    echo "Commit $(TFVARS) so the deploy workflow for $(STAGE) picks up the new image."; \
	  fi

# Refuses to publish into a stage that has no platform root, such as a mistyped
# one. The check runs while make reads this file, before the login and builder
# prerequisites touch AWS or Docker. Here rather than above the rule so that
# .DEFAULT_GOAL is set: publish is the first target, so a bare `make` runs it
# with MAKECMDGOALS empty.
ifeq ($(wildcard terraform/envs/$(STAGE)/platform),)
ifneq ($(filter publish,$(or $(MAKECMDGOALS),$(.DEFAULT_GOAL))),)
$(error make publish STAGE=$(STAGE): terraform/envs/$(STAGE)/platform does not exist. Publish into staging, the default, or prod)
endif
endif

.PHONY: builder
builder:
	@docker buildx inspect $(BUILDER) >/dev/null 2>&1 \
	  || docker buildx create --name $(BUILDER) --driver docker-container

.PHONY: login
login:
	set -euo pipefail; \
	  aws ecr get-login-password --region $(AWS_REGION) \
	  | docker login --username AWS --password-stdin $(ECR_HOST)

# Move a payment token, USDFC unless --token names another, into the payer's
# FilecoinPay account. Signing happens inside the provision Lambda, so the
# payer key never leaves AWS.
#
# Amounts are overridable:
#   make fund-payer STAGE=staging DEPOSIT=5
#   make fund-payer FUND_ARGS="--rate-allowance 0.2 --force-deposit"
#   make fund-payer FUND_ARGS="--token fftt"   (a token from payment_tokens)
FUND_ARGS ?=
DEPOSIT   ?= 3

.PHONY: fund-payer
fund-payer:
	AWS_REGION=$(AWS_REGION) scripts/fund-payer.sh --stage $(STAGE) --deposit $(DEPOSIT) $(FUND_ARGS)

# Replace the signing key and the delegator's transactor with keys minted in
# advance, inside the provision Lambda. mint-next creates the replacements and
# prints their addresses; promote-next swaps them in and redeploys the services
# that read them. docs/next-keys.md has the procedure.
#
#   make mint-next STAGE=prod
#   make promote-next STAGE=prod
.PHONY: mint-next promote-next
mint-next:
	AWS_REGION=$(AWS_REGION) scripts/next-keys.sh mint --stage $(STAGE)
promote-next:
	AWS_REGION=$(AWS_REGION) scripts/next-keys.sh promote --stage $(STAGE)

# Mint one machine's unseal credential and, in stages that take backups, its
# region's backup key. Each credential already held is skipped, so re-running
# is safe. The region's transit key and backup writer must already exist, which
# means the region committed to appliances and merged. The unseal token is bound
# to the machine's address there. MACHINE names the machine and is required.
#
#   make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a
#   make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a MINT_ARGS=--reissue-unseal-token
#   make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a MINT_ARGS=--reissue-backup-key
REGION     ?=
MACHINE    ?=
MINT_ARGS  ?=

.PHONY: mint-appliance-credentials
mint-appliance-credentials:
	AWS_REGION=$(AWS_REGION) scripts/mint-appliance-credentials.sh --stage $(STAGE) --region $(REGION) $(if $(MACHINE),--machine $(MACHINE)) $(MINT_ARGS)

# Keep a second copy of an appliance OpenBao's root token and recovery key in
# central's OpenBao. The script prompts for both; neither is passed here.
#
#   make store-appliance-root-credentials STAGE=staging REGION=eu-central-3
.PHONY: store-appliance-root-credentials
store-appliance-root-credentials:
	AWS_REGION=$(AWS_REGION) scripts/store-appliance-root-credentials.sh --stage $(STAGE) --region $(REGION)

# Register an appliance with sprue, hilt and the delegator, and return the
# delegation its Ingot needs. Run it once the appliance has provisioned its keys.
#
#   make onboard-appliance REGION=eu-central-3 \
#     PIRI_DID=did:web:piri-0.eu-central-3.staging.fil-forge.com \
#     PIRI_URL=https://piri-0.eu-central-3.staging.fil-forge.com \
#     PIRI_PROOF=piri-proof.txt \
#     PIRI_PATH=eu-central-3,<site>,piri-3,pool-0 LEVEL=2
#
# PIRI_PATH is the Piri's failure domain path, widest first, and LEVEL the path
# index the region's stripes are spread across. Both are optional and recorded
# once; docs/appliance-onboarding.md has the rules.
PIRI_DID      ?=
PIRI_URL      ?=
PIRI_PROOF    ?=
PIRI_PATH     ?=
LEVEL         ?=
ONBOARD_ARGS  ?=

.PHONY: onboard-appliance
onboard-appliance:
	AWS_REGION=$(AWS_REGION) scripts/onboard-appliance.sh --stage $(STAGE) --region $(REGION) \
	  --piri-did $(PIRI_DID) --piri-url $(PIRI_URL) \
	  $(if $(PIRI_PROOF),--piri-proof-file $(PIRI_PROOF),) \
	  $(if $(PIRI_PATH),--piri-path $(PIRI_PATH),) $(if $(LEVEL),--level $(LEVEL),) $(ONBOARD_ARGS)

# Remove a region's Ingot identity from hilt and SSM, so it can be onboarded
# again under a different DID. Run it before re-onboarding, or the onboard phase
# returns the delegation it issued the first time.
#
#   make retire-region STAGE=staging REGION=eu-central-3
RETIRE_ARGS ?=

.PHONY: retire-region
retire-region:
	AWS_REGION=$(AWS_REGION) scripts/retire-region.sh --stage $(STAGE) --region $(REGION) $(RETIRE_ARGS)

# Wipe the apps' state on staging and keep the platform. Reset the
# appliance first; docs/reset-apps.md has the whole order.
#
#   make reset-apps STAGE=staging
#   make reset-apps STAGE=prod RESET_ARGS=--production
RESET_ARGS ?=

.PHONY: reset-apps
reset-apps:
	AWS_REGION=$(AWS_REGION) scripts/reset-apps.sh --stage $(STAGE) $(RESET_ARGS)

.PHONY: test
test:
	go test ./...

# Check a deployed stage over public HTTPS. Not part of `check` or `test`, which
# have to keep passing with no stage deployed and no network.
.PHONY: smoke
smoke:
	scripts/smoke-test.sh $(STAGE)

# Scripts are discovered rather than listed, so one added under scripts/ is checked
# without the recipe being edited. Only tracked files: an untracked script is skipped
# here and caught by CI, which checks out the tree. xargs -r so shellcheck is never
# invoked with no arguments, where it would read stdin and hang.
.PHONY: check
check:
	@set -euo pipefail; \
	  unformatted=$$(gofmt -l cmd internal fwss); \
	if [ -n "$$unformatted" ]; then \
		echo "gofmt needed for:"; echo "$$unformatted"; exit 1; \
	fi
	go vet ./...
# Includes fwss/, whose test validates the FWSS ledger against josuke's schema.
	go test ./...
	tofu -chdir=terraform fmt -check -recursive
	set -euo pipefail; git ls-files -z '*.sh' | xargs -0 -r shellcheck
# The scripts' own tests, each a plain bash file that runs offline and exits
# non-zero on a failed case. Tracked files only, as for shellcheck above.
	set -euo pipefail; git ls-files -z '*.test.sh' | xargs -0 -r -n 1 bash
# Committed dashboards must be in the form scripts/normalise-dashboard.sh writes,
# so a raw UI export with its server-side metadata and whoever-last-saved variable
# selections cannot land. Reads files only: no Grafana credentials, no network.
	scripts/normalise-dashboard.sh --check terraform/envs/grafana/dashboards/*.json
# The stage picker lists alert_stages. They live in two files because the
# dashboards carry Grafana's own ${...} interpolation and so cannot be
# generated, so CI compares them rather than trusting anyone to edit both.
	scripts/check-stage-picker.sh
# The rules that read absence watch the live appliances, which the grafana root
# lists itself because metrics cannot tell a retired appliance from a dead one.
# CI compares the list with the keys of the stages' appliances.
	scripts/check-appliance-regions.sh
# Each module's tofu tests, planned against a mock AWS: the appliances map, the
# signing service's admitted addresses, and the backup bucket's and writer's
# policies.
	set -euo pipefail; for module in platform platform/appliance-backups platform/appliance-machines apps shared/ecs-service; do \
		tofu -chdir=terraform/modules/$$module init -backend=false -input=false >/dev/null; \
		tofu -chdir=terraform/modules/$$module test; \
	done
# The stale-snapshot rule watches the alert_stages that take appliance backups,
# which the grafana root lists itself because it cannot read the platform roots
# that decide it. CI compares the two.
	scripts/check-backup-stages.sh

.PHONY: fmt
fmt:
	gofmt -w cmd internal fwss
	tofu -chdir=terraform fmt -recursive
