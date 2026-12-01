#!/bin/sh
# C seed lexer vs the self-hosted compiler's lexer (both reference-free).
# Compares `cseed lexdump` with `src/swim/lexer_dump.sw` built by Stage 1 over
# the repository corpus (examples, examples/programs, tests/cases,
# tests/projects, src/swim).
#
# POSIX sh only; see tests/bootstrap/lib.sh.
#
# If a dump differs, compare by hand with:
#     build/cseed/cseed lexdump  FILE > /tmp/a
#     build/diff/lexer_dump.PID  FILE > /tmp/b      (PID of the failing run)
#     diff /tmp/a /tmp/b
# shellcheck disable=SC1091  # lib.sh is resolved at runtime
. "$(dirname "$0")/lib.sh"
require_seed
require_stage1
mkdir -p "$ROOT/build/diff"
# Per-process scratch: two harnesses (or two runs) must never share files.
tmp=$ROOT/build/diff/lexer.$$
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
build_dump src/swim/lexer_dump.sw "$ROOT/build/diff/lexer_dump.$$"
ref=$ROOT/build/diff/lexer_dump.$$
mkdir -p "$tmp"
trap 'rm -rf "$tmp" "$ref"' EXIT HUP INT TERM
corpus >"$tmp/corpus.txt"
compared=0
diffs=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    compared=$((compared + 1))
    "$CSEED" lexdump "$ROOT/$f" >"$tmp/a" 2>/dev/null </dev/null
    "$ref" "$ROOT/$f" >"$tmp/b" 2>/dev/null </dev/null
    if ! cmp -s "$tmp/a" "$tmp/b"; then
        diffs=$((diffs + 1))
        echo "FAIL $f"
        diff "$tmp/b" "$tmp/a" | head -n 10
    fi
done <"$tmp/corpus.txt"
finish "tokens" "$compared" "$diffs"
