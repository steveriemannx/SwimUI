#!/usr/bin/env bash
# Build the native `Dui` binding: libswimdui, the flat C ABI over dui/Skia.
#
#   scripts/build-native.sh                 # Release, dui from ./.dui-prefix
#   scripts/build-native.sh --debug         # Debug build
#   scripts/build-native.sh --release       # explicit Release (the default)
#   scripts/build-native.sh --wayland       # for a dui built with Wayland
#   DUI_PREFIX=/opt/dui scripts/build-native.sh
#                                             # use another installed dui
#
# dui must be installed as a CMake package first (it is consumed through
# `find_package(dui)`, which brings Skia and the platform frameworks with it):
#
#   cmake --install <dui>/build --prefix .dui-prefix
#
# The build is idempotent: an existing build/native is reconfigured in place.
# The result is build/native/libswimdui.<so|dylib|dll> plus a staged copy of
# dui's theme resources in build/native/resources.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
CMAKE="${CMAKE:-cmake}"
BUILD_DIR="$ROOT/build/native"
CONFIG="Release"
WAYLAND=""

usage() {
  sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --release) CONFIG="Release"; shift ;;
    --debug)   CONFIG="Debug"; shift ;;
    --wayland) WAYLAND=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "build-native.sh: unknown option: $1" >&2
      echo "run scripts/build-native.sh --help" >&2
      exit 2
      ;;
  esac
done

if ! command -v "$CMAKE" >/dev/null 2>&1; then
  echo "build-native.sh: cmake not found (set CMAKE=/path/to/cmake)" >&2
  exit 1
fi

# DUI_PREFIX: the argument of the environment, or .dui-prefix next to the repo.
DUI_PREFIX="${DUI_PREFIX:-$ROOT/.dui-prefix}"
DUI_PREFIX="$(cd "$DUI_PREFIX" 2>/dev/null && pwd || true)"
if [ -z "${DUI_PREFIX:-}" ] || [ ! -f "$DUI_PREFIX/lib/cmake/dui/duiConfig.cmake" ]; then
  echo "build-native.sh: dui is not installed at the expected prefix." >&2
  echo "  expected: <prefix>/lib/cmake/dui/duiConfig.cmake" >&2
  echo "  DUI_PREFIX=${DUI_PREFIX:-<unset>}" >&2
  echo >&2
  echo "Build dui, then install it (from the dui checkout):" >&2
  echo "  cmake --install <dui>/build --prefix $ROOT/.dui-prefix" >&2
  echo "Or point the build at an existing install:" >&2
  echo "  DUI_PREFIX=/path/to/dui scripts/build-native.sh" >&2
  exit 1
fi

echo "build-native.sh: dui      $DUI_PREFIX"
echo "build-native.sh: build    $BUILD_DIR ($CONFIG)"
echo "build-native.sh: cmake    $("$CMAKE" --version | head -1)"
if [ -n "$WAYLAND" ] || [ "${SWIMDUI_WAYLAND:-}" = "ON" ]; then
  echo "build-native.sh: backend  Wayland (SWIMDUI_WAYLAND=ON)"
else
  echo "build-native.sh: backend  the dui default (X11 on Linux/FreeBSD)"
fi

configure_args=(
  -S "$ROOT/native"
  -B "$BUILD_DIR"
  -DCMAKE_BUILD_TYPE="$CONFIG"
  -DDUI_PREFIX="$DUI_PREFIX"
)
if [ -n "$WAYLAND" ] || [ "${SWIMDUI_WAYLAND:-}" = "ON" ]; then
  configure_args+=(-DSWIMDUI_WAYLAND=ON)
fi

"$CMAKE" "${configure_args[@]}"
"$CMAKE" --build "$BUILD_DIR" --config "$CONFIG"

# Say where the library is; the canonical name is the one CMake makes the
# linker see (libswimdui.dylib, libswimdui.so or swimdui.dll).
LIBRARY=""
for candidate in "$BUILD_DIR/libswimdui.dylib" "$BUILD_DIR/libswimdui.so" \
                 "$BUILD_DIR/swimdui.dll"; do
  if [ -e "$candidate" ]; then
    LIBRARY="$candidate"
    break
  fi
done

echo
echo "build-native.sh: done"
if [ -n "$LIBRARY" ]; then
  echo "  library:   $LIBRARY"
fi
echo "  resources: $BUILD_DIR/resources"
echo
echo "The compiler finds the library through SWIMDUI_LIB_DIR (default"
echo "build/native) and the programs read dui's themes through"
echo "SWIMDUI_RESOURCE_DIR; scripts/run-demo.sh sets both.  Next:"
echo
echo "  make demo"
