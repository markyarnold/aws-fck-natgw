# fck-nat on AWS with Terragrunt.
#
#   make          Interactive: set up, deploy, switch routes, test, clean up.
#   make help     The individual targets, for scripts and CI. D is the
#                 deployment folder: make apply D=deployments/prod

D        ?= deployments/example
REGION   ?= $(or $(AWS_REGION),$(AWS_DEFAULT_REGION))
VPC      ?=
RT       ?=

# Create the S3 state bucket automatically on first use, keep output quiet.
export TG_BACKEND_BOOTSTRAP ?= true
export TG_NO_TIPS ?= true

TG := cd $(D) && terragrunt

.DEFAULT_GOAL := start
.PHONY: start help new discover check init plan apply output routes routes-apply routes-remove test destroy fmt validate

start: ## Interactive set-up and management (the easy way; same as plain `make`)
	@scripts/fck-nat.sh

help: ## Show this help
	@printf "Usage: make <target> [D=deployments/<name>]\n\n"
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@printf "\nThe easy way: run plain 'make' and answer the questions.\n"

new: ## Create deployments/NAME from the example (NAME=...)
	@test -n "$(NAME)" || (echo "Usage: make new NAME=prod-eu-west-2" && exit 1)
	@test ! -e deployments/$(NAME) || (echo "deployments/$(NAME) already exists" && exit 1)
	@mkdir -p deployments/$(NAME)
	@cp deployments/example/terragrunt.hcl deployments/example/deployment.hcl deployments/$(NAME)/
	@echo "Created deployments/$(NAME). Edit deployments/$(NAME)/deployment.hcl, then: make apply D=deployments/$(NAME)"

discover: ## List VPCs (REGION=...), or a VPC's subnets and NAT gateways (VPC=...)
	@scripts/discover.sh $(if $(REGION),-r $(REGION)) $(if $(VPC),-v $(VPC))

check: ## Show which AWS identity and account will be used
	@aws sts get-caller-identity --output table

init: ## terragrunt init (creates the state bucket if needed)
	$(TG) init

plan: ## Show what would change
	$(TG) plan

apply: ## Deploy or update fck-nat, then offer to switch the routes
	$(TG) apply

output: ## Show the deployment's outputs (EIP, ENI, ...)
	$(TG) output

routes: ## Print the route table commands (changes nothing). RT=rtb-a,rtb-b to choose tables
	@scripts/routes.sh -d $(D) $(if $(RT),-r $(RT))

routes-apply: ## Run the route table commands (asks first, saves an undo script)
	@scripts/routes.sh -d $(D) $(if $(RT),-r $(RT)) --apply

routes-remove: ## Take fck-nat out of the route tables (asks first, saves an undo script)
	@scripts/routes.sh -d $(D) $(if $(RT),-r $(RT)) --remove --apply

test: ## End-to-end test from a throwaway private instance
	@scripts/test.sh -d $(D)

destroy: ## Remove fck-nat: first rolls back or removes any route to it, then destroys
	@if [ -t 0 ]; then \
	  scripts/fck-nat.sh destroy $(D); \
	else \
	  scripts/routes.sh -d $(D) --remove || true; \
	  echo "Any route table above still points at fck-nat. If you destroy now, its private subnets lose internet access."; \
	  cd $(D) && terragrunt destroy; \
	fi

fmt: ## Format Terraform and HCL files
	terraform fmt -recursive modules
	terragrunt hcl fmt

validate: ## Offline checks: formatting, terraform validate, script syntax
	terraform fmt -check -recursive modules
	terragrunt hcl fmt --check
	cd modules/fck-nat && terraform init -backend=false -input=false >/dev/null && terraform validate
	bash -n scripts/*.sh
	@if command -v shellcheck >/dev/null; then shellcheck -x scripts/*.sh; else echo "shellcheck not installed; skipped"; fi
