# Platforms

SwimUI runs wherever [dui](https://github.com/rhett-lee/dui) runs, which is where
Skia runs: **Windows**, **macOS**, **Linux** and **FreeBSD**.  On Linux and
FreeBSD dui has two native window backends (X11 and Wayland), and the installed
dui decides which one the binding must follow.

This page has the support matrix, what differs between the platforms, the build
recipe for each, and — honestly — what has actually been run and what has only
been designed for.

- [Support matrix](#support-matrix)
- [What differs per platform](#what-differs-per-platform)
- [Requirements](#requirements)
- [Build recipe](#build-recipe)
  - [1. Build and install dui](#1-build-and-install-dui)
  - [2. Build the native binding](#2-build-the-native-binding)
  - [3. Run a program](#3-run-a-program)
- [Windows](#windows)
- [macOS](#macos)
- [Linux](#linux)
- [FreeBSD](#freebsd)
- [What is tested in this checkout](#what-is-tested-in-this-checkout)
- [Desktop model, DPI and limitations](#desktop-model-dpi-and-limitations)

## Support matrix

| Platform | dui backend | Binding build | Status in this checkout |
| --- | --- | --- | --- |
| Windows 10/11 (x64) | Win32 | `cmake -S native -B build/native -DDUI_PREFIX=...` (MSVC or clang-cl) | supported, **not tested here** |
| macOS 12+ (arm64 / x86_64) | Cocoa / AppKit | same, Apple Clang (C++20) | **tested here** (macOS 26, arm64) |
| Linux — X11 session | X11 | same; the dui install must be X11 | supported, **not tested here** |
| Linux — Wayland session | Wayland | same + `-DSWIMDUI_WAYLAND=ON` | supported, **not tested here** |
| FreeBSD — X11 session | X11 | same; the dui install must be X11 | supported, **not tested here** |
| FreeBSD — Wayland session | Wayland | same + `-DSWIMDUI_WAYLAND=ON` | supported, **not tested here** |

Everything else that Swim runs on can still run the language and console
programs: the compiler is Python, the generated code is portable C11, and the
runtime is POSIX/libc.  The GUI needs dui.

## What differs per platform

### The dui backend

dui selects its native backend at **configure time**, from the desktop session
when there is one, and otherwise from the platform's own default:

- Linux: X11 unless the session is Wayland (`XDG_SESSION_TYPE=wayland` or
  `WAYLAND_DISPLAY` set);
- FreeBSD: Wayland unless the session is X11;
- override explicitly with `-DDUI_ENABLE_WAYLAND=ON` or `OFF`.

The installed dui's headers select the matching backend: an X11 build defines
none of the `DUI_WAYLAND`-family macros, a Wayland build needs `DUI_WAYLAND=1`
in every consumer.  The binding therefore has the matching switch:

```sh
DUI_PREFIX=... scripts/build-native.sh --wayland
# or: cmake -S native -B build/native -DSWIMDUI_WAYLAND=ON ...
```

Use `--wayland` **if and only if** the installed dui was built with Wayland.
The `libswimdui` shared library keeps that choice, so the programs do not need
the define themselves at build time; they just link the library.

### CMake generator

dui's own build runs its makefiles with **bmake** on macOS and FreeBSD (CMake's
makefile generator there writes things bmake cannot read — the CEF helper
bundle name with a space).  That is a constraint on building **dui**, not on
this repository: the binding's `native/CMakeLists.txt` is a plain, ordinary
CMake project and builds with the default generator on every platform.

The recipes below still recommend **Ninja** for dui (`brew install ninja`,
`pkg install ninja`), because dui builds Skia as part of the tree and the
parallel Ninja build is significantly faster; CMake handles the bmake choice for
the makefiles when Ninja is not used.

CMake **4.0+** is required to build dui (its `CMakeLists.txt` declares
`cmake_minimum_required(VERSION 4.0)`); the binding itself needs 3.25+.
Installing a current CMake from Kitware is common on Linux distributions whose
packaged CMake is older.

### Theme resources at run time

dui needs its theme resources (`themes/`, `fonts/`, `lang/`) at run time.  The
installed dui puts them in `<prefix>/share/dui/resources`; the binding:

1. uses `SWIMDUI_RESOURCE_DIR` when set,
2. else a `resources/` directory next to the executable,
3. else the directory compiled into the library at build time:
   `<DUI_PREFIX>/share/dui/resources`.

`native/CMakeLists.txt` stages a copy into `build/native/resources/` as part of
the build, so a program run from the checkout works without any variable once
`scripts/run-demo.sh` (or a test) points `SWIMDUI_RESOURCE_DIR` there.  Moving a
built program elsewhere means moving its resources too, or setting the
variable.  The default theme differs per platform (dui ships `windows11`,
`macos26`, `gnome`, `freebsd`/`polluxos` theme trees) — it is chosen by dui at
start-up, not by the binding.

### DPI

dui is DPI-aware (per-monitor on Windows; Retina scaling on macOS).  The binding
sizes the window in points and divides the client area by the display scale, so
a program can lay out in points on every screen.  A snapshot is written at
**device-pixel** resolution: a 390×260-point window snapshots to 780×520 pixels
at 2×.  The control frame getters (`duiGetX/Y/Width/Height`) are the raw dui
layout coordinates.

### Window decorations

The main window has native decorations on every platform by default
(`decorations: 2`); `decorations: 0` asks for a borderless window and also
turns off dui's shadow, which is what the phone-sized demo uses.  dui draws the
caption bar itself on Linux/FreeBSD (with a system-caption option for
compositors that own the title bar); the binding exposes only the two modes
above.  A SwimUI program is a plain executable, not a Windows resource app or a
macOS `.app` bundle — see the limitations at the end.

### Link and library discovery

`./bin/Swim` links `-lswimdui` with an **rpath** to the library directory on
macOS and Linux (`-Wl,-rpath,<dir>`), so a compiled program finds the library
without `DYLD_LIBRARY_PATH`/`LD_LIBRARY_PATH`.  The path is absolute, so the
binary is tied to that build directory; move it and set the loader variable, or
keep using `Swim run` (which re-links).  On Windows there is no rpath: the
`swimdui.dll` must be next to the executable or on `PATH` (see
[Windows](#windows)).  `SWIMDUI_LIB_DIR` overrides the directory the **compiler**
links against.

## Requirements

Common to every platform:

- **Python 3.9+** for the compiler (`bin/Swim` runs `src/swimc/main.py`).
- A **C11 compiler** (`cc`/`clang`/`gcc`) for Swim programs.
- A **C++20 compiler** and **CMake 3.25+** for the native binding.
- A **dui install** built with the platform toolchain; building dui builds Skia
  as well and is the long part (tens of minutes, a few GB — see dui's
  [Build.md](https://github.com/rhett-lee/dui/blob/main/docs/Build.md)).
- A **desktop session** to show a window.  On CI/headless Linux use Xvfb
  (`xvfb-run`); a bare SSH session has no display for the X11 backend.

## Build recipe

The same five steps work everywhere; the per-platform sections below only list
the package/toolchain differences.

### 1. Build and install dui

From a dui checkout (sibling of this repository in the development tree):

```sh
cd ../dui
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
  -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build -j
cmake --install build --prefix ../SwimUI/.dui-prefix
```

`-DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF` skips the
large CEF/WebView2 downloads; SwimUI does not need them.  Install the prefix
anywhere — `DUI_PREFIX` points the binding at it.  In this checkout the local
install is `.dui-prefix/` (gitignored): tell users to install their own dui
there, or pass `DUI_PREFIX=<their prefix>`.

### 2. Build the native binding

```sh
cd SwimUI
scripts/build-native.sh                 # Release, DUI_PREFIX=.dui-prefix
DUI_PREFIX=/opt/dui scripts/build-native.sh
scripts/build-native.sh --debug         # Debug library
scripts/build-native.sh --wayland       # dui built with Wayland
```

The result is `build/native/libswimdui.<dylib|so|dll>` and the staged theme
resources in `build/native/resources/`.  `make native` is the same thing.

### 3. Run a program

```sh
make test           # the language test suite (no window)
make check          # type-check all programs, including examples/ui
make demo           # build the binding if needed, then run examples/ui/LibraryApp.sw
make demo-snapshot  # headless: write build/demo.png and quit
```

`scripts/run-demo.sh` exports the three variables a program needs and runs
`./bin/Swim run`:

```sh
export SWIMDUI_LIB_DIR="$PWD/build/native"
export SWIMDUI_RESOURCE_DIR="$PWD/build/native/resources"
export SWIM_PATH="$PWD/examples/ui"
./bin/Swim run examples/ui/LibraryApp.sw
```

## Windows

**Prerequisites.** Visual Studio 2022 (or 2026) with the Windows SDK, or LLVM/
clang; Git for Windows (dui uses git/patch to apply its Skia patches); Python 3;
CMake 4.0+; Ninja.  The MSVC runtime must match dui's and Skia's: dui builds
with `/MT` (static) by default and supports `/MD` (dynamic) via its
`msvc/PropertySheets` scripts; a mismatch shows up as link errors.  Paths with
spaces break dui's build scripts, so keep the checkout in a space-free path.

**dui.** Use dui's `scripts/build_dui_all_in_one.bat` or the CMake build:

```bat
cmake -S . -B build -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build --config Release
cmake --install build --prefix D:/dui-install
```

**Binding.**

```bat
cmake -S native -B build/native -DCMAKE_BUILD_TYPE=Release -DDUI_PREFIX=D:/dui-install
cmake --build build/native --config Release
```

(Use the same generator as dui's build, e.g. the Visual Studio generator, so
`--config Release` matches.  `scripts/build-native.sh` runs under Git Bash/WSL;
the two CMake commands are what it does.)

**Run time.** Windows has no rpath.  The compiled program (`Swim build`) needs
`swimdui.dll` findable: copy `build/native/swimdui.dll` next to the executable,
or add `build/native` to `PATH`.  Also set `SWIMDUI_RESOURCE_DIR` (or place a
`resources/` directory next to the executable).  `Swim run` invokes the cached
executable from the temp directory, so `PATH`/the variable are the practical
options.

Known cosmetic/behaviour notes that have not been exercised in this checkout:
the program is a **console-subsystem** executable, so Windows opens a console
window alongside the GUI; a `.ico`/version resource would have to be added by a
packaging step.

## macOS

**Prerequisites.** Xcode command-line tools (Apple Clang has C++20), Homebrew,
CMake 4.0+ (`brew install cmake`), Ninja and bmake for dui (`brew install ninja
bmake`), Python 3.  dui needs no extra frameworks beyond the system ones; its
package brings AppKit/Metal etc. via `dui::dui`.

**dui.**

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
  -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build -j
cmake --install build --prefix ../SwimUI/.dui-prefix
```

(Prefix with `-G Ninja` if the CEF examples are enabled — bmake cannot build
those; SwimUI does not need them.)

**Binding and demo.** As in the common recipe.  A window needs a logged-in
desktop session; over plain SSH there is no window server to attach to.

## Linux

**Prerequisites.** A C/C++ toolchain, `make`, `ninja`, `python3`, CMake 4.0+,
`git`, `patch`, LLVM/Clang, and these development packages (names differ per
distribution; this is the Debian/Ubuntu list from dui's Build.md):

```sh
sudo apt install -y \
  build-essential cmake ninja-build python3 git patch llvm clang unzip \
  libfontconfig-dev libgl1-mesa-dev libgles2-mesa-dev libegl1-mesa-dev \
  libvulkan-dev libxext-dev libxcursor-dev libxi-dev libxrandr-dev \
  libdbus-1-dev libibus-1.0-dev
# add these for the Wayland backend:
sudo apt install -y libwayland-dev libxkbcommon-dev
```

On Fedora/OpenSUSE/openEuler the equivalents are in dui's
[Build.md](https://github.com/rhett-lee/dui/blob/main/docs/Build.md) (package
names differ: `fontconfig-devel`, `mesa-libGL-devel`, `wayland-devel`,
`libxkbcommon-devel`, …).

**dui.** For an X11 session:

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DDUI_ENABLE_WAYLAND=OFF \
  -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build -j
cmake --install build --prefix ../SwimUI/.dui-prefix
```

For a Wayland session/build use `-DDUI_ENABLE_WAYLAND=ON` (or let dui ask the
session).  The choice must match the binding: `scripts/build-native.sh
--wayland` for a Wayland dui.

**Binding.** As in the common recipe.  A window needs `DISPLAY` (X11) or
`WAYLAND_DISPLAY` (Wayland); headless CI works with
`xvfb-run -a make test` for the tests and `xvfb-run -a make demo-snapshot` for a
snapshot, with the X11-built dui.

## FreeBSD

**Prerequisites.** The base system has clang, make (bmake) and patch; install
the rest from packages:

```sh
pkg install python3 cmake ninja git llvm gn fontconfig \
  mesa-libs vulkan-loader wayland libxkbcommon libXext libXcursor \
  libXi libXrandr dbus ibus
```

(The package names follow dui's Build.md; the `gn` package is needed for Skia's
build files, and dui's CMake fetches `gn` if it is missing.)

**dui.** FreeBSD without a desktop session defaults to **Wayland**; under X11
pass `-DDUI_ENABLE_WAYLAND=OFF` explicitly, or it will pick the session:

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
  -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build -j
cmake --install build --prefix ../SwimUI/.dui-prefix
```

**Binding.** As in the common recipe, with `--wayland` when the dui build is
Wayland.  FreeBSD is the one platform where dui also has a compositor-drawn
caption mode: a plain WindowImplBase window uses dui's default; `decorations: 0`
turns the caption off.  The PolluxOS desktop (a FreeBSD distribution) needs
dui built with `-DDUI_OS_POLLUXOS=ON` for the system caption bar; the binding
inherits whatever the dui build selected.

## What is tested in this checkout

The development machine is:

- macOS 26.5.2 on Apple Silicon (arm64), Apple Clang 21, CMake 4.3.2;
- dui installed from the sibling `../dui` checkout into `.dui-prefix`;
- `libswimdui` built Release; `make test` (74 language tests), `make check`,
  `make native`, `make demo`, `make demo-snapshot` and the binding tests are
  run on every change.

That means: **macOS (arm64) is tested.**  Windows, Linux X11, Linux Wayland,
FreeBSD X11 and FreeBSD Wayland are *supported by the code* — the binding is
platform-neutral C++ over dui, and the only platform-specific code is behind
dui's own macros — but none of them has been executed in this checkout.  Treat
the package lists and generator notes as dui's documentation carried over, and
report/fix what does not build on your platform.  The same is true of x86_64
macOS and of combinations the CI does not cover.

## Desktop model, DPI and limitations

SwimUI targets **desktop application windows**, not mobile apps:

- The window is created by dui with a desktop caption bar (or borderless), is
  resizable by the window manager, and is sized in points.  The demo is a
  phone-sized 390×844 window, which reads as a desktop panel, not a phone.
- There are no safe-area insets, no status bar, no orientation or lifecycle
  events.  `duiClientWidth()`/`duiClientHeight()` and a `ScrollBox`/`VBox`
  layout are the whole adaptation story.
- The binding supports exactly one window per process; multi-window apps need
  multiple processes.
- There is no application bundle/resource system: binaries are plain
  executables, and dui's resources are found through the environment or the
  compiled-in prefix (see above).
- High-DPI layout is in points; snapshots are in device pixels (a 2× snapshot
  of a 390×260 window is 780×520).
- Headless/CI: GUI programs still need a window server.  For automated runs use
  the `SWIMDUI_IMAGE`/`SWIMDUI_QUIT_MS` hooks (`make demo-snapshot`,
  `scripts/run-demo.sh --smoke`, `tests/binding_test.py`) so the window opens,
  renders, snapshots and closes by itself; on Linux wrap the run in `xvfb-run`.
- Cross-compilation is not supported (dui is configured per target, and the
  compiler/linker flags are those of the host).
