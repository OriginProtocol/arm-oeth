-include .env

.EXPORT_ALL_VARIABLES:
MAKEFLAGS += --no-print-directory

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                 VARIABLES                                    ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

DEPLOY_SCRIPT   := script/deploy/DeployManager.s.sol
DEPLOY_BASE     := --account deployerKey --sender $(DEPLOYER_ADDRESS) --broadcast --slow

# Network used by `simulate` and `update-deployments`: mainnet (default) or base.
NETWORK         ?= mainnet
NETWORK_URL_mainnet = $(MAINNET_URL)
NETWORK_URL_base    = $(BASE_URL)
NETWORK_URL         = $(NETWORK_URL_$(NETWORK))

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                 COMPILERS                                    ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Build, test, coverage and gas run on Solar (~1s full build). Anything that deploys or simulates a
# deployment runs on solc: that is the bytecode that goes on-chain and gets verified.
SOLAR           := solar:0.3.1
SOLC            := 0.8.36

# Foundry release used by `make install` and by CI. CI reads FOUNDRY, SOLAR and SOLC from this file
# (.github/actions/setup), so this is the only place to bump them.
FOUNDRY         := v1.11.0

# FOUNDRY_SOLC / DAPP_SOLC from the shell or .env override `--use`, so never pass them to forge.
unexport FOUNDRY_SOLC FOUNDRY_SOLC_VERSION DAPP_SOLC DAPP_SOLC_VERSION

# out/ and cache/ are shared by both compilers, and forge reuses artifacts built by the other one.
# OUT_COMPILERS lists the compilers that built out/, named like `--use` ("0.8.36", "solar:0.3.1").
OUT_COMPILERS   = grep -rhoE --include='*.json' '[0-9]+\.[0-9]+\.[0-9]+\+commit\.[0-9a-f]+(\.solar\.[0-9]+\.[0-9]+\.[0-9]+)?' out 2>/dev/null \
                  | sed -E 's/.*\.solar\./solar:/; s/\+commit\..*//' | sort -u

# Wipe out/ and cache/ if they hold artifacts from any compiler other than $(1).
define fresh-out
	@if $(OUT_COMPILERS) | grep -qvxF '$(1)'; then \
		echo "out/ holds artifacts from another compiler than $(1): removing out/ and cache/"; \
		rm -rf out cache; \
	fi
endef

# Deployments: always start from scratch, build with solc, and refuse to go on if out/ holds anything else.
define build-solc
	rm -rf out cache
	forge build --use $(SOLC)
	@found="$$($(OUT_COMPILERS))"; if [ "$$found" != "$(SOLC)" ]; then \
		echo "ERROR: out/ must be built by solc $(SOLC) only, found: $$found"; exit 1; \
	fi
endef

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                  DEFAULT                                     ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

default:
	forge fmt
	$(call fresh-out,$(SOLAR))
	forge build --use $(SOLAR)

install:
	foundryup --install $(FOUNDRY)
	forge soldeer install
	pnpm install

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                   CLEAN                                      ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

clean:
	rm -rf broadcast cache out
	find build -name '*fork*' -delete 2>/dev/null || true

clean-crytic:
	find . -type d -name crytic-export -exec rm -rf '{}' +

clean-all: clean clean-crytic
	rm -rf dependencies node_modules soldeer.lock pnpm-lock.yaml lcov.info coverage artifacts hardhat-node_modules

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                   TESTS                                      ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Base test command
test-base:
	$(call fresh-out,$(SOLAR))
	forge test --use $(SOLAR) --summary --fail-fast --show-progress -vvv

# Run all tests (excluding fuzzers by default). Smoke tests run last through test-smoke: they need a full
# build first (they deploy script artifacts from out/) and isolation off.
test:
	FOUNDRY_NO_MATCH_CONTRACT=Fuzzer FOUNDRY_NO_MATCH_PATH='test/smoke/**' $(MAKE) test-base
	$(MAKE) test-smoke

# Run tests matching a function name: make test-f-testSwap
test-f-%:
	FOUNDRY_MATCH_TEST=$* $(MAKE) test-base

# Run tests matching a contract name: make test-c-LidoARM
test-c-%:
	FOUNDRY_MATCH_CONTRACT=$* $(MAKE) test-base

# Run tests by category
test-unit:
	FOUNDRY_MATCH_PATH='test/unit/**' $(MAKE) test-base

test-fork:
	FOUNDRY_MATCH_PATH='test/fork/**' $(MAKE) test-base

test-fork-base:
	FOUNDRY_MATCH_PATH='test/fork/base/**' $(MAKE) test-base

# Isolation off: on forge 1.10.1 and later, the deployment of script 046 runs out of gas under isolate mode.
test-smoke:
	$(call fresh-out,$(SOLAR))
	forge build --use $(SOLAR)
	FOUNDRY_ISOLATE=false FOUNDRY_MATCH_PATH='test/smoke/**' $(MAKE) test-base

test-smoke-base:
	$(call fresh-out,$(SOLAR))
	forge build --use $(SOLAR)
	FOUNDRY_ISOLATE=false FOUNDRY_MATCH_PATH='test/smoke/base/**' $(MAKE) test-base

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                              INVARIANT TESTS                                 ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Run a single invariant test: make test-invariant-lido
test-invariant-%:
	$(eval CONTRACT := $(shell echo $* | awk '{print toupper(substr($$0,1,1)) substr($$0,2)}')ARM)
	FOUNDRY_INVARIANT_FAIL_ON_REVERT=true FOUNDRY_MATCH_CONTRACT=FuzzerFoundry_$(CONTRACT) $(MAKE) test-base

# Run all invariant tests
test-invariants:
	$(MAKE) test-invariant-lido
	$(MAKE) test-invariant-ethena

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                 COVERAGE                                     ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Skipped by coverage, gas and snapshot: the smoke tests. They need a prior build and isolation off (see
# test-smoke), and turning isolation off here would change the gas figures of everything else.
SKIP_SMOKE      := --no-match-path 'test/smoke/**'

coverage:
	$(call fresh-out,$(SOLAR))
	forge coverage --use $(SOLAR) --report lcov $(SKIP_SMOKE)

coverage-html: coverage
	genhtml ./lcov.info -o coverage --branch-coverage

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                   GAS                                        ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Gas figures below come from Solar bytecode, not from the solc bytecode that gets deployed.

gas:
	$(call fresh-out,$(SOLAR))
	forge test --use $(SOLAR) --gas-report $(SKIP_SMOKE)

# Per-swap gas snapshots. `--isolate` runs each swap as its own transaction so storage warmed during
# setUp() is cold again, making the recorded gas realistic and comparable between calls.
gas-swap:
	$(call fresh-out,$(SOLAR))
	forge test --use $(SOLAR) --match-contract SwapGas --isolate

snapshot:
	$(call fresh-out,$(SOLAR))
	forge snapshot --use $(SOLAR) $(SKIP_SMOKE)

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                  DEPLOY                                      ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Deployments always rebuild from scratch with solc $(SOLC), never Solar (see COMPILERS above).
deploy-mainnet:
	$(build-solc)
	@forge script $(DEPLOY_SCRIPT) --use $(SOLC) --rpc-url $(MAINNET_URL) $(DEPLOY_BASE) --verify -vvvv

deploy-base:
	$(build-solc)
	@forge script $(DEPLOY_SCRIPT) --use $(SOLC) --rpc-url $(BASE_URL) $(DEPLOY_BASE) --verify -vvvv

deploy-local:
	$(build-solc)
	@forge script $(DEPLOY_SCRIPT) --use $(SOLC) --rpc-url $(LOCAL_URL) $(DEPLOY_BASE) -vvvv

deploy-testnet:
	$(build-solc)
	@forge script $(DEPLOY_SCRIPT) --use $(SOLC) --rpc-url $(TESTNET_URL) --broadcast --slow --unlocked -vvvv

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                 SIMULATE                                     ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Stop on an unknown network or a missing RPC URL, before anything is rebuilt.
check-network:
	@if [ -z "$(NETWORK_URL)" ]; then \
		echo "ERROR: NETWORK '$(NETWORK)' is not mainnet or base, or its RPC URL is not set in .env"; exit 1; \
	fi

# Simulate deployment on a fork: make simulate (mainnet) or make simulate NETWORK=base
simulate: check-network
	$(build-solc)
	@forge script $(DEPLOY_SCRIPT) --use $(SOLC) --fork-url $(NETWORK_URL) -vvvv

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                            UPDATE DEPLOYMENTS                                ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Only reads on-chain governance state and rewrites build/deployments-<chainId>.json: no bytecode is deployed.
# make update-deployments (mainnet) or make update-deployments NETWORK=base
update-deployments: check-network
	$(call fresh-out,$(SOLAR))
	forge build --use $(SOLAR)
	@forge script script/automation/UpdateGovernanceMetadata.s.sol --use $(SOLAR) --fork-url $(NETWORK_URL) -vvvv

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                  VERIFY                                      ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Compare local contract with deployed bytecode
# Usage: make match file=src/contracts/Proxy.sol addr=0xCED...
SHELL := /bin/bash
match:
	@if [ -z "$(file)" ] || [ -z "$(addr)" ]; then \
		echo "Usage: make match file=<path> addr=<address>"; \
		exit 1; \
	fi
	@name=$$(basename $(file) .sol); \
	diff <(forge flatten $(file)) <(cast source --flatten $(addr)) \
	&& printf "✅ Success: Local contract %-20s matches deployment at $(addr)\n" "$$name" \
	|| printf "❌ Failure: Local contract %-20s differs from deployment at $(addr)\n" "$$name"

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                  UTILS                                       ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# Print a frame with centered text: make frame text="SECTION NAME"
frame:
	@if [ -z "$(text)" ]; then echo "Usage: make frame text=\"SECTION NAME\""; exit 1; fi
	@awk -v t="$(text)" 'BEGIN { \
		w=78; \
		printf "// ╔"; for(i=0;i<w;i++) printf "═"; print "╗"; \
		pad=int((w-length(t))/2); \
		printf "// ║"; for(i=0;i<pad;i++) printf " "; printf "%s", t; \
		for(i=0;i<w-pad-length(t);i++) printf " "; print "║"; \
		printf "// ╚"; for(i=0;i<w;i++) printf "═"; print "╝"; \
	}'

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║                                  PHONY                                       ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

.PHONY: test test-base test-unit test-fork test-fork-base test-smoke test-smoke-base test-invariants \
        coverage coverage-html gas snapshot \
        deploy-mainnet deploy-base deploy-local deploy-testnet simulate check-network \
        update-deployments match clean clean-crytic clean-all install frame
