#!/usr/bin/env python3
"""Fuzz CBCL inputs through cbcl-parse (Lean binary) and cbcl-parser
(our LFE port). Assert accept/reject agreement.

Modes:
  grammar   Generate valid CBCL messages by walking the EBNF.
  mutate    Perturb the messages/*.json vectors (swap keywords,
            toggle @, add/remove whitespace, etc.).
  random    Random bytes. Both parsers should reject identically.

Usage:
  ./scripts/fuzz_against_lean.py [--mode MODE] [--count N]

Env:
  CBCL_LEAN_BIN      path to cbcl-parse binary
                     (default: /Users/anuna-02/Code/cbcl-rs/lean-cbcl/
                               .lake/build/bin/cbcl-parse)
  CBCL_LFE_EVAL      erl one-shot eval command (built automatically)
"""
import argparse
import json
import os
import pathlib
import random
import string
import subprocess
import sys

ROOT = pathlib.Path(__file__).parent.parent.resolve()

LEAN_BIN = pathlib.Path(os.environ.get(
    "CBCL_LEAN_BIN",
    "/Users/anuna-02/Code/cbcl-rs/lean-cbcl/.lake/build/bin/cbcl-parse"
))
EBIN_DIR = ROOT / "_build/default/lib"


def lean_classify(input_bytes: bytes) -> str:
    """Returns ACCEPT, REJECT, or CRASH based on Lean binary output."""
    if not LEAN_BIN.exists():
        sys.exit(f"Lean binary missing at {LEAN_BIN}; set CBCL_LEAN_BIN")
    try:
        r = subprocess.run(
            [str(LEAN_BIN), input_bytes.decode("utf-8", errors="replace")],
            capture_output=True, timeout=5,
        )
        first_line = r.stdout.decode("utf-8", errors="replace").splitlines()
        stderr = r.stderr.decode("utf-8", errors="replace")
        if first_line and first_line[0].strip() == "OK":
            return "ACCEPT"
        if "PARSE ERROR" in stderr or "VALIDATION ERROR" in stderr:
            return "REJECT"
        if r.returncode != 0:
            return "REJECT"
        return "REJECT"
    except subprocess.TimeoutExpired:
        return "CRASH"
    except Exception:
        return "CRASH"


def lfe_classify(input_bytes: bytes) -> str:
    """Classify via our LFE parser. Launches a fresh erl VM per call —
    acceptable for the fuzz scale we target here (hundreds, not millions)."""
    escaped = (input_bytes.decode("utf-8", errors="replace")
               .replace("\\", "\\\\")
               .replace('"', '\\"'))
    erlang_expr = (
        f'case (catch \'cbcl-parser\':\'parse-message\'(<<"{escaped}">>))'
        ' of '
        '{ok, _} -> io:format("ACCEPT"); '
        '{error, _} -> io:format("REJECT"); '
        '_ -> io:format("REJECT") end, '
        'init:stop().'
    )
    ebins = list(EBIN_DIR.glob("*/ebin"))
    cmd = ["erl", "-noshell"]
    for p in ebins:
        cmd += ["-pa", str(p)]
    cmd += ["-eval", erlang_expr]
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=5)
        out = r.stdout.decode("utf-8", errors="replace").strip()
        if out in ("ACCEPT", "REJECT"):
            return out
        return "REJECT"
    except subprocess.TimeoutExpired:
        return "CRASH"
    except Exception:
        return "CRASH"


# --------------------------------------------------------------------------
# grammar-directed generator (valid CBCL messages)
# --------------------------------------------------------------------------

CORE_PERFORMATIVES = ["tell", "ask", "reply", "error",
                      "ok", "cancel", "hello", "bye"]
RECIPIENTS_REQUIRED = {"tell", "ask"}


def rand_name(maxlen=8) -> str:
    n = random.randint(1, maxlen)
    return "".join(random.choices(string.ascii_lowercase, k=n))


def rand_string_content() -> str:
    n = random.randint(0, 20)
    body = "".join(random.choices(
        string.ascii_letters + string.digits + " ", k=n))
    return f'"{body}"'


def rand_kw_pair() -> str:
    kw = rand_name()
    v = random.choice([
        rand_string_content(),
        str(random.randint(-100, 100)),
        rand_name(),
        "#t", "#f",
    ])
    return f":{kw} {v}"


def gen_valid_message() -> bytes:
    """Emit a syntactically valid CBCL message."""
    perf = random.choice(CORE_PERFORMATIVES)
    parts = [perf]
    needs_rcpt = perf in RECIPIENTS_REQUIRED
    if needs_rcpt or random.random() < 0.5:
        parts.append(f"@{rand_name()}")
    parts.append(rand_string_content())
    n_kws = random.randint(0, 3)
    parts.extend(rand_kw_pair() for _ in range(n_kws))
    return ("(" + " ".join(parts) + ")").encode()


# --------------------------------------------------------------------------
# vector mutation
# --------------------------------------------------------------------------

VECTORS_FILE = (ROOT / "vendor/cbcl-rs/test-vectors/messages/simple.json")


def load_vector_inputs() -> list:
    data = json.loads(VECTORS_FILE.read_text())
    return [v["input"].encode() for v in data if "input" in v]


def mutate(s: bytes) -> bytes:
    ops = [
        lambda s: s + b")",
        lambda s: b"(" + s,
        lambda s: s.replace(b"@", b"", 1),
        lambda s: s.replace(b'"', b"", 1),
        lambda s: s[:-1] if len(s) > 1 else s,
        lambda s: s.replace(b" ", b"  ", 1),
        lambda s: s.replace(b":", b"::", 1),
    ]
    return random.choice(ops)(s)


# --------------------------------------------------------------------------
# random bytes
# --------------------------------------------------------------------------

def gen_random_bytes() -> bytes:
    n = random.randint(0, 64)
    return bytes(random.choices(range(32, 128), k=n))


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

GENERATORS = {
    "grammar": lambda: gen_valid_message(),
    "mutate":  lambda: mutate(random.choice(load_vector_inputs())),
    "random":  lambda: gen_random_bytes(),
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=list(GENERATORS), default="grammar")
    ap.add_argument("--count", type=int, default=100)
    ap.add_argument("--seed", type=int, default=None)
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    if args.seed is not None:
        random.seed(args.seed)

    gen = GENERATORS[args.mode]
    divergences = []
    stats = {"ACCEPT": 0, "REJECT": 0, "CRASH": 0}

    print(f"fuzzing {args.count} inputs in mode={args.mode}")
    for i in range(args.count):
        inp = gen()
        lean = lean_classify(inp)
        lfe = lfe_classify(inp)
        stats[lean] = stats.get(lean, 0) + 1
        if lean != lfe:
            divergences.append((inp, lean, lfe))
            if args.verbose:
                print(f"  ✗ lean={lean} lfe={lfe} input={inp!r}")
        elif args.verbose and i % 10 == 0:
            print(f"  · {i}/{args.count} lean={lean} lfe={lfe}")

    print()
    print(f"ACCEPT={stats['ACCEPT']} REJECT={stats['REJECT']} CRASH={stats['CRASH']}")
    print(f"divergences: {len(divergences)}")
    if divergences:
        print("first 10 divergences:")
        for inp, lean, lfe in divergences[:10]:
            print(f"  lean={lean:6} lfe={lfe:6} input={inp!r}")
        sys.exit(1)
    print("no divergences")


if __name__ == "__main__":
    main()
