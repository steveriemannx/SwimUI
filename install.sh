#!/usr/bin/env bash
# Install the Swim compiler (the `Swim` launcher) by symlinking bin/Swim into
# PREFIX/bin.
#
#   ./install.sh                          # /usr/local/bin/Swim
#   PREFIX=$HOME/.local ./install.sh      # ~/.local/bin/Swim
#
# This installs the compiler only.  A SwimUI GUI program (one that writes
# `import Dui`) additionally needs the native binding, which is built in this
# checkout with `make native` (docs/dui.md), and dui itself installed as a
# CMake package (docs/platforms.md).  Console `.sw` programs need nothing
# beyond Python 3 and a C compiler.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWIM="$ROOT/bin/Swim"
PREFIX="${PREFIX:-/usr/local}"
BINDIR="$PREFIX/bin"

if [ ! -f "$SWIM" ]; then
  echo "error: $SWIM is missing; run this from the SwimUI checkout." >&2
  exit 1
fi
chmod +x "$SWIM"

if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required (the Swim compiler is written in Python)." >&2
  exit 1
fi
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
echo "build the binding and run the demo from this checkout:"
echo "  cmake --install <dui>/build --prefix $ROOT/.dui-prefix"
echo "  cd $ROOT && make native && make demo"
echo "Per-platform details: docs/platforms.md."
