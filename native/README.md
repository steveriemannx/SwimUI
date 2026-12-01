# The native `Dui` binding

SwimUI's language is [Swim](../docs/swim.md), which compiles to C.  This
directory is the C++ side: a flat C ABI (`include/swimdui.h`) over
[dui](https://github.com/rhett-lee/dui), the cross-platform C++ UI library that
renders with Skia.  The ABI follows the other dui bindings — [DuiSharp],
[ruby_dui] — with opaque handles, dui's own control classes and dui's own
attribute names.

```
 .sw program (Swim)
   │  import Dui
   │
 examples/ui/Dui.sw               @extern declarations (labels and Swim types)
 examples/ui/Dui.link             the link spec: which C, which library
   │
 runtime/swimdui.c                SwimValue <-> C values, closures   (in every program)
   │
 libswimdui (this directory)      the ABI of include/swimdui.h
   │
 dui + Skia                       windows, controls, layout, rendering
```

## Building it

dui is consumed as an installed CMake package, not as a source subtree (its
link closure — Skia, the vendored image libraries, the platform frameworks —
only exists in its installed `duiConfig.cmake`).  Install dui first, then build
the binding.  One CMake project covers the four platforms; C++20 and CMake
3.25+ are required.

POSIX (macOS, Linux, FreeBSD):

```sh
cmake --install <dui>/build --prefix ../.dui-prefix   # from the dui checkout
scripts/build-native.sh                               # Release, .dui-prefix
scripts/build-native.sh --wayland                     # dui built with Wayland
scripts/build-native.sh --debug                       # Debug library
DUI_PREFIX=/opt/dui scripts/build-native.sh           # another dui install
# or directly:
cmake -S native -B build/native -DCMAKE_BUILD_TYPE=Release
cmake --build build/native
```

Windows (x64 Developer PowerShell, MSVC):

```powershell
cmake --install <dui>\build --config Release --prefix D:\dui-install
scripts\build-native.ps1 -DuiPrefix D:\dui-install    # Release
# or directly:
cmake -S native -B build\native -DDUI_PREFIX=D:\dui-install
cmake --build build\native --config Release
```

The result is `build/native/libswimdui.dylib` (macOS), `libswimdui.so`
(Linux/FreeBSD) or `build\native\swimdui.dll` + `swimdui.lib` (Windows), plus
`build/native/resources/` (dui's theme resources, staged).  The compiler finds
the library through `examples/ui/Dui.link` (`library_dir`, overridden by
`SWIMDUI_LIB_DIR`), and the tests and demos point the library at the resources
with `SWIMDUI_RESOURCE_DIR`.

| Platform | dui backend | Configure | Run-time library |
| --- | --- | --- | --- |
| Windows 10/11 (x64) | Win32 | `cmake -S native -B build\native -DDUI_PREFIX=...` + `--config Release` | `swimdui.dll` next to the program or on `PATH` |
| macOS 12+ (arm64/x86_64) | Cocoa/AppKit | same (Apple Clang); dui's package brings the frameworks | `libswimdui.dylib` found through the rpath `Dui.link` adds |
| Linux (x86_64/arm64) | X11 (default) or Wayland | same; `-DSWIMDUI_WAYLAND=ON` for a Wayland-built dui | `libswimdui.so` found through the rpath |
| FreeBSD (x86_64) | X11 (default) or Wayland | same; `-DSWIMDUI_WAYLAND=ON` for a Wayland-built dui | `libswimdui.so` found through the rpath |

The CMake project is the same code on every platform; the per-platform parts are
CMake's own: `find_package(dui CONFIG REQUIRED)` from `DUI_PREFIX`; on UNIX
outside Apple the pkg-config imported targets dui's config expects are created
first (EGL/GLES, Wayland, xkbcommon, X11, …), on Windows `NOMINMAX` and
`WIN32_LEAN_AND_MEAN` are defined for the dui headers.  The Wayland switch is
`SWIMDUI_WAYLAND` (it propagates `DUI_WAYLAND=1` to consumers).

### Platform assumptions that were removed

The first version of the binding was written on macOS; making it build and run
on all four platforms meant removing these assumptions (they are what to check
if a platform regresses):

- **A hard-coded `libswimdui.dylib`.**  The scripts and docs now know the three
  names (`libswimdui.dylib`, `libswimdui.so`, `swimdui.dll`), CMake sets
  `OUTPUT_NAME`/`SOVERSION`, and nothing assumes a `.dylib` suffix.
- **POSIX-only linking.**  `Dui.link`'s `library_dir` used to become `-L` plus
  an rpath.  On Windows there is no rpath: the binding exports its ABI with
  `__declspec(dllexport)` (when built, `SWIMDUI_BUILD`) and consumers import it
  with `__declspec(dllimport)` (`native/include/swimdui.h`), the directory
  supplies the import library, and the DLL is found at run time (next to the
  executable or on `PATH`).
- **A macOS-only resource lookup.**  The resource directory is resolved the same
  way everywhere: `SWIMDUI_RESOURCE_DIR`, then `resources/` next to the
  executable, then the `SWIMDUI_DEFAULT_RESOURCE_DIR` compiled in from
  `DUI_PREFIX` (`<prefix>/share/dui/resources`).  No `NSBundle`/
  `_NSGetExecutablePath` assumption remains.
- **One backend.**  The backend is dui's choice per platform (Win32, Cocoa,
  X11, Wayland); the binding does not assume Cocoa or X11.  A Wayland-built dui
  is selected with `SWIMDUI_WAYLAND`/`--wayland`, and the X11 pkg-config
  dependencies are only created when they exist.
- **No Windows C++ dialect surprises.**  `NOMINMAX`/`WIN32_LEAN_AND_MEAN` and
  the DLL import/export macros above are set from CMake, not by editing
  sources, and the shared library is a plain `lib`/`bin` artifact, not a
  framework or bundle.

## What the ABI offers

The contract is `include/swimdui.h`; the Swim side is the `@extern` declarations
in `examples/ui/Dui.sw` (adapted to this ABI by `runtime/swimdui.c`).
In short:

* **application** — `swimdui_run` (blocks, calls back on the UI thread),
  `swimdui_quit`, `swimdui_after` (one-shot timer), `swimdui_log`;
* **window** — `swimdui_window(title, w, h, background, decorations,
  on_closed)`, `swimdui_on_ready`, `swimdui_client_width/height`,
  `swimdui_close`;
* **tree** — `swimdui_create(parent, "VBox")`, `add/insert/remove/clear`,
  `destroy`, `find`;
* **attributes** — `swimdui_set_str/int/double/bool/color`, `set_font`,
  `set_shape`: dui's XML attribute names, e.g. `"width" = "stretch"`,
  `"padding" = "12,12,12,12"`, `"bkcolor" = "#FF101318"`;
* **reads** — text, value, checked, visible, type, frame;
* **events** — `swimdui_on(handle, event, cb, user)` and `swimdui_raise` for
  tests; `CLICK`, `SELECT`, `TEXT_CHANGED`, `VALUE_CHANGED`;
* **tests/docs** — `SWIMDUI_IMAGE` asks for a PNG snapshot,
  `SWIMDUI_QUIT_MS` closes the window after that many milliseconds.

## Controls and attributes the SwiftUI layer uses

dui has no shape control and no "tap" container, so the binding adds two
classes of its own: `Shape` (`swimdui_set_shape`) — rectangle, rounded
rectangle, circle, line — and `TapBox`/`TapVBox`/`TapHBox`, containers that turn
a completed press into `kEventClick`.

| SwiftUI | class | attributes |
| --- | --- | --- |
| `Text` | `Label` | `text`, `text_align`, `single_line`, `normal_text_color`, plus `swimdui_set_font` |
| `Button` | `Button` | `text`, `normal_text_color`, `normal_color`/`hot_color`/`pushed_color`, `border_round` |
| `TextField` | `RichEdit` | `text`, `prompt_text`, `single_line`, `normal_text_color` |
| `Toggle` | `Switch` | `text`, `selected` |
| `Slider` | `Slider` | `min`, `max`, `value` |
| `ProgressView` | `Progress` | `min`, `max`, `value` |
| `VStack` | `VBox` (or `TapVBox`) | `child_margin_y`, `child_halign`, `padding`, `bkcolor`, `border_round` |
| `HStack` | `HBox` (or `TapHBox`) | `child_margin_x`, `child_valign` |
| `ZStack` | `Box` (float layout; children carry `halign`/`valign`) | |
| `List`, `ScrollView` | `ScrollBox` + an inner `VBox`/`HBox` | |
| `Spacer` | `Control` | `width`/`height` `stretch` |
| `Divider` | `Control` | `bkcolor`, `height` 1 |
| `Rectangle`/`Circle`/… | `Shape` | `swimdui_set_shape` |

Colours are `0xAARRGGBB` on the ABI; dui's attribute strings are
`"#AARRGGBB"`, which the binding formats for you.  A negative colour clears the
attribute.  Fonts: `swimdui_set_font(handle, size, bold)` registers a font id of
that size on the fly, so the layer can follow SwiftUI's type ramp (11–34 pt).

## Why a shim library and not a per-program compile

The binding is ~1,000 lines of C++ around dui.  Compiling that once into
`libswimdui` keeps a `.sw` program's build a plain C compile (the compiler adds
only `runtime/swimdui.c`), and keeps the dui/Skia link flags in one place
(`duiConfig.cmake`).  It is the same trade DuiSharp and ruby_dui make.

[DuiSharp]: https://github.com/wieslawsoltes/DuiSharp
[ruby_dui]: https://github.com/wieslawsoltes/ruby_dui
