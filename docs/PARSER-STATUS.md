# Parser parity — status against cbcl-rs reference

Our LFE parser is compliance-tested against the cbcl-rs test-vector
corpus (the Lean-4-derived JSON oracles) and fuzz-tested against the
live Lean 4 binary at vendor/cbcl-rs/lean-cbcl/.lake/build/bin/cbcl-parse.

Vectors are fetched on demand from `codeberg.org/anuna/cbcl-rs` via
`scripts/fetch-test-vectors.sh` — pinned to a specific commit for
reproducibility. They are not vendored into this repo.

## Compliance on static JSON oracles (156/156)

```
messages/    48/48   simple / dialect / meta / wrapped / canonical
                     serialisation, core + lax performatives,
                     strict-rejection rules
sexpr/       31/31   RFC 9804 CSEXP parse / serialize / round-trip /
                     errors; hinted expressions; leading-zero
                     rejection; binary-input handling
dialects/    20/20   lax message parsing with dialect context,
                     structured dialect-record verification, cross-
                     dialect property checks (all_extend_base,
                     all_have_resources, all_use_ed25519,
                     install-count)
r1-r4/       32/32   R1 no-recursion (direct + indirect), R2
                     resource bounds, R3 core preservation, R4
                     signature / canonical-encoding properties
pipeline/    25/25   template expansion (literal / cond / member /
                     type?), pattern matching, sequence templates,
                     integration + edge-cases
---------
EVERYTHING  156/156 = 100%
```

Run all suites:

```bash
./scripts/fetch-test-vectors.sh          # once per upstream
echo '(cbcl-vector-diff:run-everything)' | rebar3 lfe repl
```

Individual suites: `run-all` (messages), `run-sexpr`, `run-dialects`,
`run-r1r4`, `run-pipeline`.

## Fuzz against the live Lean binary

`scripts/fuzz_against_lean.py` drives three fuzz modes:

```
grammar  count=200 seed=1   ACCEPT=200   divergences=0  ★
random   count=50  seed=42  REJECT=50    divergences=0  ★
mutate   count=200 seed=1   ACCEPT=87    divergences=25
         (ACCEPT=87, REJECT=113; oracle-vs-binary drift — see below)
```

Grammar-directed inputs (valid messages) and random noise both agree
100% between Lean and LFE. Vector mutation surfaces a known
oracle-vs-binary drift.

### Oracle-vs-binary drift

The live Lean binary is **more permissive** than the JSON oracle on
one specific pattern:

```
input:   (ask alice "...")      ← bare "alice", no @-prefix
lean:    ACCEPT
oracle:  REJECT (invalid.json msg-inv-005, error_kind=invalid_agent_id)
LFE:     REJECT (matches oracle)
```

All 25 mutate-mode divergences are variations on this pattern.

This means the oracle JSON was authored under stricter assumptions
than the current Lean binary enforces — bare-symbol recipients in
tell/ask contexts. Choosing between them:

- **Oracle compliance (what we picked):** 156/156 green; rejects
  `(ask alice ...)` per msg-inv-005.
- **Live-binary compliance:** would accept bare-symbol recipients,
  breaks msg-inv-005.

We chose the oracle because it captures the paper-level dialect spec
and because the oracle is the published, version-controlled
artifact. When the Lean binary is updated to re-match, the fuzz
harness will confirm convergence automatically.

## Ongoing regime

The fuzz harness is the stronger ongoing oracle: every grammar
change runs through it; any new divergence is either a bug to fix or
a deliberate spec difference to document.

```bash
./scripts/fuzz_against_lean.py --mode grammar --count 1000
./scripts/fuzz_against_lean.py --mode mutate  --count 1000
./scripts/fuzz_against_lean.py --mode random  --count 1000
```

Each run is reproducible via `--seed N`; failures print the
reproducer input.

## Implementation modules

```
apps/cbcl_router/src/
├── cbcl-parser.lfe       advanced-form parser + Layer 2 dispatch +
│                         strict/lax modes + canonical serialiser
├── cbcl-csexp.lfe        RFC 9804 CSEXP parser + serializer +
│                         round-trip; octet-string, list, hinted
└── cbcl-vector-diff.lfe  differential harness, per-suite dispatch,
                          structural comparators for each oracle
                          shape
```

## Next

Not this cycle. If the next focus is wire-level interop with
cbcl-rs-speaking peers, `cbcl-csexp` is the module that matters;
the router's current agent framing uses the advanced form which
`cbcl-parser` handles.

If the goal shifts to implementing the dialect evaluator on the
router side (so the fleet can install and dispatch through
user-defined dialects), the pipeline evaluator in
`cbcl-vector-diff.lfe` is the starting point — port the relevant
functions into a proper `cbcl-evaluator.lfe` module with a
structured interface.
