# SwimUI — the Swim language baseline

SwimUI is built on **Swim**, a Swift-syntax language that compiles **directly to
C**: `src/swimc/` is the compiler, `runtime/swimrt*.c` the C runtime, and a
`.sw` file never mentions C.  This commit is that language baseline — the
compiler, the runtime, its examples, its test suite and the VS Code grammar —
taken from the Swim project.

```console
$ ./bin/Swim run examples/hello.sw
$ ./bin/Swim test          # 71/71 language tests
$ make check               # type-check the examples and test programs
```

The language itself is documented in [`docs/swim.md`](docs/swim.md),
[`docs/language.md`](docs/language.md) and
[`docs/internals.md`](docs/internals.md).

The native UI layers build on this baseline: a `Dui` native module over the
[dui](https://github.com/rhett-lee/dui) C++/Skia library is added next, and a
SwiftUI-shaped declarative view layer (`examples/ui/`) on top of it.  The
README of this repository is rewritten when that stack is complete.
