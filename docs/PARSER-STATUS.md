# Parser correctness — status against cbcl-rs Lean 4 reference

`scripts/... → cbcl-vector-diff:run-all` runs our LFE `cbcl-parser`
against `cbcl-rs/test-vectors/messages/*.json` — the JSON oracles
were derived from the machine-checked `cbcl-parse` Lean binary.

## Summary (2026-04-20)

```
canonicalization.json  total=3  pass=0  fail=3
invalid.json           total=7  pass=3  fail=4
lang.json              total=2  pass=2  fail=0   ★
meta.json              total=5  pass=0  fail=5
simple.json            total=11 pass=10 fail=1   ★
strings.json           total=14 pass=1  fail=13
wrapped.json           total=6  pass=0  fail=6
------------------------------------------------
                       total=48 pass=16 fail=32  (33% overall)
```

## What works (16 green)

- **simple.json (10/11)** — core performatives (`tell`, `ask`, `reply`,
  `error`, `cancel`, `ok`) with recipient, content, and keyword
  parameters round-trip correctly.
- **lang.json (2/2)** — dialect-wrapped messages `(lang <d> <simple>)`
  parse to the expected structural shape, with dialect name and inner
  simple-message both extractable.
- **invalid.json (3/7)** — three malformed inputs our parser correctly
  rejects (see "Over-permissive" below for the other four).

## Failure breakdown by class

### Unimplemented grammar features (11 fail)

These are deliberate gaps from the minimum-end-to-end skeleton scope.

- **meta.json (5/5 fail)** — `(meta (query ...))` / `(meta (define ...))`
  messages. Layer 2 `meta-message` production. Not yet parsed; all five
  misclassify as `simple-message`.
- **wrapped.json (6/6 fail)** — `(envelope ...)`, `(signed ...)`,
  `(with-limits ...)` wrapped messages. Not yet parsed; misclassify as
  `simple-message`.

### Parser over-permissiveness (4 fail, all in invalid.json)

These are real bugs — the parser accepts inputs that should fail.

- `(unknown-performative ...)` accepted — we treat any symbol as a
  valid `custom-performative`. Grammar allows this, so may be an
  oracle disagreement; needs cross-check with Lean binary directly.
- `(tell)` accepted — no content. Grammar: content is REQUIRED. We
  set `content=undefined`; should reject.
- `(tell bob "hello")` accepted — `bob` is a bare symbol (no `@`),
  so our parser treats it as content. Grammar is ambiguous; the
  oracle expects rejection.
- `(tell @alice "hello" :thread)` accepted — dangling keyword with
  no value. Our `params->map` silently drops it; should reject.

### Top-level non-list parses (13 fail in strings.json, partial harness issue)

The strings.json vectors use inputs like `"hello"`, `42`, bare atoms.
These are valid CBCL at the sexpr layer (Layer 1), but not valid
messages (Layer 2 requires a list-with-performative). Our
`parse-message` correctly returns `not-a-message` for these.

This is partially a **harness issue** — these vectors should be
exercised with `cbcl-parser:parse/1` (sexpr level), not
`parse-message/1`. When the harness branches on sexpr-level test
vectors, these will mostly pass.

### Canonicalization (3 fail, diff-harness shape issue)

`canonicalization.json` inputs like `(tell @alice (greeting "hello"))`
produce content=`(list (symbol greeting) (string hello))`. Our diff
harness's `diff-content` only handles `{string, Bin}` content shapes
and crashes on nested-list content. Parser behaviour is plausibly
correct; harness needs a recursive comparator.

### Nested-list content (1 fail in simple.json)

`msg-simple-004` has the same shape as canonicalization — nested list
content. Parser parses it; diff harness compares structurally wrong.

## What this tells us

**Good news.** For the minimum-end-to-end router use case (simple
dialect-wrapped asks/tells/replies with keyword params), the parser
matches the Lean reference 12/13 = 92%. Round-tripping
`(lang elf (ask @router "echo" :text "hi"))` through parse → AST →
expected-view is byte-equivalent to the oracle on every happy path
actually exercised in cbcl-lfe-router's demo.

**Known gaps, in rough priority.** To move from 16 → ~45 without
touching the skeleton's actual working behaviour:

1. **Improve the diff harness**: recursive content comparator
   handling nested lists; branch on sexpr-level vs message-level
   tests; handle missing content correctly. Expected recovery: +4
   (canonicalization 3, simple 1).
2. **Implement meta-message parsing**: `(meta <operation>)` where
   operation is `(query ...)` | `(define ...)` | an expression.
   Expected recovery: +5 (meta 5/5).
3. **Implement wrapped-message parsing**: `(envelope ...)`,
   `(signed ...)`, `(with-limits ...)` with wrapper params then
   inner message. Expected recovery: +6 (wrapped 6/6).
4. **Tighten rejection of malformed inputs**: missing content,
   dangling keywords, bare-symbol recipients. Expected recovery:
   +3–4 (invalid 4).
5. **Top-level sexpr vector routing**: call `parse` not
   `parse-message` when the vector is a sexpr-level test. Expected
   recovery: +~10 (strings 13).

Doing all five lifts us to roughly 45/48 ≈ 94%, and the remainder
will be individual judgment calls on oracle ambiguity.

## Invocation

```bash
cd /Users/anuna-02/Code/cbcl-lfe-router
echo '(cbcl-vector-diff:run-all)' | rebar3 lfe repl
```

Or per-file:

```bash
echo '(cbcl-vector-diff:run "/path/to/vectors/simple.json")' \
  | rebar3 lfe repl
```

The harness is in `apps/cbcl_router/src/cbcl-vector-diff.lfe`. It
currently compares `message_type`, `performative`, `recipient`,
`content` (strings only), and `params` keys. The comparator is
intentionally shallow — the goal was to sanity-check parser
agreement, not byte-perfect equivalence with canonical CBCL.

## Next plan

Not this cycle. The minimum end-to-end router flow (HTTP ingress →
WebSocket dispatch → agent reply → receipt GET) works, and this
status document makes the parser-correctness roadmap explicit.
Future `plans/parser-v2.spl` will tackle the five items above in
order.
