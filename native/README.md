# The native `Dui` binding

SwimUI's language is [Swim](../docs/swim.md), which compiles to C.  This
directory is the C++ side: a flat C ABI (`include/swimdui.h`) over
[dui](https://github.com/rhett-lee/dui), the cross-platform C++ UI library that
renders with Skia.  The ABI follows the other dui bindings — [pydui],
[DuiSharp], [ruby_dui] — with opaque handles, dui's own control classes and
dui's own attribute names.

```
 .sw program (Swim)
   │  import Dui
   │
 src/swimc/native_dui.py          the function table the compiler checks/emits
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
only exists in its installed `duiConfig.cmake`).  Install dui first, then:

```sh
cmake --install <dui>/build --prefix ../.dui-prefix   # from the dui checkout
cmake -S native -B build/native -DCMAKE_BUILD_TYPE=Release
cmake --build build/native
```

The result is `build/native/libswimdui.<so|dylib|dll>` and
`build/native/resources/` (dui's theme resources, staged).  The compiler finds
the library through `SWIMDUI_LIB_DIR` (default `build/native`), and the tests
and demos point the library at the resources with `SWIMDUI_RESOURCE_DIR`.

Platform matrix (the same one dui supports):

| Platform | dui backend | How the binding is built |
| --- | --- | --- |
| Windows | Win32 | `cmake -S native -B build/native -DDUI_PREFIX=...` |
| macOS | Cocoa/AppKit | same; dui's package brings the frameworks |
| Linux | X11 (default) | same; `-DSWIMDUI_WAYLAND=ON` for a Wayland-built dui |
| FreeBSD | X11 (default) | same; `-DSWIMDUI_WAYLAND=ON` for a Wayland-built dui |

## What the ABI offers

The contract is `include/swimdui.h`; the Swift side is `src/swimc/native_dui.py`.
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
(`duiConfig.cmake`).  It is the same trade pydui, DuiSharp and ruby_dui make.

[pydui]: https://github.com/wieslawsoltes/pydui
[DuiSharp]: https://github.com/wieslawsoltes/DuiSharp
[ruby_dui]: https://github.com/wieslawsoltes/ruby_dui
