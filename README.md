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
 src/swimc/                      lexer → parser → types → checker → codegen_c
        │  emits C
 <program>.c                     #include "swimrt.h", "swimdui_module.h"
        │
 runtime/swimrt*.c               the Swim runtime: ARC, values, stdlib
 runtime/swimdui.c               the Dui shim: SwimValue ↔ flat C ABI
        │  linked by ./bin/Swim
 libswimdui                      native/ — the flat C ABI (native/include/swimdui.h)
        │
 dui + Skia                      windows, controls, layout, rendering
```

- **The compiler knows the module.**  `import Dui` is a *native module*: the
  compiler type-checks its functions (`duiCreate`, `duiSetColor`,
  `duiOn`, …) and emits direct C calls, then compiles the C shim into the
  program and links `-lswimdui` with an rpath.  A `.sw` file never mentions C.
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
architecture), [docs/dui.md](docs/dui.md) (raw `Dui` reference),
[docs/swiftui.md](docs/swiftui.md) (the view layer and its deviations from
SwiftUI), [docs/platforms.md](docs/platforms.md) (per-platform builds),
[docs/swim.md](docs/swim.md) and [docs/language.md](docs/language.md) (the
language).

## Quick start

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

# 3. Run the demo (or snapshot it headlessly).
make demo
make demo-snapshot              # writes build/demo.png and exits
```

A console program needs none of that:

```sh
./bin/Swim run examples/hello.sw
./bin/Swim test                 # the language test suite
```

`install.sh` symlinks the `Swim` launcher (only the compiler) into `PREFIX/bin`
and prints the PATH/native/demo instructions; `make help` lists every target.

### Requirements

- **Python 3.9+** — the compiler is Python (`bin/Swim` runs `src/swimc`).
- A **C11 compiler** (`cc`/`clang`/`gcc`) — Swim programs are C.
- A **C++20 compiler** and **CMake 3.25+** — for the `libswimdui` binding.
- A **dui install** — built with the platform toolchain (its CMake asks for 4.0+).
- A **desktop session** to show a window (on headless Linux use `xvfb-run` for
  the tests/snapshots).

## Where it runs

| Platform | Backend | Status |
| --- | --- | --- |
| macOS 12+ (arm64, x86_64) | Cocoa / AppKit | **tested** (macOS 26 / arm64 in this checkout) |
| Windows 10/11 (x64) | Win32 | supported, not tested here |
| Linux — X11 session | X11 | supported, not tested here |
| Linux — Wayland session | Wayland | supported, not tested here (build the binding `--wayland` for a Wayland dui) |
| FreeBSD — X11 session | X11 | supported, not tested here |
| FreeBSD — Wayland session | Wayland | supported, not tested here (build the binding `--wayland`) |

Language and console programs run anywhere Python and a C compiler do.  The
platform-specific details — package lists, dui backend selection, DPI,
resources, link/rpath behaviour and what has actually been executed — are in
[docs/platforms.md](docs/platforms.md).

## The two layers

| | Raw `Dui` module | `SwimUI` view layer |
| --- | --- | --- |
| Import | `import Dui` | `import SwimUI` (a Swim module in `examples/ui`) |
| Shape | Procedural: handles, dui class names and dui attribute strings | Declarative: `Text`, `Button`, `VStack`, `ZStack`, `List`, shapes, modifiers, `State` |
| Built by | the compiler + native binding (`src/swimc/native_dui.py`, `runtime/swimdui.c`, `native/`) | Swim code (`examples/ui/SwimUI.sw`) on top of `Dui` |
| Reference | [docs/dui.md](docs/dui.md) | [docs/swiftui.md](docs/swiftui.md) |

Applications normally write the view layer.  The raw module is what the layer is
written against, and what to use when you want direct control of dui: a window,
dui controls, attributes, events, timers and snapshots, with no SwiftUI
abstraction in between.

## Project layout

```
SwimUI/
├── bin/Swim                 the compiler launcher
├── src/swimc/               the compiler: lexer, parser, types, checker,
│                            codegen_c, cli, native_dui (the Dui function table)
├── runtime/                 the C runtime (swimrt*.c) and the Dui C shim
│                            (swimdui.c, swimdui_module.h)
├── native/                  libswimdui: the C++ binding over dui/Skia
│   ├── include/swimdui.h    the complete flat C ABI
│   ├── src/                 shim.cpp, shape.cpp, png.cpp
│   └── CMakeLists.txt
├── examples/
│   ├── *.sw                 language examples (hello, structs, generics, …)
│   ├── programs/            small console programs (calculator, sorting, …)
│   └── ui/                  the SwimUI view layer, CounterApp, LibraryApp
│       ├── SwimUI.sw        the declarative layer
│       ├── CounterApp.sw    the smallest app (the sample above)
│       ├── LibraryApp.sw    the showcase demo
│       ├── README.md        the layer's own quick start
│       └── shots/           demo screenshots (the committed one is kept)
├── tests/
│   ├── cases/ errors/ projects/ expected/   the language suite (run_tests.py)
│   ├── native/smoke.c       the C-ABI test of the binding
│   ├── binding/             NativeTest.sw + SwimUITest.sw (raw module, layer)
│   └── binding_test.py      the end-to-end binding tests
├── docs/                    swim, language, dui, swiftui, internals, platforms
├── scripts/                 build-native.sh, run-demo.sh
├── editors/vscode/          the VS Code extension for .sw sources
├── Makefile                 test / check / native / demo / version / clean
├── install.sh               install the Swim launcher
└── LICENSE                  MIT
```

Generated and local-only directories: `build/` (binding, demo binaries,
snapshots) and `.dui-prefix/` (the installed dui) — both gitignored.

## Tests

```sh
make test           # the language test suite: 74 tests, all passing
make check          # type-check every example, test project and examples/ui program
make test-binding   # end-to-end Dui/SwimUI tests (windows + PNG snapshots)
make test-all       # both
```

- The language suite (`tests/run_tests.py`) compiles and runs
  `tests/cases/*.sw`, multi-file `tests/projects/`, and checks that
  `tests/errors/*.sw` fail with the expected diagnostics.
- `tests/binding_test.py` drives three programs under
  `SWIMDUI_IMAGE`/`SWIMDUI_QUIT_MS` and verifies their output and their PNG
  snapshots: the raw ABI (`tests/binding/NativeTest.sw`), the view layer
  (`tests/binding/SwimUITest.sw`), and the demo (`examples/ui/LibraryApp.sw`).
- `tests/native/smoke.c` exercises the same C ABI without Swim at all.
- `make demo-snapshot` is the headless visual check: it opens the demo, writes
  `build/demo.png` and quits.  No test ever leaves an interactive window open.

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
