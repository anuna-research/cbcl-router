# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Anuna Research

.PHONY: all build release shell test eunit demo parser-check pin-check fuzz clean help

all: build

build:
	rebar3 compile

release:
	rebar3 as prod release

shell:
	rebar3 shell

test: eunit

eunit:
	rebar3 eunit

# End-to-end smoke: HTTP ingress -> WS agent -> receipt.
demo:
	./scripts/demo.sh

# Parser parity: pin oracle corpus from cbcl-rs and diff against Lean.
parser-check:
	./scripts/fetch-test-vectors.sh
	echo '(cbcl-vector-diff:run-everything)' | rebar3 lfe repl

# Verify the in-tree cbcl-rs pin matches cbcl-rs.sha.
pin-check:
	./scripts/check-cbcl-rs-pin.sh

# Live fuzz against the Lean cbcl-parse binary.
fuzz:
	python3 scripts/fuzz_against_lean.py

clean:
	rebar3 clean
	rm -rf _build

help:
	@echo "cbcl-router - CBCL router on BEAM (LFE/OTP)"
	@echo ""
	@echo "Targets:"
	@echo "  make build         - Compile LFE + Erlang + Ristretto NIF"
	@echo "  make release       - Build production OTP release"
	@echo "  make shell         - Start interactive rebar3 shell"
	@echo "  make test          - Run eunit suite"
	@echo "  make demo          - End-to-end round trip (ingress -> agent -> receipt)"
	@echo "  make parser-check  - Fetch vectors and diff against Lean oracle"
	@echo "  make pin-check     - Verify cbcl-rs.sha matches in-tree pin"
	@echo "  make fuzz          - Live fuzz against Lean cbcl-parse binary"
	@echo "  make clean         - Remove build artifacts (_build)"
