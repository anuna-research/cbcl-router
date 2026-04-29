# Parser Backend Rollback Runbook

This runbook covers operational rollback for the SPEC-008 cbcl-erl NIF
parser backend. It applies during the soak window in which
`parser_backend = lfe` is the default and operators can flip individual
deployments to `nif` (or `both`) to validate the cutover.

After the cutover is permanent (REQ-006 LFE parser removal completes,
≥ 14 days post production-default flip), the LFE backend is no longer
available — this runbook is then obsolete and should be deprecated.

## When to roll back

Roll back to `parser_backend=lfe` if any of the following observable
conditions hold after enabling `nif` or `both`:

1. `cbcl_router_parse_total{backend="nif",outcome="error"}` rate
   meaningfully exceeds the corresponding `lfe` rate on the same
   traffic.
2. `cbcl_router_parse_disagree_total` (only emitted under
   `parser_backend=both`) is non-zero. Each increment is a vector the
   facade's `nif->lfe` translator (cbcl-parser.lfe) handles wrongly.
3. `cbcl_router_parse_duration_seconds{backend="nif"}` p99 exceeds
   1.2× the LFE p99 (NFR-001 budget).
4. The boot log line `cbcl_erl loaded …` is absent or the recorded
   `nif_sha256=…` does not match the SHA the deployment pipeline
   produced — the running `.so` is stale.
5. Any BEAM scheduler crash whose stack trace points into
   `libcbcl_erl.so`.

## How to roll back

Two paths, in order of preference:

### Path A — env var (fastest, no redeploy)

```sh
fly secrets set CBCL_PARSER_BACKEND=lfe -a <app>
# Wait for the rolling restart triggered by the secrets update.
# Verify via the boot log: cbcl_erl loaded line should still appear
# (the NIF still loads, it is just unused) and parser_backend should
# be lfe in the next /metrics scrape.
```

The env var is read by `cbcl-router-app:load-env-overrides/0` at boot.
A rolling restart is required for the change to take effect; this is
the same restart `fly secrets set` already triggers.

### Path B — sys.config redeploy (when env var is unavailable)

Edit `config/sys.config`:

```erlang
{cbcl_router, [
  ...,
  {parser_backend, lfe},      %% was: nif | both
  ...
]}.
```

Build and redeploy via the normal pipeline. This is slower (full image
rebuild) but does not depend on Fly secrets infrastructure.

## Verifying a rollback

After the restart:

1. `curl https://<host>/metrics | grep cbcl_router_parse_total` — the
   `backend="lfe"` series should be incrementing; `backend="nif"`
   series should be flat.
2. The boot log entry includes `parser_backend=lfe` (or no
   parser_backend log line if you removed the env var entirely).
3. Existing handler tests pass against the rolled-back deployment if
   you re-run the acceptance suite.

## Rolling forward again

Once the underlying issue is fixed (typically: a new cbcl-rs SHA in
`cbcl-rs.sha` and a fresh image build), flip the env var back to
`nif` (or `both` for another soak round). The same rolling restart
applies.

## See also

- SPEC-008 §11 Open Question 5 (this runbook resolves it).
- `apps/cbcl_router/src/cbcl-parser.lfe` — facade dispatcher.
- `apps/cbcl_router/src/cbcl-router-app.lfe` — `load-env-overrides/0`,
  `log-cbcl-erl-identity/0`.
- `cbcl-rs/specs/SPEC-009-erlang-binding.md` — upstream binding spec.
