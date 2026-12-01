# Platforms

SwimUI runs on four platforms — **Windows**, **macOS**, **Linux** and
**FreeBSD** — in two toolchain families: POSIX `sh` scripts with `cc`/`clang`/
`gcc`, and Windows PowerShell 5.1/CMD scripts with MSVC (`cl.exe`).  The GUI
runs wherever [dui](https://github.com/rhett-lee/dui) runs, which is where Skia
runs; on Linux and FreeBSD dui has two native window backends (X11 and
Wayland), and the installed dui decides which one the binding must follow.

This page has the support matrix, what differs between the platforms, the build
recipe for each, the tests, troubleshooting, and — honestly — what has actually
been run and what has only been designed for.

- [Support matrix](#support-matrix)
- [What differs per platform](#what-differs-per-platform)
  - [The compiler toolchain](#the-compiler-toolchain)
  - [The dui backend](#the-dui-backend)
  - [CMake generator](#cmake-generator)
  - [Link and library discovery (DLL vs dylib/so)](#link-and-library-discovery-dll-vs-dylibso)
  - [Theme resources at run time](#theme-resources-at-run-time)
  - [DPI](#dpi)
  - [Window decorations](#window-decorations)
- [Requirements](#requirements)
- [Build recipe](#build-recipe)
  - [1. Build and install dui](#1-build-and-install-dui)
  - [2. Build the native binding](#2-build-the-native-binding)
  - [3. Run a program](#3-run-a-program)
- [Windows](#windows)
- [macOS](#macos)
- [Linux](#linux)
- [FreeBSD](#freebsd)
- [Tests and CI](#tests-and-ci)
- [Troubleshooting](#troubleshooting)
- [What is tested in this checkout](#what-is-tested-in-this-checkout)
- [Desktop model, DPI and limitations](#desktop-model-dpi-and-limitations)

## Support matrix

| Platform | Compiler toolchain | Bootstrap | Launcher | dui backend | Status |
| --- | --- | --- | --- | --- | --- |
| Windows 10/11 (x64) | MSVC 2019/2022 (`cl.exe`, x64), PowerShell 5.1 + CMD | `scripts\bootstrap-from-c.ps1` | `bin\Swim.cmd` | Win32 | supported by the shared code; the chain and the PowerShell scripts run in CI (`windows-latest` MSVC), **not executed on this machine** |
| macOS 12+ (arm64 / x86_64) | Apple clang (`cc`), POSIX `sh` | `make bootstrap` / `sh scripts/bootstrap-from-c.sh` | `bin/Swim` | Cocoa / AppKit | **tested here** (macOS 26, arm64) |
| Linux (x86_64 / arm64) | `gcc` or `clang`, POSIX `sh` | `make bootstrap` | `bin/Swim` | X11 or Wayland (whichever the installed dui was built for) | supported by the shared code; the chain runs in CI (Ubuntu, gcc and clang), **not executed on this machine** |
| FreeBSD 13+ (x86_64) | base clang (`cc`), POSIX `/bin/sh` | `sh scripts/bootstrap-from-c.sh` | `bin/Swim` | X11 or Wayland (whichever the installed dui was built for) | supported by the shared code; the chain runs in CI (FreeBSD VM), **not executed on this machine** |

Language and console programs run anywhere a C11 compiler and either a POSIX
shell (macOS, Linux, FreeBSD) or PowerShell 5.1/CMD with MSVC (Windows) run:
the compiler is bootstrapped from C, the generated code is portable C11, and
the runtime is libc/Win32.  The GUI needs dui.

## What differs per platform

### The compiler toolchain

The compiler pipeline is identical everywhere; the platform-specific parts are
the C compiler, the driver scripts and a small host platform layer.

| | POSIX (macOS / Linux / FreeBSD) | Windows (MSVC) |
| --- | --- | --- |
| C compiler | `cc`, `clang` or `gcc` (`CC` / `SWIM_CC`) | `cl.exe` x64 (the supported toolchain; `clang`/`cc`/`gcc` are a fallback when `cl` is absent) |
| bootstrap | `make bootstrap` → `scripts/bootstrap-from-c.sh` | `scripts\bootstrap-from-c.ps1` |
| launcher | `bin/Swim` (POSIX `sh`) | `bin\Swim.cmd` (CMD) |
| native build | `scripts/build-native.sh` | `scripts\build-native.ps1` |
| demo | `scripts/run-demo.sh` | `scripts\run-demo.ps1` |
| install | `install.sh` (symlink) | `install.ps1` (bootstrap + launcher shim, prints `setx PATH`) |
| tests | `tests/run_tests.sh`, `tests/binding_test.sh`, `tests/bootstrap/cseed_*_diff.sh` | `tests\run_tests.ps1`, `tests\binding_test.ps1`, `tests\bootstrap\cseed_diff.ps1` |
| artifacts | `build/cseed/cseed`, `build/cseed-stage1/swim`, `build/cseed-stage2/swim` | `build\cseed\cseed.exe`, `build\cseed-stage1\swim.exe`, `build\cseed-stage2\swim.exe` |

The same chain runs on both families: C compiler → `cseed/` → Stage 1 →
language tests (89/89) → Stage 2 → byte-identical emitted C for all 18 compiler
sources.  On Windows the fixed point is checked with SHA256 hashes instead of
`cmp`, and the bootstrap locates `cl.exe` itself (on `PATH`, or through
`vswhere.exe` + `vcvars64.bat`), falling back to `clang`/`cc`/`gcc` when MSVC is
not installed; **MSVC is the supported Windows toolchain** (what CI uses).

The host layer is in the C sources, not in the scripts:

- `cseed/src/proc.c` (POSIX `fork`/`exec`, `realpath`, `mkstemp` vs Win32
  `CreateProcessA`, `GetFullPathNameA`, temp files), plus path separators and
  the Windows `SWIM_PATH` separator `;`;
- `runtime/swimrt*.c` (files/dirs/process/env: POSIX vs Win32; atomics through
  `_Interlocked*64` on `_MSC_VER`);
- the emitted C avoids compound literals, designated initializers,
  `__attribute__((cleanup))` and `<stdatomic.h>`, so it compiles under `cl`
  as well as under `cc`/`clang`/`gcc`.

There is no scripting runtime in either family: the scripts are
POSIX `sh` and PowerShell 5.1/CMD, and the tools they drive are native binaries.

### The dui backend

dui selects its native backend at **configure time**, from the desktop session
when there is one, and otherwise from the platform's own default:

- Windows: Win32 (the only backend);
- macOS: Cocoa/AppKit (the only backend);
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

```powershell
cmake -S native -B build\native -DSWIMDUI_WAYLAND=ON -DDUI_PREFIX=D:\dui-install
# (scripts\build-native.ps1 forwards the same switch)
```

Use `--wayland` **if and only if** the installed dui was built with Wayland.
The `libswimdui` shared library keeps that choice, so the programs do not need
the define themselves at build time; they just link the library.

### CMake generator

dui's own build runs its makefiles with **bmake** on macOS and FreeBSD (CMake's
makefile generator there writes things bmake cannot read — the CEF helper
bundle name with a space).  That is a constraint on building **dui**, not on
this repository: the binding's `native/CMakeLists.txt` is a plain, ordinary
CMake project and builds with the default generator on every platform
(including the Visual Studio generator on Windows).

The recipes below still recommend **Ninja** for dui (`brew install ninja`,
`pkg install ninja`, `choco install ninja` or the CMake-bundled Ninja), because
dui builds Skia as part of the tree and the parallel Ninja build is
significantly faster; CMake handles the bmake choice for the makefiles when
Ninja is not used.

CMake **4.0+** is required to build dui (its `CMakeLists.txt` declares
`cmake_minimum_required(VERSION 4.0)`); the binding itself needs 3.25+.
Installing a current CMake from Kitware is common on Linux distributions whose
packaged CMake is older.

### Link and library discovery (DLL vs dylib/so)

The compiler links every GUI program against the binding library with the
platform's own mechanism:

- **POSIX** — `bin/Swim` links `-lswimdui` with an **rpath** to the library
  directory (`-Wl,-rpath,<dir>`), which `Dui.link` supplies: a compiled program
  finds `libswimdui.dylib` (macOS) or `libswimdui.so` (Linux/FreeBSD) without
  `DYLD_LIBRARY_PATH`/`LD_LIBRARY_PATH`.  The rpath is the absolute build
  directory, so a binary moved elsewhere needs the loader variable (or a
  re-link, which `Swim run` does for you).
- **Windows** — there is no rpath.  `swimdui.dll` must be findable at run time:
  copy `build\native\swimdui.dll` next to the executable, or add
  `build\native` to `PATH`.  At link time the import library
  `swimdui.lib` in the library directory does the job (`swimdui.h` declares
  `__declspec(dllimport)` for consumers; the DLL build is `dllexport`), and
  `bin/Swim` / `bin\Swim.cmd` invoke the platform C compiler with the library
  directory.

`SWIMDUI_LIB_DIR` overrides the directory the **compiler** links against on
every platform (`Dui.link`'s `library_dir_env`).  It does not change the
runtime search path: a POSIX rpath is fixed at link time, and Windows still
resolves the DLL through the executable directory/`PATH`.  `scripts/run-demo.sh`
and `scripts\run-demo.ps1` set it, so the demo always links the local build.

The static/shared C runtime must also match: dui and Skia are built with the
same MSVC runtime as the binding (`/MT` static by default, `/MD` via dui's
`msvc/PropertySheets`); a mismatch shows up as link errors or a load failure.
On POSIX the C runtime is the system libc, so there is nothing to match.

### Theme resources at run time

dui needs its theme resources (`themes/`, `fonts/`, `lang/`) at run time.  The
installed dui puts them in `<prefix>/share/dui/resources`; the binding:

1. uses `SWIMDUI_RESOURCE_DIR` when set,
2. else a `resources/` directory next to the executable,
3. else the directory compiled into the library at build time:
   `<DUI_PREFIX>/share/dui/resources`.

`native/CMakeLists.txt` stages a copy into `build/native/resources/`
(`build\native\resources\` on Windows) as part of the build, so a program run
from the checkout works once `scripts/run-demo.sh` / `scripts\run-demo.ps1` (or
a test) points `SWIMDUI_RESOURCE_DIR` there.  Moving a built program elsewhere
means moving its resources too, or setting the variable.  The default theme
differs per platform (dui ships `windows11`, `macos26`, `gnome`,
`freebsd`/`polluxos` theme trees) — it is chosen by dui at start-up, not by the
binding.

### DPI

dui is DPI-aware (per-monitor on Windows; Retina scaling on macOS; scale factors
on X11/Wayland).  The binding sizes the window in points and divides the client
area by the display scale, so a program can lay out in points on every screen.
A snapshot is written at **device-pixel** resolution: a 390×260-point window
snapshots to 780×520 pixels at 2×.  The control frame getters
(`duiGetX/Y/Width/Height`) are the raw dui layout coordinates.

### Window decorations

The main window has native decorations on every platform by default
(`decorations: 2`); `decorations: 0` asks for a borderless window and also
turns off dui's shadow, which is what the phone-sized demo uses.  dui draws the
caption bar itself on Linux/FreeBSD (with a system-caption option for
compositors that own the title bar); the binding exposes only the two modes
above.  A SwimUI program is a plain executable, not a Windows resource app or a
macOS `.app` bundle — see the limitations at the end.

## Requirements

Common to every platform:

- A **C11 compiler** for Swim programs and for the compiler itself: the C seed
  in `cseed/` bootstraps it (`make bootstrap` on POSIX,
  `scripts\bootstrap-from-c.ps1` on Windows).
- **POSIX `sh`** on macOS/Linux/FreeBSD, or **PowerShell 5.1 + CMD** on
  Windows, for the launcher and the build/test scripts.
- For the native binding: a **C++20 compiler** and **CMake 3.25+**.
- A **dui install** built with the platform toolchain; building dui builds Skia
  as well and is the long part (tens of minutes, a few GB — see dui's
  [Build.md](https://github.com/rhett-lee/dui/blob/main/docs/Build.md)).
- A **desktop session** to show a window.  On CI/headless Linux use Xvfb
  (`xvfb-run`); a bare SSH session has no display for the X11 backend.

### Per-platform prerequisites

**Windows 10/11 (x64).**  Visual Studio 2019/2022 **Build Tools** with the
"Desktop development with C++" workload (MSVC v142/v143 x64, Windows 10/11 SDK)
— that provides `cl.exe`, the linker and the C++20 support.  PowerShell 5.1 is
part of Windows.  For dui and the binding: **CMake 3.25+** (4.0+ for dui),
**Ninja**, **Git for Windows** (dui uses git/patch to apply its Skia patches).
Run the scripts from an x64 **"Developer PowerShell for VS"** so `cl.exe`,
`INCLUDE` and `LIB` are configured (or let `scripts\bootstrap-from-c.ps1` find
`vcvars64.bat` through `vswhere.exe`).  MinGW and LLVM are neither required nor
tested; keep the checkout in a path without spaces (dui's scripts dislike them).

**macOS 12+.**  **Xcode command-line tools** (`xcode-select --install`) provide
`clang`, `clang++` and `make`; **CMake 3.25+** and (for dui) **Ninja + bmake**
via Homebrew:

```sh
xcode-select --install
brew install cmake ninja bmake
```

dui needs no extra frameworks beyond the system ones (its package brings
AppKit/Metal etc. via `dui::dui`).

**Linux.**  A C/C++ toolchain, `make`, **CMake 3.25+**, **Ninja**, `git`,
`patch`, LLVM/Clang, and dui's development packages (names differ per
distribution; this is the Debian/Ubuntu list from dui's Build.md):

```sh
sudo apt install -y \
  build-essential cmake ninja-build git patch llvm clang unzip \
  pkg-config \
  libfontconfig-dev libgl1-mesa-dev libgles2-mesa-dev libegl1-mesa-dev \
  libvulkan-dev libxext-dev libxcursor-dev libxi-dev libxrandr-dev \
  libdbus-1-dev libibus-1.0-dev
# add these for the Wayland backend:
sudo apt install -y libwayland-dev libxkbcommon-dev
```

On Fedora/OpenSUSE/openEuler the equivalents are in dui's
[Build.md](https://github.com/rhett-lee/dui/blob/main/docs/Build.md) (package
names differ: `fontconfig-devel`, `mesa-libGL-devel`, `wayland-devel`,
`libxkbcommon-devel`, …).  Headless boxes need Xvfb (`xvfb-run`).

**FreeBSD.**  The base system has `clang` as `cc`, `make` (bmake) and `patch`;
install the rest from packages:

```sh
pkg install cmake ninja git llvm gn fontconfig \
  mesa-libs vulkan-loader wayland libxkbcommon libXext libXcursor \
  libXi libXrandr dbus ibus
```

(The package names follow dui's Build.md; the `gn` package is needed for
Skia's build files, and dui's CMake fetches `gn` if it is missing.  Bash and GNU
make are not needed — the bootstrap falls back to a direct `$CC` compile when
bmake lacks `$(wildcard)`.)

## Build recipe

The same three steps work everywhere; the per-platform sections below only list
the package/toolchain differences.  (The compiler itself is step zero and needs
only a C compiler: `make bootstrap` or `scripts\bootstrap-from-c.ps1`.)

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

On Windows use the Visual Studio generator and `--config Release`:

```bat
cmake -S . -B build -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build --config Release
cmake --install build --config Release --prefix D:\dui-install
```

dui's own all-in-one build script, when your dui checkout ships it
(`scripts\build_dui_all_in_one.bat`; see dui's `docs/Build.md`) is an alternative on Windows.

### 2. Build the native binding

```sh
cd SwimUI
scripts/build-native.sh                 # Release, DUI_PREFIX=.dui-prefix
DUI_PREFIX=/opt/dui scripts/build-native.sh
scripts/build-native.sh --debug         # Debug library
scripts/build-native.sh --wayland       # dui built with Wayland
```

```powershell
cd SwimUI
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-native.ps1 -DuiPrefix D:\dui-install
# or CMake directly:
cmake -S native -B build\native -DDUI_PREFIX=D:\dui-install
cmake --build build\native --config Release
```

The result is `build/native/libswimdui.dylib`/`.so` (or
`build\native\swimdui.dll` on Windows) and the staged theme
resources in `build/native/resources/`.  `make native` is the same thing on
POSIX.  The binding needs the same generator/configuration as dui's build
(Visual Studio generator with `--config Release` on Windows).

### 3. Run a program

```sh
make bootstrap      # cc -> cseed -> stage 1 -> stage 2 + fixed point (no window)
make test           # the language test suite (no window)
make check          # type-check all programs, including examples/ui
make demo           # build the binding if needed, then run examples/ui/LibraryApp.sw
make demo-snapshot  # headless: write build/demo.png and quit
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1
.\bin\Swim.cmd run examples\ui\LibraryApp.sw
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\run-demo.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\run-demo.ps1 -Smoke   # headless
```

`scripts/run-demo.sh` exports the four variables a program needs and runs
`./bin/Swim run`:

```sh
export SWIMDUI_LIB_DIR="$PWD/build/native"
export SWIMDUI_RESOURCE_DIR="$PWD/build/native/resources"
export SWIM_PATH="$PWD/examples/ui"
./bin/Swim run examples/ui/LibraryApp.sw
```

`scripts\run-demo.ps1` does the same on Windows (`SWIM_PATH` uses `;` as the
separator), so the explicit form is:

```powershell
$env:SWIMDUI_LIB_DIR = "$PWD\build\native"
$env:SWIMDUI_RESOURCE_DIR = "$PWD\build\native\resources"
$env:SWIM_PATH = "$PWD\examples\ui"
.\bin\Swim.cmd run examples\ui\LibraryApp.sw
```

## Windows

**Prerequisites.** MSVC 2019/2022 Build Tools (x64 C++ workload + Windows SDK),
PowerShell 5.1, CMake 3.25+ (4.0+ for dui), Ninja, Git for Windows.  Run
everything from an x64 "Developer PowerShell for VS" (or `cmd.exe` after
`vcvars64.bat`).  The MSVC runtime must match dui's and Skia's: dui builds with
`/MT` (static) by default and supports `/MD` (dynamic) via its
`msvc/PropertySheets` scripts; a mismatch shows up as link errors.  Paths with
spaces break dui's build scripts, so keep the checkout in a space-free path.

**dui.** Use dui's all-in-one build script when your checkout ships it
(`scripts/build_dui_all_in_one.bat`; see dui's `docs/Build.md`), or the CMake
recipe above (`scripts/build_dui_all_in_one.bat`
in the dui checkout) or the CMake build:

```bat
cmake -S . -B build -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build --config Release
cmake --install build --config Release --prefix D:/dui-install
```

**Binding.**

```bat
cmake -S native -B build/native -DCMAKE_BUILD_TYPE=Release -DDUI_PREFIX=D:/dui-install
cmake --build build/native --config Release
```

(or `scripts\build-native.ps1`; use the same generator as dui's build, e.g. the
Visual Studio generator, so `--config Release` matches).

**Run time.** Windows has no rpath.  The compiled program (`Swim.cmd build`)
needs `swimdui.dll` findable: copy `build\native\swimdui.dll` next to the
executable, or add `build\native` to `PATH`.  Also set `SWIMDUI_RESOURCE_DIR`
(or place a `resources\` directory next to the executable).  `Swim.cmd run`
invokes the cached executable from the temp directory, so `PATH`/the variable
are the practical options.  `Swim.cmd` defaults `SWIM_CC=cl` and pins
`SWIM_RUNTIME` to `runtime\`.

Known cosmetic/behaviour notes that have not been exercised in this checkout:
the program is a **console-subsystem** executable, so Windows opens a console
window alongside the GUI; a `.ico`/version resource would have to be added by a
packaging step.

## macOS

**Prerequisites.** Xcode command-line tools (Apple Clang has C++20), Homebrew,
CMake 3.25+ (4.0+ for dui: `brew install cmake`), Ninja and bmake for dui
(`brew install ninja bmake`).  dui needs no extra frameworks beyond the system
ones; its package brings AppKit/Metal etc. via `dui::dui`.

**dui.**

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
  -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build -j
cmake --install build --prefix ../SwimUI/.dui-prefix
```

(Prefix with `-G Ninja` if the CEF examples are enabled — bmake cannot build
those; SwimUI does not need them.)

**Compiler and binding.** `make bootstrap` (or `sh scripts/bootstrap-from-c.sh`)
builds the compiler; `scripts/build-native.sh` builds the binding and the demo
follows the common recipe.  A window needs a logged-in desktop session; over
plain SSH there is no window server to attach to.

## Linux

**Prerequisites.** The package list is in
[Requirements](#per-platform-prerequisites).  A window needs `DISPLAY` (X11) or
`WAYLAND_DISPLAY` (Wayland); headless CI works with `xvfb-run -a make test` for
the tests and `xvfb-run -a make demo-snapshot` for a snapshot, with the
X11-built dui.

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

**Compiler and binding.** `make bootstrap`, then `make native` (or
`scripts/build-native.sh`), then `make test` / `make test-binding` /
`make demo`.

## FreeBSD

**Prerequisites.** The base system has clang, make (bmake) and patch; install
the rest from packages (the list is in
[Requirements](#per-platform-prerequisites)).

**dui.** FreeBSD without a desktop session defaults to **Wayland**; under X11
pass `-DDUI_ENABLE_WAYLAND=OFF` explicitly, or it will pick the session:

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
  -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
cmake --build build -j
cmake --install build --prefix ../SwimUI/.dui-prefix
```

**Compiler and binding.** Without GNU make the bootstrap is still plain `sh`:
`sh scripts/bootstrap-from-c.sh` falls back to a direct `$CC` compile of
`cseed/src/*.c` when `make cseed` is unavailable.  `make native` works with
bmake because the binding is plain CMake; `scripts/build-native.sh --wayland`
follows a Wayland-built dui.  FreeBSD is the one platform where dui also has a
compositor-drawn caption mode: a plain `WindowImplBase` window uses dui's
default; `decorations: 0` turns the caption off.  The PolluxOS desktop (a
FreeBSD distribution) needs dui built with `-DDUI_OS_POLLUXOS=ON` for the
system caption bar; the binding inherits whatever the dui build selected.

## Tests and CI

Both toolchain families run the same suites and the same expected files.

POSIX:

```sh
make test            # tests/run_tests.sh: 89/89 language tests
make check           # type-check every example, project and examples/ui program
make test-binding    # tests/binding_test.sh: 14/14 binding checks (PNG snapshots)
make bootstrap       # cc -> cseed -> stage 1 -> 89/89 -> stage 2 -> fixed point
make cseed-diff      # tests/bootstrap/cseed_*_diff.sh: tokens, AST, seed contract
```

Windows:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1   # 89/89
powershell -NoProfile -ExecutionPolicy Bypass -File tests\binding_test.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\bootstrap\cseed_diff.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
```

- The language suite is headless: it compiles and runs console programs only,
  so it runs on every platform, including CI.  `--filter`/`-Filter` selects
  cases and `SWIM_BIN`/`-Swim` points it at another compiler (Stage 1).
- The binding suite needs the native library, a window server and dui's theme
  resources; it drives the programs with `SWIMDUI_IMAGE`/`SWIMDUI_QUIT_MS` so
  the window opens, snapshots and closes by itself.  It is a desktop/local
  check, not a CI job.
- `tests/bootstrap/cseed_*_diff.sh` and `tests\bootstrap\cseed_diff.ps1` are
  headless and run in CI.

`.github/workflows/ci.yml` has a POSIX matrix — macOS (clang), Ubuntu (gcc and
clang), FreeBSD (via a VM action) — running `scripts/bootstrap-from-c.sh`,
`make test`, `make check` and `make cseed-diff`, plus a `windows-latest` MSVC
job (`ilammy/msvc-dev-cmd`, x64) running `scripts\bootstrap-from-c.ps1`,
`tests\run_tests.ps1`, `tests\bootstrap\cseed_diff.ps1` and a
`bin\Swim.cmd run` smoke test.  A POSIX portability job runs `dash -n` and
`shellcheck -s sh` over the shell scripts.  GUI/native builds need a dui
install and are desktop/local checks: documented here, deliberately not CI
jobs.

## Troubleshooting

**MSVC / Windows.**

- *`cl.exe` was not found* — open an x64 "Developer PowerShell for VS", or run
  `vcvars64.bat` first.  `scripts\bootstrap-from-c.ps1` tries `vswhere.exe` +
  `vcvars64.bat` when `cl` is not on `PATH`, then falls back to
  `clang`/`cc`/`gcc`; it stops with exit code 2 only when no C compiler is
  found.
- *`cl : Command line error D8016` / unknown `/std:c11`* — the installed MSVC is
  too old for C11 mode; update to a current Visual Studio 2019/2022 toolset.
- *`LNK2019: unresolved external symbol swimdui_*`* — the binding's import
  library was not found.  Build `libswimdui` (see step 2) and check
  `SWIMDUI_LIB_DIR` (or `Dui.link`'s `library_dir`); pass `-DDUI_PREFIX` to the
  binding's CMake.
- *`LNK2038` / runtime-library mismatch* — dui/Skia and the binding use
  different MSVC runtimes (`/MT` vs `/MD`).  Rebuild both with the same setting.
- *`cannot open input file 'runtime\swimrt.h'` / `SWIM_RUNTIME`* — run from the
  repository root (`bin\Swim.cmd` pins `SWIM_RUNTIME` itself), or set
  `SWIM_RUNTIME` to the checkout's `runtime\`.
- *`... cannot be loaded because running scripts is disabled`* — use
  `powershell -NoProfile -ExecutionPolicy Bypass -File ...` as in the examples.
- *the GUI opens a console window too* — expected: programs are
  console-subsystem executables (see [Windows](#windows)).

**The loader cannot find the library.**

- Windows: *`swimdui.dll` not found* — copy `build\native\swimdui.dll` next to
  the executable or add `build\native` to `PATH`; `dumpbin /dependents
  program.exe` shows what it wants.
- macOS: `otool -L program`; the rpath points at the build directory, so run
  with `DYLD_LIBRARY_PATH=build/native` after moving the binary
  (`bin/Swim run` re-links instead).
- Linux/FreeBSD: `ldd program`; use `LD_LIBRARY_PATH=build/native` after moving
  the binary.  The rpath is `-Wl,-rpath,<library_dir>` from `Dui.link`.
- `SWIMDUI_LIB_DIR` only affects the **link**; it does not change the loader's
  search path at run time.

**No resources.**

The program prints the directory it tried and exits when dui's themes are
missing.  Set `SWIMDUI_RESOURCE_DIR=build/native/resources` (or
`build\native\resources`), keep a `resources/` directory next to the
executable, or install dui with its resources (`<DUI_PREFIX>/share/dui/resources`
is the compiled-in fallback).

**No window / no display.**

X11 needs `DISPLAY`, Wayland needs `WAYLAND_DISPLAY`; an SSH session has
neither.  Use a local desktop session, or `xvfb-run -a make test-binding` /
`xvfb-run -a make demo-snapshot` with the X11-built dui.  Set
`SWIMDUI_QUIT_MS` for any non-interactive run.

**The program aborts with "rebuild the binding".**

`swimdui_sw_run` compares the library's ABI version with the shim's
(`SWIMDUI_ABI_VERSION`); an old `libswimdui` next to a new compiler (or the
reverse) is the cause.  Rebuild `libswimdui` and re-link.

**DPI / snapshot size surprises.**

Layout is in points, snapshots are in device pixels: a 390×260-point window is
780×520 pixels at 2×.  `duiGetX/Y/Width/Height` are raw dui coordinates;
`duiClientWidth/Height` is the point size.

## What is tested in this checkout

The development machine is:

- macOS 26.5.2 on Apple Silicon (arm64), Apple Clang 21, CMake 4.3.2;
- dui installed from the sibling `../dui` checkout into `.dui-prefix`;
- the compiler bootstrapped from the C seed (`make bootstrap`: `cc` → `cseed` →
  `build/cseed-stage1/swim` → `build/cseed-stage2/swim`, byte-identical C for
  the 18 compiler sources); `bin/Swim` runs `build/cseed-stage1/swim`;
- `libswimdui` built Release; `make test` (89 language tests), `make check`,
  `make native`, `make demo`, `make demo-snapshot` and the 14 binding checks
  are run on every change.

| Target | Compiler chain (89/89 + fixed point) | GUI/binding (14/14) | Status |
| --- | --- | --- | --- |
| macOS 12+ arm64 | tested here | tested here | **tested** |
| macOS 12+ x86_64 | same code and scripts | same code | supported, not executed here |
| Windows 10/11 x64 (MSVC) | CI (`windows-latest`) | shared C++/CMake code; needs dui | supported, **not executed here** |
| Linux X11 / Wayland | CI (Ubuntu gcc + clang) | shared code; needs a dui for the session | supported, **not executed here** |
| FreeBSD X11 / Wayland | CI (FreeBSD VM) | shared code; needs a dui for the session | supported, **not executed here** |

That means: **macOS (arm64) is tested**, and the full compiler chain is
exercised by CI on macOS, Ubuntu (gcc and clang) and FreeBSD.  Windows is
covered by the CI job, so the MSVC path is compiled and run there rather than
on this machine.  The GUI/binding suite is not in CI: it requires a dui install
and a desktop, so it is run locally on the desktop platforms.  Package lists and
generator notes for dui are carried over from dui's documentation; report/fix
what does not build on your platform.  The same caution applies to x86_64
macOS and to combinations the CI matrix does not cover.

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
  `scripts/run-demo.sh --smoke`, `tests/binding_test.sh`, or the PowerShell
  equivalents) so the window opens, renders, snapshots and closes by itself; on
  Linux wrap the run in `xvfb-run`.
- Cross-compilation is not supported (dui is configured per target, and the
  compiler/linker flags are those of the host).
