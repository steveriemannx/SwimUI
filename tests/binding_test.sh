#!/bin/sh
# End-to-end tests of SwimUI's native `Dui` binding and SwiftUI-shaped layer.
#
# Run from the repository root, after the native binding is built:
#
#     sh tests/binding_test.sh
#     make test-binding
#
# The suite has four parts:
#
#   compiler     `import Dui` resolves the module (examples/ui/Dui.sw), the
#                emitted C declares the `@extern` symbols of Dui.link and calls
#                them directly, a call without the import fails at run time, a
#                retired Nimx name errors with the migration message, and the
#                declarations type-check labels and argument types like any
#                other Swim function;
#   native       tests/binding/NativeTest.sw -- the whole raw ABI: window,
#                controls, attributes, getters, events, timers, tree edits and
#                two snapshots that must differ;
#   layer        tests/binding/SwimUITest.sw -- state changes re-render and
#                patch the mounted controls; snapshots before/after differ;
#   demo         examples/ui/LibraryApp.sw -- the showcase runs, quits by itself
#                and writes a real PNG.
#
# Nothing here needs a person at the screen: every program takes its snapshot
# path from SWIMDUI_IMAGE and closes itself through SWIMDUI_QUIT_MS (or its own
# timer).
#
# POSIX sh only (macOS, Linux, FreeBSD); no bashisms.  PNG headers are read with
# dd/od, image equality with cmp, and hashes with shasum/sha256sum (cksum
# fallback) -- no scripting-language runtime is involved.
#
# Usage: tests/binding_test.sh [--filter TEXT] [-h]
# Environment:
#   SWIM_BIN             compiler under test (default: <repo>/bin/Swim)
#   SWIMDUI_LIB_DIR      directory holding libswimdui (default: build/native)
#   SWIMDUI_RESOURCE_DIR dui resources (default: build/native/resources)
#   SWIM_PATH            module search path (default: examples/ui)
#   SWIM_CACHE           build cache (honoured when set; this script does not
#                        force one so a warm cache can be reused)
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SWIM=${SWIM_BIN:-$ROOT/bin/Swim}
case $SWIM in
    /*) ;;
    *) SWIM=$ROOT/$SWIM ;;
esac

NATIVE_DIR=$ROOT/build/native
RESOURCES=$NATIVE_DIR/resources
BUILD_TEST=$ROOT/build/test
EXAMPLES_UI=$ROOT/examples/ui
BINDING=$ROOT/tests/binding

FILTER=""
while [ $# -gt 0 ]; do
    case $1 in
        --filter)
            if [ $# -lt 2 ]; then
                echo "usage: tests/binding_test.sh [--filter TEXT]" >&2
                exit 2
            fi
            FILTER=$2
            shift 2
            ;;
        --filter=*)
            FILTER=${1#--filter=}
            shift
            ;;
        -h|--help)
            cat <<'EOF'
usage: tests/binding_test.sh [--filter TEXT]

  --filter TEXT  only run the suite section whose name contains TEXT
                 (compiler, native, layer, demo)

Environment: SWIM_BIN (compiler to test; default: bin/Swim),
             SWIMDUI_LIB_DIR / SWIMDUI_RESOURCE_DIR / SWIM_PATH.
EOF
            exit 0
            ;;
        *)
            echo "usage: tests/binding_test.sh [--filter TEXT]" >&2
            exit 2
            ;;
    esac
done

if [ ! -x "$SWIM" ]; then
    echo "error: compiler '$SWIM' is not executable (set SWIM_BIN)" >&2
    exit 2
fi

cd "$ROOT" || exit 2

# The exact environment the test programs (and the compiler) run with.  A
# caller may override SWIMDUI_LIB_DIR; the resources and module path are pinned
# so the demo always finds Dui.sw and its assets.
SWIMDUI_LIB_DIR=${SWIMDUI_LIB_DIR:-$NATIVE_DIR}
SWIMDUI_RESOURCE_DIR=$RESOURCES
SWIM_PATH=$EXAMPLES_UI
export SWIMDUI_LIB_DIR SWIMDUI_RESOURCE_DIR SWIM_PATH

TMP=$(mktemp -d "${TMPDIR:-/tmp}/swimui-binding.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------
passed=0
failed=0
skipped=0
failed_names=""

ok() {  # <name> [detail]
    passed=$((passed + 1))
    if [ -n "${2:-}" ]; then
        printf '  ok   %s -- %s\n' "$1" "$2"
    else
        printf '  ok   %s\n' "$1"
    fi
}

fail() {  # <name> <detail>
    failed=$((failed + 1))
    failed_names="$failed_names${failed_names:+, }$1"
    printf '  FAIL %s\n' "$1"
    printf '%s\n' "$2" | sed 's/^/       /'
}

skip() {  # <name> <detail>
    skipped=$((skipped + 1))
    printf '  skip %s -- %s\n' "$1" "$2"
}

# ---------------------------------------------------------------------------
# Running commands
# ---------------------------------------------------------------------------
# run_limited <timeout-seconds> <out-file> <err-file> <command...>
#
# POSIX sh has no `timeout(1)` guarantee (macOS ships none by default), so a
# background watchdog enforces the limit: it writes a marker file, then TERMs
# and (after a grace period) KILLs the child.  Returns 124 on timeout.
seq=0
run_limited() {
    secs=$1
    out=$2
    err=$3
    shift 3
    seq=$((seq + 1))
    marker=$TMP/timeout.$seq
    rm -f "$marker"
    "$@" >"$out" 2>"$err" </dev/null &
    pid=$!
    ( sleep "$secs"; : >"$marker"; kill -TERM "$pid" 2>/dev/null
      sleep 2; kill -KILL "$pid" 2>/dev/null ) &
    watchdog=$!
    wait "$pid"
    rc=$?
    kill "$watchdog" 2>/dev/null
    wait "$watchdog" 2>/dev/null
    if [ -f "$marker" ]; then
        rm -f "$marker"
        return 124
    fi
    return "$rc"
}

# run_program <timeout> <out-file> <err-file> <path> [ENV=VALUE ...]
run_program() {
    secs=$1
    out=$2
    err=$3
    prog=$4
    shift 4
    run_limited "$secs" "$out" "$err" env "$@" "$SWIM" run "$prog"
}

# check_program <timeout> <out-file> <err-file> <path>
check_program() {
    run_limited "$1" "$2" "$3" "$SWIM" check "$4"
}

# combined <out-file> <err-file>: stdout then stderr.
combined() {  # <out> <err> <dest>
    cat "$1" "$2" >"$3"
}

# show_program_output <combined-file>: the program's own ok:/FAIL:/summary:
# lines, indented four spaces.
show_program_output() {
    grep -E '^(ok:|FAIL:|summary:|version:)' "$1" | sed 's/^/    /'
}

# ---------------------------------------------------------------------------
# PNG helpers (dd + od, no image library)
# ---------------------------------------------------------------------------
# png_size <file> -> "<width>x<height>" on stdout, non-zero if not a PNG.
png_size() {
    [ -f "$1" ] || return 1
    sig=$(dd if="$1" bs=1 count=8 2>/dev/null | od -An -tx1 | tr -d ' \n')
    [ "$sig" = "89504e470d0a1a0a" ] || return 1
    ihdr=$(dd if="$1" bs=1 skip=12 count=4 2>/dev/null)
    [ "$ihdr" = "IHDR" ] || return 1
    set -f
    # shellcheck disable=SC2046  # eight decimal bytes, one per field
    set -- $(dd if="$1" bs=1 skip=16 count=8 2>/dev/null |
        od -An -tu1 | tr -s ' \n' ' ')
    set +f
    [ $# -eq 8 ] || return 1
    width=$(( $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 ))
    height=$(( $5 * 16777216 + $6 * 65536 + $7 * 256 + $8 ))
    echo "${width}x${height}"
}

# file_size <file> -> byte count (or 0 when missing)
file_size() {
    if [ ! -f "$1" ]; then
        echo 0
        return
    fi
    wc -c <"$1" | tr -d ' '
}

# same_file <a> <b>: identical contents (cmp, not a hash)
same_file() {
    cmp -s "$1" "$2"
}

# digest <file>: sha256 where available, cksum otherwise.
digest() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | cut -d' ' -f1
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        cksum "$1" | tr ' ' '-'
    fi
}

# ---------------------------------------------------------------------------
# Requiring the native binding
# ---------------------------------------------------------------------------
require_native() {
    found=""
    for name in libswimdui.dylib libswimdui.so swimdui.dll; do
        if [ -e "$NATIVE_DIR/$name" ]; then
            found=$name
            break
        fi
    done
    if [ -z "$found" ]; then
        fail "native binding" \
            "libswimdui is not built: run scripts/build-native.sh (or cmake -S native -B build/native -DCMAKE_BUILD_TYPE=Release && cmake --build build/native)"
        return 1
    fi
    if [ ! -d "$RESOURCES" ]; then
        fail "dui resources" \
            "$RESOURCES is missing; rebuild the binding"
        return 1
    fi
    mkdir -p "$BUILD_TEST"
}

# ---------------------------------------------------------------------------
# 1. The compiler side of the native module
# ---------------------------------------------------------------------------
test_compiler() {
    echo "compiler"
    workdir=$TMP/compiler
    mkdir -p "$workdir"

    cat >"$workdir/Good.sw" <<'SWIM'
import Dui

duiLog("version: " + duiVersion())
duiRun {
    let window = duiWindow(title: "compile", width: 200,
                           height: 120, background: 0xFFFFFF,
                           decorations: 2, onClosed: {})
    let root = duiCreate(parent: window, className: "VBox")
    duiSet(handle: root, name: "padding", value: "8")
    let label = duiCreate(parent: root, className: "Label")
    duiSet(handle: label, name: "text", value: "hi")
    duiOnReady {
        duiQuit()
    }
}
SWIM

    if check_program 120 "$workdir/check.out" "$workdir/check.err" \
        "$workdir/Good.sw"; then
        ok "import Dui type-checks"
    else
        cat "$workdir/check.err" "$workdir/check.out" >"$workdir/check.txt"
        fail "import Dui type-checks" "$(cat "$workdir/check.txt")"
    fi

    emitted=0
    if run_limited 120 "$workdir/emit.out" "$workdir/emit.err" \
        "$SWIM" emit "$workdir/Good.sw" &&
        grep -qF 'extern SwimValue swimdui_sw_run(SwimValue);' \
            "$workdir/emit.out" &&
        grep -qF 'swimdui_sw_run(' "$workdir/emit.out" &&
        grep -qF 'swimdui_sw_create(' "$workdir/emit.out" &&
        ! grep -qF 'swimdui_module.h' "$workdir/emit.out"; then
        emitted=1
    fi
    if [ "$emitted" = "1" ]; then
        ok "emitted C declares the extern symbols and calls them"
    else
        cat "$workdir/emit.err" "$workdir/emit.out" >"$workdir/emit.txt"
        fail "emitted C declares the extern symbols and calls them" \
            "$(head -c 4000 "$workdir/emit.txt")"
    fi

    # `import Dui` is what loads Dui.sw with its @extern declarations.  Without
    # it the call is an unresolved free function: Swim compiles those as dynamic
    # calls, so the failure is a run-time one.
    cat >"$workdir/MissingImport.sw" <<'SWIM'
duiLog("no import")
SWIM
    run_program 120 "$workdir/missing.out" "$workdir/missing.err" \
        "$workdir/MissingImport.sw"
    code=$?
    combined "$workdir/missing.err" "$workdir/missing.out" \
        "$workdir/missing.txt"
    if [ "$code" -ne 0 ] &&
        grep -qF "unknown function 'duiLog'" "$workdir/missing.txt"; then
        ok "a Dui call without the import fails at run time"
    else
        detail=$(head -c 2000 "$workdir/missing.txt")
        [ -n "$detail" ] || detail="unexpected success"
        fail "a Dui call without the import fails at run time" "$detail"
    fi

    cat >"$workdir/Retired.sw" <<'SWIM'
import Nimx
nimxRun {
}
SWIM
    check_program 120 "$workdir/retired.out" "$workdir/retired.err" \
        "$workdir/Retired.sw"
    code=$?
    combined "$workdir/retired.err" "$workdir/retired.out" \
        "$workdir/retired.txt"
    if [ "$code" -ne 0 ] && grep -qF 'retired' "$workdir/retired.txt"; then
        ok "import Nimx is rejected with the migration message"
    else
        detail=$(head -c 2000 "$workdir/retired.txt")
        [ -n "$detail" ] || detail="unexpected success"
        fail "import Nimx is rejected with the migration message" "$detail"
    fi

    cat >"$workdir/BadLabel.sw" <<'SWIM'
import Dui

duiLog("x")
let window = duiWindow(title: "x", width: 10, height: 10,
                       colour: 0xFFFFFF, decorations: 2,
                       onClosed: {})
SWIM
    check_program 120 "$workdir/label.out" "$workdir/label.err" \
        "$workdir/BadLabel.sw"
    code=$?
    combined "$workdir/label.err" "$workdir/label.out" "$workdir/label.txt"
    if [ "$code" -ne 0 ] &&
        grep -qF 'unknown argument label' "$workdir/label.txt"; then
        ok "an unknown argument label is a compile error"
    else
        detail=$(head -c 2000 "$workdir/label.txt")
        [ -n "$detail" ] || detail="unexpected success"
        fail "an unknown argument label is a compile error" "$detail"
    fi

    cat >"$workdir/BadType.sw" <<'SWIM'
import Dui

duiLog("x")
let window = duiWindow(title: 1, width: 10, height: 10,
                       background: 0xFFFFFF, decorations: 2,
                       onClosed: {})
SWIM
    check_program 120 "$workdir/type.out" "$workdir/type.err" \
        "$workdir/BadType.sw"
    code=$?
    combined "$workdir/type.err" "$workdir/type.out" "$workdir/type.txt"
    if [ "$code" -ne 0 ] &&
        grep -qF 'duiWindow' "$workdir/type.txt" &&
        grep -qF 'cannot implicitly convert' "$workdir/type.txt" &&
        grep -qF "'String'" "$workdir/type.txt"; then
        ok "a wrong argument type is a compile error"
    else
        detail=$(head -c 2000 "$workdir/type.txt")
        [ -n "$detail" ] || detail="unexpected success"
        fail "a wrong argument type is a compile error" "$detail"
    fi

    cat >"$workdir/MissingArg.sw" <<'SWIM'
import Dui

duiLog("x")
duiAfter(ms: 10) {
}
SWIM
    if check_program 120 "$workdir/closure.out" "$workdir/closure.err" \
        "$workdir/MissingArg.sw"; then
        ok "a trailing closure binds the closure parameter"
    else
        cat "$workdir/closure.err" "$workdir/closure.out" \
            >"$workdir/closure.txt"
        fail "a trailing closure binds the closure parameter" \
            "$(head -c 2000 "$workdir/closure.txt")"
    fi

    broken=""
    for path in "$ROOT/examples/hello.sw" "$ROOT/examples/classes.sw"; do
        if ! check_program 120 "$workdir/lang.out" "$workdir/lang.err" \
            "$path"; then
            broken="$broken${broken:+, }$(basename "$path")"
        fi
    done
    if [ -n "$broken" ]; then
        fail "the language examples still check" "$broken"
    else
        ok "the language examples still check"
    fi

    broken=""
    count=0
    for path in "$BINDING"/*.sw "$EXAMPLES_UI"/*.sw; do
        [ -f "$path" ] || continue
        count=$((count + 1))
        if ! check_program 120 "$workdir/every.out" "$workdir/every.err" \
            "$path"; then
            broken="$broken${broken:+, }$(basename "$path")"
        fi
    done
    if [ -n "$broken" ]; then
        fail "every binding/layer program type-checks" "$broken"
    else
        ok "every binding/layer program type-checks" "$count programs"
    fi
}

# ---------------------------------------------------------------------------
# Snapshot verification shared by the native/layer/demo sections.
# ---------------------------------------------------------------------------
# Snapshot scale: a snapshot is written at device-pixel resolution, so its
# expected size is the program's window size in points times the display
# scale.  dui's macOS backend reports Retina's 2x; the X11 and Wayland
# backends report 1x (their MonitorUtil returns 1.0f), so the sizes are
# computed here instead of being hard-coded for one screen.
# SWIMUI_SNAPSHOT_SCALE overrides the default (e.g. for a HiDPI desktop that
# reports another factor).
snapshot_scale() {
    if [ -n "${SWIMUI_SNAPSHOT_SCALE:-}" ]; then
        printf '%s\n' "$SWIMUI_SNAPSHOT_SCALE"
        return
    fi
    case $(uname -s 2>/dev/null) in
        Darwin) echo 2 ;;
        *) echo 1 ;;
    esac
}

SNAPSHOT_SCALE=$(snapshot_scale)
case $SNAPSHOT_SCALE in
    ''|*[!0-9]*|0)
        echo "binding_test: invalid SWIMUI_SNAPSHOT_SCALE '$SNAPSHOT_SCALE'" >&2
        exit 2
        ;;
esac

# scale_snapshot_size <points-WxH> -> "<W*scale>x<H*scale>"
scale_snapshot_size() {
    width=${1%x*}
    height=${1#*x}
    echo "$((width * SNAPSHOT_SCALE))x$((height * SNAPSHOT_SCALE))"
}

# verify_snapshot <name-prefix> <before> <after> <expected-WxH> <label>
# Checks: real non-blank PNGs of the expected size, and different contents.
verify_snapshot() {
    name=$1
    before=$2
    after=$3
    expected=$4
    label=$5

    before_size=$(png_size "$before" || true)
    after_size=$(png_size "$after" || true)
    if [ -z "$before_size" ] || [ -z "$after_size" ]; then
        fail "$name" "no valid PNG was written"
        return
    fi
    if [ "$before_size" != "$expected" ] || [ "$after_size" != "$expected" ]; then
        fail "$name" "unexpected size ${before_size}/${after_size} (want $expected)"
        return
    fi
    if [ "$(file_size "$before")" -lt 20000 ] ||
        [ "$(file_size "$after")" -lt 20000 ]; then
        fail "$name" "the image looks blank ($(file_size "$before")/$(file_size "$after") bytes)"
        return
    fi
    if same_file "$before" "$after"; then
        fail "$name" "the snapshot did not change after the UI did (sha256 $(digest "$before"))"
        return
    fi
    ok "$label" "$before_size"
}

# run_gui_program <timeout> <path> <image> <quit-ms> <out> <err>
run_gui_program() {
    run_program "$1" "$5" "$6" "$2" \
        "SWIMDUI_IMAGE=$3" "SWIMDUI_QUIT_MS=$4"
}

# ---------------------------------------------------------------------------
# 2. The native module, end to end
# ---------------------------------------------------------------------------
test_native() {
    echo "native module"
    program=$BINDING/NativeTest.sw
    if [ ! -f "$program" ]; then
        skip "NativeTest.sw" "the program is missing"
        return
    fi
    snapshot=$BUILD_TEST/native.png
    rm -f "$snapshot" "$snapshot.after.png"

    run_gui_program 150 "$program" "$snapshot" 12000 \
        "$TMP/native.out" "$TMP/native.err"
    code=$?
    combined "$TMP/native.out" "$TMP/native.err" "$TMP/native.txt"
    show_program_output "$TMP/native.txt"

    if grep -qF 'FAIL:' "$TMP/native.txt"; then
        fail "NativeTest.sw checks" "the program reported a failure"
    elif [ "$code" -ne 0 ]; then
        fail "NativeTest.sw runs" \
            "exit code $code
$(tail -c 3000 "$TMP/native.txt")"
    elif ! grep -qF 'summary: failures=0' "$TMP/native.txt"; then
        fail "NativeTest.sw summary" "no passing summary line"
    else
        ok "NativeTest.sw runs" "exit 0, failures=0"
    fi

    verify_snapshot "native snapshots" "$snapshot" "$snapshot.after.png" \
        "$(scale_snapshot_size 420x560)" "native snapshots differ"
}

# ---------------------------------------------------------------------------
# 3. The SwiftUI-shaped layer
# ---------------------------------------------------------------------------
test_layer() {
    echo "view layer"
    program=$BINDING/SwimUITest.sw
    if [ ! -f "$program" ] || [ ! -f "$EXAMPLES_UI/SwimUI.sw" ]; then
        skip "SwimUITest.sw" "the layer or its test is not written yet"
        return
    fi
    base=$BUILD_TEST/layer.png
    before=$base.before.png
    after=$base.after.png
    rm -f "$base" "$before" "$after"

    run_gui_program 150 "$program" "$base" 12000 \
        "$TMP/layer.out" "$TMP/layer.err"
    code=$?
    combined "$TMP/layer.out" "$TMP/layer.err" "$TMP/layer.txt"
    show_program_output "$TMP/layer.txt"

    if grep -qF 'FAIL:' "$TMP/layer.txt"; then
        fail "SwimUITest.sw checks" "the program reported a failure"
    elif [ "$code" -ne 0 ]; then
        fail "SwimUITest.sw runs" \
            "exit code $code
$(tail -c 4000 "$TMP/layer.txt")"
    elif ! grep -qF 'summary: failures=0' "$TMP/layer.txt"; then
        fail "SwimUITest.sw summary" "no passing summary line"
    else
        ok "SwimUITest.sw runs" "exit 0, failures=0"
    fi

    # A heavily loaded machine can delay the paint that the after-snapshot needs;
    # retry the program once before reporting a repaint failure.
    attempt=0
    while [ "$attempt" -lt 2 ] &&
        { [ -z "$(png_size "$before" || true)" ] ||
          [ -z "$(png_size "$after" || true)" ] ||
          same_file "$before" "$after"; }; do
        attempt=$((attempt + 1))
        rm -f "$before" "$after"
        run_gui_program 150 "$program" "$base" 12000 \
            "$TMP/layer.out" "$TMP/layer.err"
        code=$?
        combined "$TMP/layer.out" "$TMP/layer.err" "$TMP/layer.txt"
        if [ "$code" -ne 0 ] || grep -qF 'FAIL:' "$TMP/layer.txt" ||
            ! grep -qF 'summary: failures=0' "$TMP/layer.txt"; then
            break
        fi
    done

    verify_snapshot "layer snapshots" "$before" "$after" \
        "$(scale_snapshot_size 340x620)" "layer snapshots differ"
}

# ---------------------------------------------------------------------------
# 4. The demo
# ---------------------------------------------------------------------------
test_demo() {
    echo "demo"
    demo=$EXAMPLES_UI/LibraryApp.sw
    if [ ! -f "$demo" ]; then
        skip "LibraryApp.sw" "the demo is not written yet"
        return
    fi
    snapshot=$BUILD_TEST/demo.png
    rm -f "$snapshot"

    started=$(date +%s)
    run_gui_program 180 "$demo" "$snapshot" 3000 \
        "$TMP/demo.out" "$TMP/demo.err"
    code=$?
    elapsed=$(( $(date +%s) - started ))
    if [ "$code" -ne 0 ]; then
        combined "$TMP/demo.out" "$TMP/demo.err" "$TMP/demo.txt"
        fail "LibraryApp.sw runs" \
            "exit code $code
$(tail -c 4000 "$TMP/demo.txt")"
        return
    fi
    size=$(png_size "$snapshot" || true)
    if [ -z "$size" ]; then
        fail "demo snapshot" "no valid PNG was written"
        return
    fi
    expected=$(scale_snapshot_size 390x844)
    if [ "$size" != "$expected" ]; then
        fail "demo snapshot" "unexpected size $size (want $expected)"
        return
    fi
    bytes=$(file_size "$snapshot")
    if [ "$bytes" -lt 20000 ]; then
        fail "demo snapshot" "the image is suspiciously small ($bytes bytes)"
        return
    fi
    ok "LibraryApp.sw runs and snapshots" "$size in ${elapsed}s"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
summary() {
    printf '\n%d/%d checks passed, %d skipped\n' \
        "$passed" "$((passed + failed))" "$skipped"
    if [ "$failed" -ne 0 ]; then
        printf 'failed: %s\n' "$failed_names"
        return 1
    fi
    return 0
}

printf 'SwimUI binding tests\n'
printf '  repository: %s\n' "$ROOT"
printf '  native:     %s\n' "$NATIVE_DIR"
printf '\n'

if ! require_native; then
    summary
    exit $?
fi

selected() {  # <section>
    [ -z "$FILTER" ] || [ "${1#*"$FILTER"}" != "$1" ]
}

if selected compiler; then
    test_compiler
    printf '\n'
fi
if selected native; then
    test_native
    printf '\n'
fi
if selected layer; then
    test_layer
    printf '\n'
fi
if selected demo; then
    test_demo
    printf '\n'
fi

summary
exit $?
