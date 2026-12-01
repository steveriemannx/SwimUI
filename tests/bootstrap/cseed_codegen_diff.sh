#!/bin/sh
# C seed code generator -- the bootstrap contract (both sides native).
#
# This is NOT a byte-for-byte comparison of `cseed emit` against `stage1 emit`.
# The C seed is a separate implementation carrying the multi-platform
# (MSVC-compatible) code generator -- SwimCallGlobalVN, SWIM_FRAME_CLEANUP, ...
# -- while `src/swim/codegen.sw` is the self-hosted compiler: it carries the
# multi-platform base plus SwimUI's layer-facing semantics (expected-type
# propagation for enum-case shorthand and default arguments, `@extern` calls,
# ...).  Their emitted C therefore differs in known, documented ways, so a byte
# diff would be a fidelity report, not a contract.
#
# What IS contractual is what the bootstrap actually needs, checked here for
# every compiler source (src/swim/*.sw):
#
#   1. `cseed emit` succeeds and writes C -- the seed can compile the
#      self-hosted compiler;
#   2. `stage1 emit` and `stage2 emit` both succeed -- Stage 1 builds itself;
#   3. the bootstrap fixed point holds: Stage 1's C and Stage 2's C are
#      byte-identical (`cmp`).  Stage 1 is the seed's output compiled into a
#      compiler, Stage 2 is Stage 1's own output compiled by itself; identical
#      C proves the self-hosted generator reached a fixed point.
#
# Each run uses its own scratch directory (build/diff/codegen.PID), so parallel
# harness instances cannot clobber each other's emitted C.
#
# Behavioural coverage of the seed's generated code comes from
# `scripts/bootstrap-from-c.sh` (it runs the suites against the built stages)
# and from tests/run_tests.sh, not from this differ.
#
# POSIX sh only; see tests/bootstrap/lib.sh.
#
# If the contract fails, reproduce by hand with:
#     build/cseed/cseed         emit src/swim/FILE.sw > /tmp/cseed.c
#     build/cseed-stage1/swim   emit src/swim/FILE.sw > /tmp/stage1.c
#     build/cseed-stage2/swim   emit src/swim/FILE.sw > /tmp/stage2.c
#     cmp /tmp/stage1.c /tmp/stage2.c; diff /tmp/cseed.c /tmp/stage1.c | head
# shellcheck disable=SC1091  # lib.sh is resolved at runtime
. "$(dirname "$0")/lib.sh"
require_seed
require_stage1
require_stage2
mkdir -p "$ROOT/build/diff"
# Per-process scratch: two harnesses (or two runs) must never share files.
tmp=$ROOT/build/diff/codegen.$$
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir -p "$tmp"
( cd "$ROOT" && ls src/swim/*.sw 2>/dev/null ) >"$tmp/corpus.txt"

# check_file <relative-source> <detail-file>
# 0 when the seed emits, both stages emit, and their C is byte-identical;
# otherwise the reason (and the diff) lands in <detail-file>.
check_file() {
    rel=$1
    detail=$2
    : >"$detail"

    # 1. The seed must be able to compile the self-hosted compiler.
    if ! "$CSEED" emit "$ROOT/$rel" >"$tmp/cseed.c" 2>"$tmp/cseed.err" \
        </dev/null; then
        echo "cseed emit failed" >>"$detail"
        sed 's/^/  /' "$tmp/cseed.err" | head -n 10 >>"$detail"
        return 1
    fi
    if [ ! -s "$tmp/cseed.c" ]; then
        echo "cseed emit wrote no C" >>"$detail"
        return 1
    fi

    # 2. Both self-hosted stages must emit C too.
    if ! "$STAGE1" emit "$ROOT/$rel" >"$tmp/stage1.c" 2>"$tmp/stage1.err" \
        </dev/null; then
        echo "stage1 emit failed" >>"$detail"
        sed 's/^/  /' "$tmp/stage1.err" | head -n 10 >>"$detail"
        return 1
    fi
    if [ ! -s "$tmp/stage1.c" ]; then
        echo "stage1 emit wrote no C" >>"$detail"
        return 1
    fi
    if ! "$STAGE2" emit "$ROOT/$rel" >"$tmp/stage2.c" 2>"$tmp/stage2.err" \
        </dev/null; then
        echo "stage2 emit failed" >>"$detail"
        sed 's/^/  /' "$tmp/stage2.err" | head -n 10 >>"$detail"
        return 1
    fi
    if [ ! -s "$tmp/stage2.c" ]; then
        echo "stage2 emit wrote no C" >>"$detail"
        return 1
    fi

    # 3. The fixed point: Stage 1 and Stage 2 must emit identical C.
    if ! cmp -s "$tmp/stage1.c" "$tmp/stage2.c"; then
        echo "stage1 and stage2 emit different C" >>"$detail"
        diff "$tmp/stage2.c" "$tmp/stage1.c" | head -n 12 >>"$detail"
        return 1
    fi
    return 0
}

compared=0
diffs=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    compared=$((compared + 1))
    if check_file "$f" "$tmp/detail"; then
        continue
    fi
    diffs=$((diffs + 1))
    echo "FAIL $f"
    sed 's/^/  /' "$tmp/detail"
done <"$tmp/corpus.txt"
finish "seed contract + bootstrap fixed point" "$compared" "$diffs"
