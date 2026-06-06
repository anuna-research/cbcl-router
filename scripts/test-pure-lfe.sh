#!/usr/bin/env bash
# Compile + eunit a pure LFE module in isolation, WITHOUT building the full
# project (avoids the enacl/cargo NIFs). For pure modules with no NIF deps.
#
# Usage: scripts/test-pure-lfe.sh <src.lfe> [<more-src.lfe> ...] -- <test-module.lfe> [...]
# The last group (after --) are test modules; eunit runs each.
set -euo pipefail
cd "$(dirname "$0")/.."

LFE_EBIN=_build/default/lib/lfe/ebin
LTEST_EBIN=_build/test/lib/ltest/ebin
OUT=_build/pure-test/ebin
mkdir -p "$OUT"

srcs=(); tests=(); seen_sep=0
for a in "$@"; do
  if [ "$a" = "--" ]; then seen_sep=1; continue; fi
  if [ "$seen_sep" -eq 0 ]; then srcs+=("$a"); else tests+=("$a"); fi
done

# Build an Erlang expression list: compile each file, then run eunit on each test module.
files_el=""
for f in "${srcs[@]}" "${tests[@]}"; do
  files_el="${files_el}\"$f\","
done
files_el="${files_el%,}"

test_mods_el=""
for t in "${tests[@]}"; do
  m="$(basename "$t" .lfe)"
  test_mods_el="${test_mods_el}'${m}',"
done
test_mods_el="${test_mods_el%,}"

erl -noshell \
  -pa "$LFE_EBIN" -pa "$LTEST_EBIN" -pa "$OUT" \
  -eval "
    Opts = [{outdir, \"$OUT\"}, return, {i, \"$LTEST_EBIN/../include\"}, {pa, \"$LTEST_EBIN\"}],
    Files = [$files_el],
    lists:foreach(fun(F) ->
      case lfe_comp:file(F, Opts) of
        {ok, _, _} -> io:format(\"compiled ~s~n\", [F]);
        {ok, _}    -> io:format(\"compiled ~s~n\", [F]);
        Err        -> io:format(\"COMPILE FAILED ~s: ~p~n\", [F, Err]), halt(2)
      end
    end, Files),
    Mods = [$test_mods_el],
    case eunit:test(Mods, [verbose]) of
      ok -> halt(0);
      error -> halt(1)
    end
  " 2>&1
