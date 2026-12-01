# tests/bootstrap/lib.sh -- shared helpers for the C-seed differential harnesses.
# Sourced by the *_diff.sh scripts (not executed directly).
#
# POSIX sh only (macOS, Linux, FreeBSD); no bashisms.  The repository root is
# derived from the calling script's $0 (`.` does not change $0 in POSIX sh).
#
# Both sides of every comparison are native: the hand-written C seed
# (build/cseed/cseed) and the self-hosted compilers it bootstraps
# (build/cseed-stage1/swim, build/cseed-stage2/swim).  No scripting-language
# runtime and no reference implementation are involved.
#
# Environment:
#   SWIM_RUNTIME  C runtime used when building/linking (default: <repo>/runtime)
#   SWIM_CC       C compiler for the seed (default: $CC, then cc)
#   MAKE          make program (default: make)
#   SWIM_CACHE    optional compiler cache; shared with the rest of the build
#                 when set, otherwise the compiler's own temporary default
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
CSEED=$ROOT/build/cseed/cseed
STAGE1=$ROOT/build/cseed-stage1/swim
STAGE2=$ROOT/build/cseed-stage2/swim
SWIM_RUNTIME=${SWIM_RUNTIME:-$ROOT/runtime}
SWIM_CC=${SWIM_CC:-${CC:-cc}}
CC=$SWIM_CC
MAKE=${MAKE:-make}
export CC SWIM_CC SWIM_RUNTIME

# The files both implementations must agree on.  examples/ui and tests/extern are
# deliberately excluded: they use the `@extern` attribute encoding, which the
# hand-written C seed does not parse.
corpus() {
    ( cd "$ROOT" && ls examples/*.sw examples/programs/*.sw tests/cases/*.sw \
        tests/projects/*/main.sw src/swim/*.sw 2>/dev/null )
}

require_seed() {
    (
        cd "$ROOT" || exit 2
        if command -v "$MAKE" >/dev/null 2>&1 && "$MAKE" -s -B cseed >/dev/null; then
            exit 0
        fi
        # Fallback for platforms whose make is not GNU make (FreeBSD bmake does
        # not implement $(wildcard)): same C sources and flags as the Makefile.
        echo "warning: '$MAKE -B cseed' failed; compiling the seed directly with $SWIM_CC" >&2
        mkdir -p build/cseed
        "$SWIM_CC" -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter \
            cseed/src/*.c -o build/cseed/cseed
    ) || {
        echo "error: 'make cseed' failed" >&2
        exit 2
    }
    [ -x "$CSEED" ] || { echo "error: $CSEED missing" >&2; exit 2; }
}

require_stage1() {
    if [ ! -x "$STAGE1" ]; then
        echo "error: $STAGE1 is missing" >&2
        echo "       run ./scripts/bootstrap-from-c.sh first" >&2
        exit 2
    fi
}

require_stage2() {
    if [ ! -x "$STAGE2" ]; then
        echo "error: $STAGE2 is missing" >&2
        echo "       run ./scripts/bootstrap-from-c.sh first" >&2
        exit 2
    fi
}

# build_dump <swim-source> <output-binary>  (with the self-hosted compiler)
build_dump() {
    src=$1
    out=$2
    mkdir -p "$(dirname "$out")"
    if ! ( cd "$ROOT" && "$STAGE1" build "$src" -o "$out" ) >"$out.log" 2>&1; then
        echo "error: cannot build $src with $STAGE1" >&2
        sed 's/^/  /' "$out.log" >&2
        exit 2
    fi
    rm -f "$out.log"
}

# finish <label> <compared> <diffs>
finish() {
    label=$1
    compared=$2
    diffs=$3
    if [ "$diffs" -eq 0 ]; then
        echo "Summary: $compared file(s) compared, 0 with diffs"
        echo "RESULT: PASS ($label)"
        exit 0
    fi
    echo "Summary: $compared file(s) compared, $diffs with diffs"
    echo "RESULT: FAIL ($label)"
    exit 1
}
