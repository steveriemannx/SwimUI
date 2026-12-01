#!/bin/sh
# Install the Swim compiler (the `Swim` launcher) by symlinking bin/Swim into
# PREFIX/bin.
#
#   ./install.sh                          # /usr/local/bin/Swim
#   PREFIX=$HOME/.local ./install.sh      # ~/.local/bin/Swim
#
# This installs the compiler only.  A SwimUI GUI program (one that writes
# `import Dui` / `import SwimUI`) additionally needs the native binding, which
# is built in this checkout with `make native` (docs/dui.md), and dui itself
# installed as a CMake package (docs/platforms.md).
#
# POSIX sh only (macOS, Linux, FreeBSD).
#
# Requirements: a C compiler (cc, clang or gcc).  Swim has no other runtime
# dependency: the compiler is bootstrapped from source by the hand-written C
# seed compiler (cseed/), so there is no scripting-language runtime to install.
#
# Re-running this script is safe (idempotent): it rebuilds the compiler only if
# it is missing and re-points the symlink at this checkout.
set -eu

ROOT=$(cd "$(dirname "$0")" && pwd)
SWIM=$ROOT/bin/Swim
PREFIX=${PREFIX:-/usr/local}
BINDIR=$PREFIX/bin

if [ ! -f "$SWIM" ]; then
    echo "error: $SWIM is missing; run this from the SwimUI checkout." >&2
    exit 1
fi
chmod +x "$SWIM"

if ! command -v cc >/dev/null 2>&1 && ! command -v clang >/dev/null 2>&1 \
   && ! command -v gcc >/dev/null 2>&1; then
    echo "error: a C compiler (cc, clang or gcc) is required: Swim compiles" >&2
    echo "       programs directly to C." >&2
    exit 1
fi

if ! mkdir -p "$BINDIR" 2>/dev/null; then
    echo "error: cannot create $BINDIR" >&2
    echo "try: sudo PREFIX=$PREFIX $0" >&2
    exit 1
fi
if [ ! -w "$BINDIR" ]; then
    echo "error: $BINDIR is not writable" >&2
    echo "try: sudo PREFIX=$PREFIX $0" >&2
    exit 1
fi

# Build the compiler if it has not been bootstrapped yet.
if [ ! -x "$ROOT/build/cseed-stage1/swim" ]; then
    echo "bootstrapping the Swim compiler from source (C seed compiler)..."
    (
        cd "$ROOT"
        sh ./scripts/bootstrap-from-c.sh --skip-tests
    )
fi
if [ ! -x "$ROOT/build/cseed-stage1/swim" ]; then
    echo "error: the compiler was not built at $ROOT/build/cseed-stage1/swim" >&2
    exit 1
fi

ln -sf "$SWIM" "$BINDIR/Swim"
echo "installed: $BINDIR/Swim -> $SWIM"
"$BINDIR/Swim" version

case ":$PATH:" in
    *":$BINDIR:"*) ;;
    *)
        echo
        echo "Add $BINDIR to PATH to run \`Swim\` from anywhere:"
        echo "  export PATH=\"$BINDIR:\$PATH\""
        ;;
esac

echo
echo "Console programs:"
echo "  Swim run $ROOT/examples/hello.sw"
echo
echo "GUI programs (\`import Dui\` / \`import SwimUI\`): install dui once, then"
echo "build the native binding and run the demo from this checkout:"
echo "  cmake --install <dui>/build --prefix $ROOT/.dui-prefix"
echo "  cd $ROOT && make native && make demo"
echo "Per-platform details: docs/platforms.md."
