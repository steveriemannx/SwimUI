#!/bin/sh
# Swim end-to-end test runner (no reference compiler required).
#
#   tests/cases/*.sw            expected stdout: tests/expected/<name>.out
#                               optional flags:   tests/cases/<name>.flags
#   tests/projects/*/main.sw    expected stdout: tests/expected/<dir>.out
#   tests/extern/*/main.sw      expected stdout: tests/expected/<dir>.out
#                               (the module's `.link` sidecar pulls in its C file)
#   tests/errors/*.sw           must fail to compile; the first line of
#                               tests/errors/<name>.err must appear in the output
#   tests/errors/*/main.sw      same, with tests/errors/<dir>.err
#
# POSIX sh only (macOS, Linux, FreeBSD); no bashisms.
#
# Usage: tests/run_tests.sh [--filter TEXT] [--update] [--jobs N] [--verbose]
#           -h, --help     show this help
#           -v, --verbose  print a PASS line for every test
# Environment:
#   SWIM_BIN    compiler under test (default: <repo>/bin/Swim)
#   SWIM_CACHE  build cache directory; defaults to a fresh temporary directory
#               so the suite never reuses stale objects and never leaves one
#               behind.  Set it explicitly to share a warm cache.
#   SWIM_RUNTIME  C runtime directory (default: <repo>/runtime)
#
# The suite only runs console programs: no GUI window is ever opened.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SWIM=${SWIM_BIN:-$ROOT/bin/Swim}
case $SWIM in
    /*) ;;
    *) SWIM=$ROOT/$SWIM ;;
esac

CASES=$ROOT/tests/cases
PROJECTS=$ROOT/tests/projects
EXTERN=$ROOT/tests/extern
EXPECTED=$ROOT/tests/expected
ERRORS=$ROOT/tests/errors

usage() {
    cat <<'EOF'
usage: tests/run_tests.sh [--filter TEXT] [--update] [--jobs N] [--verbose]

  --filter TEXT  only run tests whose name contains TEXT
  --update       rewrite tests/expected/<name>.out from the actual output
  --jobs N       run up to N tests in parallel (default: the CPU count)
  -v, --verbose  print a PASS line for every test
  -h, --help     show this help

Environment: SWIM_BIN (compiler to test; default: bin/Swim),
             SWIM_CACHE (build cache; default: a temporary directory),
             SWIM_RUNTIME (C runtime; default: runtime).
EOF
}

default_jobs() {
    n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
    case $n in
        ''|*[!0-9]*) n=$(sysctl -n hw.ncpu 2>/dev/null || true) ;;
    esac
    case $n in
        ''|*[!0-9]*) n=$(nproc 2>/dev/null || true) ;;
    esac
    case $n in
        ''|*[!0-9]*|0) n=2 ;;
    esac
    echo "$n"
}

FILTER=""
UPDATE=0
VERBOSE=0
JOBS=$(default_jobs)
while [ $# -gt 0 ]; do
    case $1 in
        --filter)
            if [ $# -lt 2 ]; then
                usage >&2
                exit 2
            fi
            FILTER=$2
            shift 2
            ;;
        --filter=*)
            FILTER=${1#--filter=}
            shift
            ;;
        --update)
            UPDATE=1
            shift
            ;;
        --jobs)
            if [ $# -lt 2 ]; then
                usage >&2
                exit 2
            fi
            JOBS=$2
            shift 2
            ;;
        --jobs=*)
            JOBS=${1#--jobs=}
            shift
            ;;
        --verbose|-v)
            VERBOSE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
done

case $JOBS in
    ''|*[!0-9]*|0)
        echo "error: --jobs needs a positive integer (got '$JOBS')" >&2
        exit 2
        ;;
esac

if [ ! -x "$SWIM" ]; then
    echo "error: compiler '$SWIM' is not executable (set SWIM_BIN)" >&2
    exit 2
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/swim-tests.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# A private cache unless the caller pinned one (a warm cache is safe to share:
# the compiler keys entries by content).
SWIM_CACHE=${SWIM_CACHE:-$TMP/cache}
export SWIM_CACHE
SWIM_RUNTIME=${SWIM_RUNTIME:-$ROOT/runtime}
export SWIM_RUNTIME

RESULTS=$TMP/results
QUEUE=$TMP/queue
mkdir -p "$RESULTS"
: >"$QUEUE"

total=0
passed=0
failed=0

# ---------------------------------------------------------------------------
# Recording one test's outcome.  Each test runs in its own subshell, so the
# result is dropped into a directory that the parent reads back in order.
# ---------------------------------------------------------------------------
write_result() {  # <dir> <status> [message]
    printf '%s\n' "$2" >"$1/status"
    printf '%s' "${3:-}" >"$1/msg"
}

# ---------------------------------------------------------------------------
# The tests themselves
# ---------------------------------------------------------------------------
run_case() {  # <dir> <path> <name>
    result_dir=$1
    case_path=$2
    case_name=$3
    flags_file=${case_path%.sw}.flags
    expected=$EXPECTED/$case_name.out

    # Optional per-case compiler flags ("-D FANCY").  The function's positional
    # parameters are free: the runner consumed its own arguments already.
    set --
    if [ -f "$flags_file" ]; then
        set -f
        # shellcheck disable=SC2046  # flags are a whitespace-separated list
        set -- $(cat "$flags_file")
        set +f
    fi

    "$SWIM" run "$@" "$case_path" >"$result_dir/out" 2>"$result_dir/err" \
        </dev/null
    code=$?
    if [ "$code" -ne 0 ]; then
        write_result "$result_dir" 1 "$case_name: program exited with $code
$(head -n 20 "$result_dir/err")"
        return
    fi

    if [ "$UPDATE" = "1" ]; then
        mkdir -p "$EXPECTED"
        cp "$result_dir/out" "$expected"
        write_result "$result_dir" 0 "$case_name: updated"
        return
    fi

    if [ ! -f "$expected" ]; then
        write_result "$result_dir" 1 \
            "$case_name: missing expected output ($expected)"
        return
    fi
    if cmp -s "$expected" "$result_dir/out"; then
        write_result "$result_dir" 0
    else
        write_result "$result_dir" 1 "$case_name: output mismatch
$(diff -u "$expected" "$result_dir/out" | head -n 40)"
    fi
}

run_error_case() {  # <dir> <path> <name>
    result_dir=$1
    case_path=$2
    case_name=$3
    flags_file=${case_path%.sw}.flags

    set --
    if [ -f "$flags_file" ]; then
        set -f
        # shellcheck disable=SC2046  # flags are a whitespace-separated list
        set -- $(cat "$flags_file")
        set +f
    fi

    "$SWIM" run "$@" "$case_path" >"$result_dir/out" 2>"$result_dir/err" \
        </dev/null
    code=$?
    if [ "$code" -eq 0 ]; then
        write_result "$result_dir" 1 \
            "$case_name: expected a compile error, but it compiled"
        return
    fi

    err_file=$ERRORS/$case_name.err
    if [ -f "$err_file" ]; then
        needle=$(head -n 1 "$err_file")
        if [ -n "$needle" ]; then
            cat "$result_dir/out" "$result_dir/err" >"$result_dir/combined"
            if ! grep -qF -e "$needle" "$result_dir/combined"; then
                write_result "$result_dir" 1 \
                    "$case_name: expected error containing '$needle'
$(head -n 20 "$result_dir/combined")"
                return
            fi
        fi
    fi
    write_result "$result_dir" 0
}

# run_one <dir> <kind> <path> <name>
run_one() {
    case $2 in
        case|project|extern) run_case "$1" "$3" "$4" ;;
        error) run_error_case "$1" "$3" "$4" ;;
        *) write_result "$1" 1 "unknown test kind '$2'" ;;
    esac
}

# ---------------------------------------------------------------------------
# Queue and parallel scheduling (a bounded pool of background jobs)
# ---------------------------------------------------------------------------
enqueue() {  # <kind> <path> <name>
    total=$((total + 1))
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$QUEUE"
}

matches() {  # <name>
    [ -z "$FILTER" ] || [ "${1#*"$FILTER"}" != "$1" ]
}

# No `shopt -s nullglob` in POSIX sh: unmatched globs stay literal, so skip
# entries that do not exist.
for path in "$CASES"/*.sw; do
    [ -f "$path" ] || continue
    name=$(basename "$path" .sw)
    matches "$name" && enqueue case "$path" "$name"
done
for path in "$PROJECTS"/*/main.sw; do
    [ -f "$path" ] || continue
    name=$(basename "$(dirname "$path")")
    matches "$name" && enqueue project "$path" "$name"
done
for path in "$EXTERN"/*/main.sw; do
    [ -f "$path" ] || continue
    name=$(basename "$(dirname "$path")")
    matches "$name" && enqueue extern "$path" "$name"
done
for path in "$ERRORS"/*.sw; do
    [ -f "$path" ] || continue
    name=$(basename "$path" .sw)
    matches "$name" && enqueue error "$path" "$name"
done
for path in "$ERRORS"/*/main.sw; do
    [ -f "$path" ] || continue
    name=$(basename "$(dirname "$path")")
    matches "$name" && enqueue error "$path" "$name"
done

running=""
nrunning=0
idx=0
TAB=$(printf '\t')
while IFS=$TAB read -r kind path name; do
    [ -n "${kind:-}" ] || continue
    idx=$((idx + 1))
    dir=$RESULTS/$idx
    mkdir -p "$dir"
    run_one "$dir" "$kind" "$path" "$name" &
    pid=$!
    running="$running $pid"
    nrunning=$((nrunning + 1))
    # Once the pool is full, wait for the oldest job.  POSIX `wait` takes a
    # specific pid, so the oldest one is dropped from the list as it is reaped.
    if [ "$nrunning" -ge "$JOBS" ]; then
        # shellcheck disable=SC2086  # the pid list is meant to split on spaces
        set -- $running
        wait "$1" 2>/dev/null
        shift
        running=""
        for pid in "$@"; do
            running="$running $pid"
        done
        nrunning=$((nrunning - 1))
    fi
done <"$QUEUE"

# shellcheck disable=SC2086  # the pid list is meant to split on spaces
for pid in $running; do
    wait "$pid" 2>/dev/null
done

# ---------------------------------------------------------------------------
# Report (deterministic order, independent of completion order)
# ---------------------------------------------------------------------------
j=1
while [ "$j" -le "$idx" ]; do
    dir=$RESULTS/$j
    status=$(cat "$dir/status" 2>/dev/null || echo 1)
    if [ "$status" = "0" ]; then
        passed=$((passed + 1))
        if [ "$VERBOSE" = "1" ]; then
            if [ -s "$dir/msg" ]; then
                cat "$dir/msg"
                echo
            fi
        fi
    else
        failed=$((failed + 1))
        if [ -s "$dir/msg" ]; then
            cat "$dir/msg"
            echo
        else
            echo "test $j failed"
        fi
        echo "------------------------------------------------------------"
    fi
    j=$((j + 1))
done

echo "$passed/$total tests passed"
[ "$failed" -eq 0 ]
