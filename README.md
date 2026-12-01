# SwimUI

**SwimUI is a native desktop UI stack written in Swift syntax.**  The language —
[Swim](docs/swim.md) — compiles **directly to C**; a SwiftUI-shaped declarative
view layer (`import SwimUI`) draws windows, controls and layout through a native
module (`import Dui`) that binds [dui](https://github.com/rhett-lee/dui), the
cross-platform C++ UI library rendered with [Skia](https://skia.org).  No
browser, no JavaScript, no intermediate language: a `.sw` file is compiled by
the bundled compiler, linked with the small C runtime and the `libswimdui`
binding, and runs as a native executable on Windows, macOS, Linux and FreeBSD.

```swift
import SwimUI

// The model: observable state, read by the views.
final class CounterModel {
    let count = State(0)
}

let counterModel = CounterModel()

// The content of the window: a plain function of the model, like a SwiftUI
// `body` would be.
func CounterView(_ model: CounterModel) -> View {
    ZStack {
        VStack(spacing: 18) {
            Text("SwimUI Counter")
                .font(.headline)
                .foregroundColor(Color.secondary)
            Text("\(model.count.value)")
                .font(size: 72)
                .bold()
                .foregroundColor(Color.primary)
                .padding(12, 20)
                .background(Color.surface)
                .cornerRadius(20)
                .onTapGesture {
                    model.count.value = model.count.value + 1
                }
            HStack(spacing: 10) {
                Button("-") {
                    model.count.value = model.count.value - 1
                }
                .buttonStyle(.bordered)
                Button("+") {
                    model.count.value = model.count.value + 1
                }
                .buttonStyle(.borderedProminent)
                Button("Reset") {
                    model.count.value = 0
                }
                .buttonStyle(.plain)
            }
        }
        .padding(28)
        .background(Color.surface)
        .cornerRadius(24)
        .frame(width: 330)
    }
    .expand()
    .background(Color.background)
}

@main
struct CounterApp {
    var body: Scene {
        WindowGroup("SwimUI - Counter", width: 390, height: 500,
                    background: Color.background) {
            CounterView(counterModel)
        }
    }

    static func main() {
        setThemeVariant("light")
        launch(CounterApp().body)
    }
}
```

That is [examples/ui/CounterApp.sw](examples/ui/CounterApp.sw) with the
comments trimmed: `make check` type-checks it and
`scripts/run-demo.sh --program CounterApp.sw` runs it.  The showcase demo — a
phone-sized photo-library app with segmented tabs, a hero row, a slider, a
switch, a scrollable list and a tab bar — is
[examples/ui/LibraryApp.sw](examples/ui/LibraryApp.sw) (`make demo`,
`make demo-snapshot`):

![The SwimUI showcase demo: a phone-sized photo library drawn by dui](examples/ui/shots/demo.png)

`make demo-snapshot` writes `build/demo.png` headlessly; the committed shot is
`examples/ui/shots/demo.png`.

## How it works

```
 examples/ui/LibraryApp.sw        Swift syntax, import SwimUI (the view layer)
        │
 src/swim/                       the compiler (written in Swim)
        │  modules → lexer → parser → types → checker → codegen
        │  emits C
 <program>.c                     #include "swimrt.h", @extern prototypes
        │
 runtime/swimrt*.c               the Swim runtime: ARC, values, stdlib
 runtime/swimdui.c               the Dui shim: SwimValue ↔ flat C ABI
        │  linked by bin/Swim (bin\Swim.cmd on Windows)
 libswimdui                      native/ — the flat C ABI (native/include/swimdui.h)
        │
 dui + Skia                      windows, controls, layout, rendering
```

- **The compiler is written in Swim, and bootstrapped with C.**  `src/swim/` is
  the single implementation of the language.  It is built from source with
  nothing but the system C compiler: `cc` (or `clang`/`gcc`, or MSVC `cl.exe` on
  Windows) builds the hand-written C seed compiler in `cseed/`, the seed
  compiles `src/swim/main.sw` into `build/cseed-stage1/swim[.exe]`, and that
  compiler compiles itself into `build/cseed-stage2/swim[.exe]` — byte-identical
  C for every source, the fixed point.  `bin/Swim` (POSIX) and `bin\Swim.cmd`
  (Windows) run the bootstrapped compiler and build it on first use; there is no
  scripting runtime anywhere in the chain.  See
  [docs/bootstrap.md](docs/bootstrap.md) and [docs/cseed.md](docs/cseed.md).
- **The module declares the C functions.**  `examples/ui/Dui.sw` is a normal
  Swim module: every `dui*` function is a bodyless `@extern("swimdui_sw_*")`
  declaration with its Swift-style labels and types, and `Dui.link` says which
  C shim is compiled into the program and which library/rpath is linked.  The
  compiler knows nothing about Dui; a `.sw` file (and the library's `.link`
  file) never mentions C.  See [docs/internals.md](docs/internals.md#extern-declarations-and-link-specifications).
- **The C++/dui side is built once.**  `native/` compiles into
  `build/native/libswimdui`, which owns the dui application, the window and the
  control tree behind opaque integer handles — the same architecture as dui's
  other bindings.
- **The view layer is ordinary Swim.**  `examples/ui/SwimUI.sw` wraps the raw
  `Dui` functions in SwiftUI-shaped values, modifiers and `State`, and patches
  the mounted dui controls when state changes.  It is compiled together with the
  application and type-checked like any other module.
- **dui draws.**  Controls, themes, fonts, layout, high-DPI rendering and the
  native window are dui's; SwimUI adds the language, the declarative layer and
  the binding.

Deeper reading: [docs/internals.md](docs/internals.md) (compiler + binding
architecture), [docs/bootstrap.md](docs/bootstrap.md) (the bootstrap chain and
self-hosting), [docs/cseed.md](docs/cseed.md) (the C seed compiler),
[docs/dui.md](docs/dui.md) (raw `Dui` reference),
[docs/swiftui.md](docs/swiftui.md) (the view layer and its deviations from
SwiftUI), [docs/platforms.md](docs/platforms.md) (per-platform builds),
[docs/swim.md](docs/swim.md) and [docs/language.md](docs/language.md) (the
language).

## Quick start

The compiler itself comes first: the C compiler builds the C seed compiler, the
seed compiles the compiler's own sources, and the result is the compiler.  That
is the whole bootstrap, and it needs nothing but a C compiler.  The commands
come in POSIX `sh` and Windows PowerShell/CMD versions.

POSIX — macOS, Linux and FreeBSD:

```sh
make bootstrap    # cc -> cseed -> build/cseed-stage1/swim -> build/cseed-stage2/swim
./bin/Swim run examples/hello.sw
sh tests/run_tests.sh           # the language test suite (make test)
```

Windows — x64 "Developer PowerShell for VS" (MSVC on `PATH`, or the script
finds `vcvars64.bat` itself):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
.\bin\Swim.cmd run examples\hello.sw
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1
```

`bin/Swim` (POSIX) and `bin\Swim.cmd` (Windows) do the bootstrap for you on
first use (`sh scripts/bootstrap-from-c.sh --skip-tests` /
`scripts\bootstrap-from-c.ps1 -SkipTests` when `build/cseed-stage1/swim[.exe]`
is missing), so the console programs below work from a plain checkout.

The native binding needs dui installed as a CMake package.  dui builds Skia
itself, so the first build is the slow one (tens of minutes); after that this
repository builds in seconds.

```sh
# 1. Build and install dui into this checkout's .dui-prefix/ (or any prefix).
cd ../dui                       # the dui checkout
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
      -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build -j
cmake --install build --prefix ../SwimUI/.dui-prefix

# 2. Build the native binding: build/native/libswimdui + theme resources.
cd ../SwimUI
make native                     # DUI_PREFIX=.dui-prefix by default
# Windows: scripts\build-native.ps1 -DuiPrefix D:\dui-install

# 3. Run the demo (or snapshot it headlessly).
make demo
make demo-snapshot              # writes build/demo.png and exits
# Windows: scripts\run-demo.ps1; headless: scripts\run-demo.ps1 -Smoke
```

A console program needs none of that: `./bin/Swim run examples/hello.sw` on
POSIX, `.\bin\Swim.cmd run examples\hello.sw` on Windows.

`install.sh` symlinks the `Swim` launcher (only the compiler) into `PREFIX/bin`
and prints the PATH/native/demo instructions; `install.ps1` bootstraps the
compiler, optionally writes a `Swim.cmd` shim and prints the `setx PATH`
command (it never edits `PATH` itself); `make help` lists every POSIX target.

### Requirements

The compiler, the runtime and the generated C are portable C11; the build
scripts exist in POSIX `sh` and Windows PowerShell 5.1/CMD versions.

| Platform | C toolchain | Scripts | GUI extras |
| --- | --- | --- | --- |
| macOS 12+ | Apple clang (`cc` from the Xcode command-line tools) | POSIX `sh` | C++20 (same clang), CMake 3.25+, a dui install, a desktop session |
| Linux | `gcc` or `clang` | POSIX `sh` | C++20 (`g++`/`clang++`), CMake 3.25+, a dui install, X11 or Wayland |
| FreeBSD | base clang (`cc`) | POSIX `sh` (`/bin/sh`) | C++20, CMake 3.25+ from packages, a dui install, X11 or Wayland |
| Windows 10/11 x64 | MSVC 2019/2022 (`cl.exe`, x64) | PowerShell 5.1 + CMD | C++20 (same MSVC), CMake 3.25+, a dui install, a desktop session |

- **A C11 compiler** (`cc`/`clang`/`gcc`, or MSVC `cl.exe` on Windows) — the
  only hard requirement: Swim programs are C, and the compiler itself is
  bootstrapped from source with the seed in `cseed/`.
- **A POSIX `sh`** on macOS/Linux/FreeBSD — the `bin/Swim` launcher and the
  `.sh` build/test scripts.  On Windows, **PowerShell 5.1** (shipped with
  Windows) for the `.ps1` scripts and **CMD** for `bin\Swim.cmd`; there is no
  scripting runtime in either case.
- A **C++20 compiler** and **CMake 3.25+** — for the `libswimdui` binding.
  Windows builds it with MSVC (`scripts\build-native.ps1`) or CMake directly.
- A **dui install** — built with the platform toolchain (its CMake asks for 4.0+).
- A **desktop session** to show a window (Win32, Cocoa, X11 or Wayland; on
  headless Linux use `xvfb-run` for the tests/snapshots).

The per-platform package lists and dui prerequisites are in
[docs/platforms.md](docs/platforms.md#requirements).

### Build entry points

The `Makefile` is the POSIX entry point; the Windows equivalents are a script
where one exists and a one-line command otherwise (run the PowerShell scripts
from an x64 Developer PowerShell, or `bin\Swim.cmd` from any shell).

| POSIX (`make ...`) | Windows | What it does |
| --- | --- | --- |
| `make bootstrap` | `scripts\bootstrap-from-c.ps1` | C compiler → cseed → `build/cseed-stage1/swim[.exe]` → tests → `build/cseed-stage2/swim[.exe]` and the fixed point |
| `make cseed` | `cl /nologo /std:c11 /O2 /D_CRT_SECURE_NO_WARNINGS /I cseed\src cseed\src\*.c /Fe:build\cseed\cseed.exe` (or `scripts\bootstrap-from-c.ps1 -SkipTests -SkipFixedPoint`) | build the hand-written C seed compiler (`build/cseed/cseed[.exe]`) |
| `make cseed-diff` | `tests\bootstrap\cseed_diff.ps1` | C seed vs the compiler: token/AST dumps and the seed/bootstrapping contract |
| `make test` | `tests\run_tests.ps1` | the language suite (89 tests) |
| `make test-binding` | `tests\binding_test.ps1` | the headless `Dui`/SwimUI suite (14 checks) |
| `make test-all` | both runners | both suites |
| `make check` | `bin\Swim.cmd check <file>` for each program | type-check every program in the repository |
| `make examples` | `bin\Swim.cmd run <file>` for each program | run the console example programs |
| `make native` | `scripts\build-native.ps1` | build the native binding (`build/native/libswimdui` or `build\native\swimdui.dll`, plus resources) |
| `make demo` | `scripts\run-demo.ps1` | build the binding if needed, then run `examples/ui/LibraryApp.sw` |
| `make demo-snapshot` | `scripts\run-demo.ps1 -Smoke` | run the demo, write `build/demo.png` and quit |
| `make runtime` | — (POSIX-only compile check; every Swim build compiles the runtime) | compile the C runtime (`runtime/swimrt*.c`, `swimdui.c`) |
| `make stage1` | `scripts\bootstrap-from-c.ps1 -SkipTests -SkipFixedPoint` | build the compiler (`build/cseed-stage1/swim[.exe]`) |
| `make stage2` | `scripts\bootstrap-from-c.ps1 -SkipTests` | compile the compiler with itself (`build/cseed-stage2/swim[.exe]`) |
| `make version` | `bin\Swim.cmd version` | print the compiler version |
| `make clean` | `Remove-Item -Recurse -Force build` (PowerShell) | remove build output and caches |

The Windows scripts take the same knobs as the variables below: `-DuiPrefix`
for `DUI_PREFIX`, `-Swim`/`SWIM_BIN` for the compiler under test, and
`-SkipTests`/`-SkipFixedPoint` for a faster bootstrap.

## Where it runs

| Platform | Compiler toolchain | dui backend | Status |
| --- | --- | --- | --- |
| Windows 10/11 (x64) | MSVC 2019/2022 (`cl.exe`, x64), PowerShell 5.1 + CMD | Win32 | supported; the chain and the PowerShell scripts run in CI (`windows-latest`), **not executed on this machine** |
| macOS 12+ (arm64, x86_64) | Apple clang (`cc` from the Xcode CLT), POSIX `sh` | Cocoa / AppKit | **tested** (macOS 26 / arm64 in this checkout, with the bootstrapped `build/cseed-stage1/swim`) |
| Linux (x86_64, arm64) | `gcc` or `clang`, POSIX `sh` | X11 or Wayland (whichever the installed dui was built for) | supported; the full chain runs in CI (Ubuntu, gcc and clang), **not executed on this machine** |
| FreeBSD 13+ (x86_64) | base `cc` (clang), POSIX `/bin/sh` | X11 or Wayland (whichever the installed dui was built for) | supported; the full chain runs in CI (FreeBSD VM), **not executed on this machine** |

Language and console programs run anywhere a C11 compiler and either a POSIX
shell (macOS, Linux, FreeBSD) or PowerShell 5.1/CMD with MSVC (Windows) run.
The platform-specific details — package lists, dui backend selection, DPI,
resources, DLL vs dylib/so search and what has actually been executed — are in
[docs/platforms.md](docs/platforms.md).

## The two layers

| | Raw `Dui` module | `SwimUI` view layer |
| --- | --- | --- |
| Import | `import Dui` | `import SwimUI` (a Swim module in `examples/ui`) |
| Shape | Procedural: handles, dui class names and dui attribute strings | Declarative: `Text`, `Button`, `VStack`, `ZStack`, `List`, shapes, modifiers, `State` |
| Built by | `examples/ui/Dui.sw` (`@extern` declarations) + `Dui.link` + the C shim (`runtime/swimdui.c`, `native/`) | Swim code (`examples/ui/SwimUI.sw`) on top of `Dui` |
| Reference | [docs/dui.md](docs/dui.md) | [docs/swiftui.md](docs/swiftui.md) |

Applications normally write the view layer.  The raw module is what the layer is
written against, and what to use when you want direct control of dui: a window,
dui controls, attributes, events, timers and snapshots, with no SwiftUI
abstraction in between.

## Project layout

```
SwimUI/
├── bin/
│   ├── Swim                 the launcher (POSIX sh): execs
│   │                        build/cseed-stage1/swim, bootstrapping it on first
│   │                        use, and pins SWIM_RUNTIME to runtime/
│   └── Swim.cmd             the Windows/CMD launcher: execs
│                            build\cseed-stage1\swim.exe (bootstraps with the
│                            PowerShell script, defaults SWIM_CC to cl)
├── src/swim/                the compiler, written in Swim (modules, lexer,
│                            parser, types, checker, codegen, cli, main, …);
│                            it implements `@extern` + `.link`
├── cseed/                   the hand-written C seed compiler (C11, no deps):
│                            its only job is to compile src/swim/; proc.c is
│                            the host platform layer (POSIX + Win32)
├── runtime/                 the C runtime (swimrt*.c) and the Dui C shim
│                            (swimdui.c, swimdui_module.h); portable C11 with
│                            an MSVC-compatible platform/atomics layer
├── native/                  libswimdui: the C++ binding over dui/Skia
│   ├── include/swimdui.h    the complete flat C ABI (DLL/import-lib aware)
│   ├── src/                 shim.cpp, shape.cpp, png.cpp
│   ├── CMakeLists.txt       one CMake project for all four platforms
│   └── README.md
├── examples/
│   ├── *.sw                 language examples (hello, structs, generics, …)
│   ├── programs/            small console programs (calculator, sorting, …)
│   └── ui/                  the SwimUI view layer, CounterApp, LibraryApp
│       ├── Dui.sw           the raw `Dui` module: @extern declarations
│       ├── Dui.link         its link spec (C shim, include dir, library)
│       ├── SwimUI.sw        the declarative layer
│       ├── CounterApp.sw    the smallest app (the sample above)
│       ├── LibraryApp.sw    the showcase demo
│       ├── README.md        the layer's own quick start
│       └── shots/           demo screenshots (the committed one is kept)
├── tests/
│   ├── run_tests.sh         the language suite (POSIX sh, 89 tests)
│   ├── run_tests.ps1        the same suite on Windows (PowerShell 5.1)
│   ├── cases/ errors/ projects/ expected/   its single-file, multi-file and
│   │                                        diagnostic cases
│   ├── extern/              a module with @extern declarations + its C code
│   ├── native/smoke.c       the C-ABI test of the binding
│   ├── binding/             NativeTest.sw + SwimUITest.sw (raw module, layer)
│   ├── binding_test.sh      the headless GUI suite (14 checks, PNG snapshots)
│   ├── binding_test.ps1     the same suite on Windows
│   └── bootstrap/           cseed_*_diff.sh + cseed_diff.ps1: the C seed's
│                            differential harnesses
├── docs/                    swim, language, dui, swiftui, internals, bootstrap,
│                            cseed, platforms
├── scripts/                 bootstrap-from-c.sh, build-native.sh, run-demo.sh
│                            + the .ps1 equivalents for Windows
├── editors/vscode/          the VS Code extension for .sw sources
├── Makefile                 bootstrap / cseed / test / native / demo / version / clean (POSIX)
├── install.sh               install the Swim launcher (POSIX)
├── install.ps1              install the Swim launcher (Windows)
├── .github/workflows/ci.yml POSIX matrix (macOS/Linux/FreeBSD) + Windows MSVC
└── LICENSE                  MIT
```

Generated and local-only directories: `build/` (binding, demo binaries,
snapshots) and `.dui-prefix/` (the installed dui) — both gitignored.

## Tests

POSIX:

```sh
make test           # the language suite: 89 tests, all passing
make check          # type-check every example, test project and examples/ui program
make test-binding   # the GUI suite: 14 checks (windows + PNG snapshots)
make test-all       # both
make bootstrap      # cc -> cseed -> stage1 -> stage2 + tests + fixed point
make cseed-diff     # C seed vs the compiler: tokens, AST dumps, seed contract
```

Windows (Developer PowerShell, x64):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1        # 89 language tests
powershell -NoProfile -ExecutionPolicy Bypass -File tests\binding_test.ps1     # 14 binding checks
powershell -NoProfile -ExecutionPolicy Bypass -File tests\bootstrap\cseed_diff.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
```

- The language suite (`tests/run_tests.sh` / `tests/run_tests.ps1`) compiles and
  runs `tests/cases/*.sw`, multi-file `tests/projects/`, the `@extern` case in
  `tests/extern/` (a C file linked through a `.link` sidecar), and checks that
  `tests/errors/*.sw` fail with the expected diagnostics.  `--filter` selects
  cases, `--verbose` prints each result, and `SWIM_BIN=<compiler>` (POSIX) /
  `-Swim <compiler>` (Windows) runs the suite against another compiler binary
  (Stage 1, for example).
- `tests/binding_test.sh` / `tests\binding_test.ps1` drive three programs under
  `SWIMDUI_IMAGE`/`SWIMDUI_QUIT_MS` and verify their output and their PNG
  snapshots: the raw ABI (`tests/binding/NativeTest.sw`), the view layer
  (`tests/binding/SwimUITest.sw`), and the demo (`examples/ui/LibraryApp.sw`).
- `tests/native/smoke.c` exercises the same C ABI without Swim at all.
- `tests/bootstrap/cseed_*_diff.sh` / `tests\bootstrap\cseed_diff.ps1` compare
  the C seed against the compiler: token streams, AST dumps and the emitted-C
  fixed point (Stage 1 vs Stage 2) for the whole corpus.
- `make demo-snapshot` (POSIX) / `scripts\run-demo.ps1 -Smoke` (Windows) is the
  headless visual check: it opens the demo, writes `build/demo.png` and quits.
  No test ever leaves an interactive window open.

CI (`.github/workflows/ci.yml`) runs the compiler chain on a POSIX matrix
(macOS clang; Ubuntu gcc and clang; FreeBSD in a VM) — bootstrap, `make test`,
`make check`, `make cseed-diff` — a `windows-latest` MSVC job that runs the
PowerShell scripts, and a POSIX shell lint job (`dash -n` + `shellcheck -s sh`).
The GUI/binding suite needs a desktop session and an
installed dui, so it is a local check, not a CI job; the headless hooks above
are what make it scriptable.

## Bootstrap and self-hosting

The compiler is written in Swim (`src/swim/`) and there is exactly one
implementation of the language.  To build it from source there must be a first
compiler that can run without one, so `cseed/` is a **hand-written C seed
compiler** whose only job is to compile the compiler's own sources.  The chain
is the same on every platform; only the C compiler and the driver script
change:

```
 C compiler (cc/cl) + cseed/src/*.c ────────► build/cseed/cseed        (the C seed compiler)
                                    │  compiles src/swim/main.sw
                                    ▼
                             build/cseed-stage1/swim   (the compiler, in Swim)
                                    │  compiles itself
                                    ▼
                             build/cseed-stage2/swim  ==  stage 1 (fixed point)
```

On POSIX, [`make bootstrap`](Makefile) runs
[`scripts/bootstrap-from-c.sh`](scripts/bootstrap-from-c.sh); on Windows,
`powershell -File scripts\bootstrap-from-c.ps1` runs the PowerShell equivalent.
Both build the seed with the platform C compiler (`cc`/`clang`/`gcc`, or MSVC
`cl.exe`), compile `src/swim/main.sw` into Stage 1
(`build/cseed-stage1/swim[.exe]`), run the full test suite against it (89/89),
compile Stage 1 with itself into Stage 2
(`build/cseed-stage2/swim[.exe]`), and verify that the two stages emit
**byte-identical C** for every self-host source (18 files).  The POSIX script
compares with `cmp` and honours `SWIM_CC` (default `cc`); the PowerShell script
compares SHA256 hashes and locates `cl.exe` (on `PATH`, or through `vswhere.exe`
+ `vcvars64.bat`).  `make stage1` and `make stage2` are the same chain without
the tests and the fixed-point check; on Windows `-SkipTests` / `-SkipFixedPoint`
do the same.

There is no scripting runtime anywhere: the seed is C, the compiler is Swim,
the runtime is C, and the harnesses are POSIX shell or PowerShell plus the
native binaries.  The launcher `bin/Swim` execs `build/cseed-stage1/swim` and
bootstraps it with `sh scripts/bootstrap-from-c.sh --skip-tests` when it is
missing; `bin\Swim.cmd` execs `build\cseed-stage1\swim.exe` and bootstraps it
with `scripts\bootstrap-from-c.ps1 -SkipTests`, defaulting `SWIM_CC` to `cl`.
Both pin `SWIM_RUNTIME` to this checkout's `runtime/` (or `runtime\`).

The seed is a bootstrap compiler, not a second toolchain: it covers the
pipeline needed for `src/swim/*.sw` (front end, registry, type resolution, the
byte-identical C backend, module loading and a minimal `emit`/`build` CLI).  It
does **not** implement `@extern` declarations or `.link` sidecars — those exist
only in the self-hosted compiler, so users' `@extern` programs (the whole UI
stack) are always built by the compiler, never by the seed, and the seed never
needs to compile them.

`@extern` and `.link` are implemented in `src/swim/` alone
(`types.sw`/`codegen.sw`/`modules.sw`/`cli.sw`), and `Dui` itself is just the
module `examples/ui/Dui.sw`:

```console
$ make test-binding        # the compiler builds the raw module, the layer and the demo
```

That is the strongest end-to-end check in the repository: the compiler compiles
the native binding programs, the SwiftUI-shaped layer, the CounterApp and the
LibraryApp demo, and all 14 binding/demo checks pass.

When you change the language, change `src/swim/` and mirror the change in
`cseed/src/` (the seed has to keep compiling the compiler and emitting the same
C); then run `make bootstrap` and `make cseed-diff` on POSIX, or
`scripts\bootstrap-from-c.ps1` and `tests\bootstrap\cseed_diff.ps1` on Windows.
The details — the chain, the fixed point, the seed's scope and limitations, and
the verification commands — are in [docs/bootstrap.md](docs/bootstrap.md) and
[docs/cseed.md](docs/cseed.md).

## Differences from SwiftUI / limitations

The view layer is SwiftUI-*shaped*, not SwiftUI: the language has no result
builders, so containers collect their children from trailing-closure content;
`State` is an observable box rather than a property wrapper; dui's control set
defines what exists (one window per process, four event kinds, no context menus
or sheets, and no first-class image view — dui's image attributes still work
through the raw `Dui` module).  The complete list of
names, deviations and constraints is in [docs/swiftui.md](docs/swiftui.md); the
raw module's limits are in [docs/dui.md](docs/dui.md#limitations); the desktop
model and DPI caveats are in [docs/platforms.md](docs/platforms.md#desktop-model-dpi-and-limitations).

## License

MIT — see [LICENSE](LICENSE).  SwimUI is an independent implementation: it uses
no code from the official Swift project or the Swift standard library.
