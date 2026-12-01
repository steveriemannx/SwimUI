#!/usr/bin/env bash
# Build and run a SwimUI program -- a `.sw` file written against the
# SwiftUI-shaped view layer (`import SwimUI`), drawn by dui through the native
# `Dui` module.
#
#   scripts/run-demo.sh                          run examples/ui/LibraryApp.sw
#   scripts/run-demo.sh --program examples/ui/CounterApp.sw
#   scripts/run-demo.sh --snapshot build/shot.png
#                                                snapshot the window, then quit
#   scripts/run-demo.sh --smoke                  snapshot build/demo.png, quit
#   scripts/run-demo.sh --no-run                 build only (no window)
#   scripts/run-demo.sh -- --some-arg            pass arguments to the program
#
# The native binding is built on demand with scripts/build-native.sh.  The
# script points the compiler and the program at it:
#   SWIMDUI_LIB_DIR       where libswimdui lives     (build/native)
#   SWIMDUI_RESOURCE_DIR  dui's theme resources      (build/native/resources)
#   SWIM_PATH             where the SwimUI module is (examples/ui)
# and, for snapshots, the two test hooks the binding reads at run time:
#   SWIM_BIN              the compiler to use       (bin/Swim)
#   SWIMDUI_IMAGE         write a PNG of the window there
#   SWIMDUI_QUIT_MS       close the window after that many milliseconds
#
# Never start a GUI program from a test without SWIMDUI_QUIT_MS: use --smoke.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SWIM="${SWIM_BIN:-$ROOT/bin/Swim}"

PROGRAM="$ROOT/examples/ui/LibraryApp.sw"
SNAPSHOT=""
SMOKE=0
NO_RUN=0
QUIT_MS="${SWIMDUI_QUIT_MS:-}"
PROGRAM_ARGS=()

usage() {
  sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --program)
      [ $# -ge 2 ] || { echo "run-demo.sh: --program needs a path" >&2; exit 2; }
      PROGRAM="$2"; shift 2 ;;
    --program=*)
      PROGRAM="${1#--program=}"; shift ;;
    --snapshot)
      [ $# -ge 2 ] || { echo "run-demo.sh: --snapshot needs a path" >&2; exit 2; }
      SNAPSHOT="$2"; shift 2 ;;
    --snapshot=*)
      SNAPSHOT="${1#--snapshot=}"; shift ;;
    --smoke)
      SMOKE=1; shift ;;
    --no-run)
      NO_RUN=1; shift ;;
    --timeout)
      [ $# -ge 2 ] || { echo "run-demo.sh: --timeout needs milliseconds" >&2; exit 2; }
      QUIT_MS="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift
      while [ $# -gt 0 ]; do PROGRAM_ARGS+=("$1"); shift; done
      break ;;
    -*)
      echo "run-demo.sh: unknown option: $1" >&2
      echo "run scripts/run-demo.sh --help" >&2
      exit 2 ;;
    *)
      PROGRAM="$1"; shift ;;
  esac
done

[ -x "$SWIM" ] || { echo "run-demo.sh: no Swim launcher at $SWIM" >&2; exit 1; }

# Resolve the program: a path as given, or a name under examples/ui.
if [ ! -f "$PROGRAM" ]; then
  if [ -f "$ROOT/examples/ui/$PROGRAM" ]; then
    PROGRAM="$ROOT/examples/ui/$PROGRAM"
  else
    echo "run-demo.sh: no program at $PROGRAM" >&2
    echo "  (the default is $ROOT/examples/ui/LibraryApp.sw)" >&2
    exit 1
  fi
fi
PROGRAM="$(cd "$(dirname "$PROGRAM")" && pwd)/$(basename "$PROGRAM")"

# The native binding, built on demand.
LIB_DIR="$ROOT/build/native"
if [ ! -e "$LIB_DIR/libswimdui.dylib" ] && [ ! -e "$LIB_DIR/libswimdui.so" ] \
   && [ ! -e "$LIB_DIR/swimdui.dll" ]; then
  echo "run-demo.sh: libswimdui is not built; building it"
  DUI_PREFIX="${DUI_PREFIX:-$ROOT/.dui-prefix}" "$HERE/build-native.sh"
fi

export SWIMDUI_LIB_DIR="$LIB_DIR"

# dui's theme resources: the copy staged by the native build, else the one in
# the installed dui.
RESOURCES="$LIB_DIR/resources"
if [ ! -d "$RESOURCES" ] && [ -d "${DUI_PREFIX:-$ROOT/.dui-prefix}/share/dui/resources" ]; then
  RESOURCES="${DUI_PREFIX:-$ROOT/.dui-prefix}/share/dui/resources"
fi
if [ -d "$RESOURCES" ]; then
  export SWIMDUI_RESOURCE_DIR="$RESOURCES"
else
  echo "run-demo.sh: warning: dui's theme resources were not found;" >&2
  echo "  set SWIMDUI_RESOURCE_DIR or rebuild with scripts/build-native.sh" >&2
fi

# The view layer (`import SwimUI`) is examples/ui/SwimUI.sw; keep any SWIM_PATH
# the caller already set.
export SWIM_PATH="$ROOT/examples/ui${SWIM_PATH:+:$SWIM_PATH}"

# --smoke is the one-frame documentation/test run: snapshot, then quit.
if [ "$SMOKE" = "1" ] && [ -z "$SNAPSHOT" ]; then
  SNAPSHOT="$ROOT/build/demo.png"
fi
if [ -n "$SNAPSHOT" ]; then
  SNAPSHOT_DIR="$(dirname "$SNAPSHOT")"
  mkdir -p "$SNAPSHOT_DIR"
  SNAPSHOT="$(cd "$SNAPSHOT_DIR" && pwd)/$(basename "$SNAPSHOT")"
  export SWIMDUI_IMAGE="$SNAPSHOT"
  if [ -z "$QUIT_MS" ] || [ "$QUIT_MS" = "0" ]; then
    QUIT_MS=2600
  fi
fi
if [ -n "$QUIT_MS" ] && [ "$QUIT_MS" != "0" ]; then
  export SWIMDUI_QUIT_MS="$QUIT_MS"
fi

echo "run-demo.sh: program   $PROGRAM"
echo "run-demo.sh: library   $SWIMDUI_LIB_DIR"
[ -n "${SWIMDUI_RESOURCE_DIR:-}" ] && \
  echo "run-demo.sh: resources $SWIMDUI_RESOURCE_DIR"
[ -n "${SWIMDUI_IMAGE:-}" ] && echo "run-demo.sh: snapshot  $SWIMDUI_IMAGE"
[ -n "${SWIMDUI_QUIT_MS:-}" ] && echo "run-demo.sh: quit in   ${SWIMDUI_QUIT_MS}ms"

if [ "$NO_RUN" = "1" ]; then
  mkdir -p "$ROOT/build"
  echo "run-demo.sh: building only (--no-run)"
  "$SWIM" build "$PROGRAM" -o "$ROOT/build/demo"
  echo "run-demo.sh: built $ROOT/build/demo"
  echo "run-demo.sh: run it with: $ROOT/build/demo"
  exit 0
fi

echo "run-demo.sh: running (close the window to exit)"
"$SWIM" run "$PROGRAM" "${PROGRAM_ARGS[@]+"${PROGRAM_ARGS[@]}"}"

if [ -n "$SNAPSHOT" ]; then
  if [ -f "$SNAPSHOT" ]; then
    echo "run-demo.sh: snapshot written to $SNAPSHOT"
  else
    echo "run-demo.sh: warning: no snapshot at $SNAPSHOT" >&2
    exit 1
  fi
fi
