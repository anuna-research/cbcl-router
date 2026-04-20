# Parser correctness — status against cbcl-rs Lean 4 reference

`cbcl-vector-diff:run-all` runs our LFE `cbcl-parser` against the
cbcl-rs message test vectors. The JSON oracles are derived from the
machine-checked `cbcl-parse` Lean binary.

Vectors are fetched on demand from `codeberg.org/anuna/cbcl-rs` via
`scripts/fetch-test-vectors.sh` (pinned to a specific commit) — they
are not vendored into this repo.

## Compliance

```
canonicalization.json  total=3  pass=3
invalid.json           total=7  pass=7
lang.json              total=2  pass=2
meta.json              total=5  pass=5
simple.json            total=11 pass=11
strings.json           total=14 pass=14
wrapped.json           total=6  pass=6
------------------------------------------------
GRAND TOTAL            total=48 pass=48  (100%)
```

All 48 message-level test vectors pass against the Lean 4
reference's JSON oracle.

## What the parser covers

### Sexpr (Layer 1)
- Symbols, strings (with `\n` `\t` `\r` `\"` `\\` escapes), integers
  (including negative), booleans `#t`/`#f`, keywords `:name`,
  recipients `@name`, lists.
- Whitespace: space, tab, LF, CR.

### Message (Layer 2)
- **Simple-message**: `(perf [@recipient] content :kw val ...)`
  with the eight core performatives (tell / ask / reply / error /
  ok / cancel / hello / bye). Top-level is **strict**: only core
  performatives; tell/ask require a recipient; content required;
  dangling keywords rejected.
- **Dialect-message**: `(lang <dialect> <inner>)`. Inside a lang
  wrapper, custom performatives are permitted (lax mode).
- **Meta-message**: `(meta (query ...))` / `(meta (define ...))`
  with extracted operation, query_type, and dialect_name where
  present.
- **Wrapped-message**: `(envelope ...)`, `(signed "<sig>" ...)`,
  `(with-limits ...)` with per-wrapper field layouts matching the
  oracle (params / signature / limits).

### Canonical serialisation
- `to-canonical/1` emits RFC 9804-style bytes with keyword-value
  pairs within each list sorted alphabetically by keyword name.
  Positional items preserved in order. Strings escaped with the
  five standard sequences.

### Strict-rejection rules (match oracle)
- Unknown (non-core) performative at top level → `unknown-performative`.
- Empty list `()` → `empty-message`.
- tell/ask with no recipient → `missing-recipient`.
- tell/ask with bare-symbol first arg → `missing-recipient`
  (the oracle calls this `invalid_agent_id`; either error satisfies
  the compliance test since we only check for any parse failure).
- Missing content → `missing-content`.
- Dangling `:keyword` with no value → `keyword-missing-value`.
- Unterminated string → `unterminated-string`.

## Invocation

```bash
cd /Users/anuna-02/Code/cbcl-lfe-router
./scripts/fetch-test-vectors.sh   # once, or whenever upstream changes
echo '(cbcl-vector-diff:run-all)' | rebar3 lfe repl
```

Or per-file:

```bash
echo '(cbcl-vector-diff:run "vendor/cbcl-rs/test-vectors/messages/simple.json")' \
  | rebar3 lfe repl
```

## What's deliberately outside the current scope

The `vendor/cbcl-rs/test-vectors/` directory has more categories
beyond `messages/` that are not yet driven by the harness:

- `sexpr/` — low-level RFC 9804 CSEXP (octet-string length-prefixed
  form). Not used at the router's wire layer; skipping for now.
- `dialects/` — dialect definition / verification. Needs Layer 3
  grammar (`extend`, `protocol`, `shape` clauses).
- `pipeline/` — template-expansion and pattern-matching against a
  verified pipeline. Needs dialect runtime.
- `r1-r4/` — R1–R4 safety constraint verification (no-recursion,
  resource bounds, core preservation, signature check).

Any of these expands the compliance story; each would be a
follow-on plan.

## Stronger oracle: fuzz against the Lean binary directly

The JSON oracles are a static snapshot. A more rigorous compliance
regime would:

1. Generate random CBCL bytes (grammar-directed + vector mutation).
2. For each input, run through both `cbcl-parse` (the Lean binary)
   and our `cbcl-parser:parse-message`.
3. Assert structural output equivalence.

This catches oracle staleness + exercises far more of the input
space than the 48 curated vectors. Planned as a follow-on
(`plans/parser-fuzz.spl`).
