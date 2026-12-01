#!/bin/sh
# scripts/bootstrap-from-c.sh -- build SwimUI's compiler from source with the
# hand-written C seed compiler only (no scripting-language runtime in the build
# chain).
#
#   1. `make cseed`            system cc builds the C seed compiler
#                              (direct `$CC` fallback when make is not GNU make)
#   2. cseed -> Stage 1        `build/cseed/cseed build src/swim/main.sw`
#   3. Stage 1 test suite      `sh tests/run_tests.sh` against Stage 1
#   4. Stage 1 -> Stage 2      Stage 1 compiles itself
#   5. fixed point             Stage 1 and Stage 2 emit byte-identical C for
#                              every src/swim source (compared with cmp)
#
# POSIX sh only (macOS, Linux, FreeBSD); no bashisms.
#
# Usage: scripts/bootstrap-from-c.sh [--skip-tests]
#
# Environment:
#   SWIM_CC       C compiler used for programs/cseed's C output (default: cc)
#   SWIM_RUNTIME  runtime directory (default: <root>/runtime)
#   MAKE          make program (default: make; GNU make recommended)
#   CC            C compiler for the seed build fallback (default: cc)
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

BUILD=$ROOT/build
CSEED=$BUILD/cseed/cseed
CSEED_STAGE1=$BUILD/cseed-stage1/swim
CSEED_STAGE2=$BUILD/cseed-stage2/swim
ENTRY=src/swim/main.sw
MAKE=${MAKE:-make}
SKIP_TESTS=0

usage() {
    cat <<'EOF'
scripts/bootstrap-from-c.sh -- build SwimUI's compiler with only a C compiler

Usage: scripts/bootstrap-from-c.sh [--skip-tests]

  1. build the C seed compiler (build/cseed/cseed)
  2. cseed compiles src/swim/main.sw into Stage 1
  3. run the end-to-end test suite (tests/run_tests.sh) against Stage 1
  4. Stage 1 compiles itself into Stage 2
  5. verify the fixed point: Stage 1 and Stage 2 emit identical C

Options:
  --skip-tests   do not run the end-to-end test suite
  -h, --help     show this help

Environment:
  SWIM_CC       C compiler for generated programs (default: cc)
  SWIM_RUNTIME  runtime directory (default: <root>/runtime)
  MAKE          make program (default: make; GNU make recommended)
  SWIM_CACHE    compiler build cache directory (default: <tmp>/Swim-build-cache)
EOF
}

for arg in "$@"; do
    case $arg in
        --skip-tests) SKIP_TESTS=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "bootstrap-from-c: unknown argument '$arg'" >&2; exit 2 ;;
    esac
done

export SWIM_CC="${SWIM_CC:-cc}"
export SWIM_RUNTIME="${SWIM_RUNTIME:-$ROOT/runtime}"

say() { printf '\n== %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# compile_seed_directly -- fallback for platforms whose `make` is not GNU make
# (FreeBSD bmake does not implement $(wildcard)): one cc invocation, same C
# sources and flags as the Makefile's `cseed` target.
compile_seed_directly() {
    cc=${CC:-cc}
    mkdir -p "$BUILD/cseed"
    echo "make cseed unavailable; compiling the seed directly with $cc" >&2
    # shellcheck disable=SC2086
    $cc -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter \
        cseed/src/*.c -o "$CSEED" || return 1
}

build_seed() {
    if command -v "$MAKE" >/dev/null 2>&1; then
        if "$MAKE" -B cseed; then
            return 0
        fi
        echo "warning: '$MAKE -B cseed' failed; falling back to \$CC" >&2
    else
        echo "warning: '$MAKE' not found; falling back to \$CC" >&2
    fi
    compile_seed_directly
}

# compare_bytes <label> <a> <b> <fatal 0|1>
compare_bytes() {
    label=$1
    a=$2
    b=$3
    fatal=$4
    if cmp -s "$a" "$b"; then
        printf '  ok   %s\n' "$label"
        return 0
    fi
    printf '  DIFF %s\n' "$label" >&2
    diff "$a" "$b" | head -n 20 >&2 || true
    if [ "$fatal" = "1" ]; then fail "$label"; fi
    return 1
}

# ---------------------------------------------------------------------------
say "Seed: cc builds the C seed compiler (make cseed)"
build_seed
[ -x "$CSEED" ] || fail "the C seed compiler was not built at $CSEED"
"$CSEED" 2>/dev/null || true          # usage banner, proves the binary runs
echo "seed: $CSEED"

# ---------------------------------------------------------------------------
say "C seed compiles $ENTRY into Stage 1"
mkdir -p "$(dirname "$CSEED_STAGE1")"
"$CSEED" build "$ENTRY" -o "$CSEED_STAGE1"
"$CSEED_STAGE1" version | tee "$BUILD/cseed-stage1.version"

if [ "$SKIP_TESTS" = "0" ]; then
    [ -f tests/run_tests.sh ] \
        || fail "tests/run_tests.sh is missing from the checkout; re-run with --skip-tests"
    say "Stage 1 test suite (SWIM_BIN=build/cseed-stage1/swim)"
    SWIM_BIN=$CSEED_STAGE1 sh tests/run_tests.sh
fi

# ---------------------------------------------------------------------------
say "Stage 1 compiles itself into Stage 2"
mkdir -p "$(dirname "$CSEED_STAGE2")"
"$CSEED_STAGE1" build "$ENTRY" -o "$CSEED_STAGE2"
"$CSEED_STAGE2" version | tee "$BUILD/cseed-stage2.version"

# ---------------------------------------------------------------------------
say "Fixed point: Stage 1 vs Stage 2 emitted C for every self-host source"
fixed=0
sources=0
mkdir -p "$BUILD/cseed-fp/stage1" "$BUILD/cseed-fp/stage2"
for src in "$ROOT"/src/swim/*.sw; do
    [ -f "$src" ] || continue
    sources=$((sources + 1))
    base=$(basename "$src" .sw)
    "$CSEED_STAGE1" emit "$src" > "$BUILD/cseed-fp/stage1/$base.c" \
        || fail "stage1 emit $src"
    "$CSEED_STAGE2" emit "$src" > "$BUILD/cseed-fp/stage2/$base.c" \
        || fail "stage2 emit $src"
    compare_bytes "stage1 == stage2  $base" \
        "$BUILD/cseed-fp/stage1/$base.c" \
        "$BUILD/cseed-fp/stage2/$base.c" 1 || fixed=$((fixed + 1))
done
[ "$sources" -gt 0 ] || fail "no src/swim/*.sw sources found"
[ "$fixed" = "0" ] || fail "fixed point not reached"

say "Bootstrap OK: cc -> cseed -> Stage 1 -> Stage 2 fixed point ($sources sources)"
