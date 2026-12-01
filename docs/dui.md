# The `Dui` module

`Dui` is the native GUI module of SwimUI: a flat, procedural binding of
[dui](https://github.com/rhett-lee/dui) — the cross-platform C++ UI library that
renders with [Skia](https://skia.org) — exposed to Swim as free functions.

A `.sw` file that writes

```swift
import Dui
```

gets the functions below.  `Dui` is a normal Swim module,
[`examples/ui/Dui.sw`](../examples/ui/Dui.sw): every function is a bodyless
`@extern("swimdui_sw_*")` declaration with its Swift-style labels and types, and
the sidecar [`examples/ui/Dui.link`](../examples/ui/Dui.link) adds the C shim
(`runtime/swimdui.c`) to the program's C sources and links `-lswimdui`.  The
compiler treats those declarations like any other function (label/type checking,
return-type inference) and emits direct C calls into the shim, which in turn
calls the shared library `libswimdui` (`native/`, ABI in
`native/include/swimdui.h`).  See
[internals.md](internals.md#extern-declarations-and-link-specifications) for
that wiring — the compiler contains no Dui-specific code.

The self-hosted compiler (`src/swim/`) implements `@extern` declarations and
`.link` sidecars, so `bin/Swim` (POSIX) / `bin\Swim.cmd` (Windows) builds the
whole UI stack; the C seed in
`cseed/` only bootstraps that compiler (it compiles `src/swim/*.sw` and nothing
else), so it never builds a program that imports `Dui`.  See
[bootstrap.md](bootstrap.md) for the chain.

This is the **raw** layer.  Applications normally use the SwiftUI-shaped view
layer (`import SwimUI`, `examples/ui/SwimUI.sw`) documented in
[swiftui.md](swiftui.md); `Dui` is what that layer is written against, and what
you use when you want direct control of dui.

```
 .sw program  ──import Dui──▶  Dui.sw (declarations)  ──C──▶  runtime/swimdui.c shim
                                                         │  flat C ABI
                              libswimdui (native/)  ◀──────┘
                                     │
                              dui + Skia
```

---

## Contents

- [Requirements and build](#requirements-and-build)
- [The application model](#the-application-model)
- [Function reference](#function-reference)
  - [Application](#application)
  - [Window](#window)
  - [Control tree](#control-tree)
  - [Attributes](#attributes)
  - [Reading values back](#reading-values-back)
  - [Events](#events)
  - [Tests and documentation](#tests-and-documentation)
- [Constants](#constants)
- [Attributes and formats](#attributes-and-formats)
- [Controls](#controls)
- [Environment variables](#environment-variables)
- [A worked example](#a-worked-example)
- [Errors](#errors)
- [Limitations](#limitations)
- [Testing](#testing)

---

## Requirements and build

A program that imports `Dui` needs the native binding built once:

```sh
# 1. dui, installed as a CMake package (from the dui checkout):
cmake --install <dui>/build --prefix .dui-prefix

# 2. the binding:
make native          # = scripts/build-native.sh
```

On Windows (x64 Developer PowerShell, MSVC):

```powershell
cmake --install <dui>\build --config Release --prefix D:\dui-install
scripts\build-native.ps1        # or the CMake commands in native/README.md
```

This produces `build/native/libswimdui.<dylib|so>` (or
`build\native\swimdui.dll` on Windows) and stages dui's theme resources into
`build/native/resources/`.  The compiler looks for the library
in `build/native` unless `SWIMDUI_LIB_DIR` points elsewhere (it overrides the
`library_dir` of `Dui.link`), and a running
program finds the theme resources through `SWIMDUI_RESOURCE_DIR` (see
[Environment variables](#environment-variables)).  `./bin/Swim run` /
`.\bin\Swim.cmd run` and their `build` forms then work exactly like they do for
a console program: the compiler compiles `runtime/swimdui.c` into the program,
links `-lswimdui` and adds an rpath to the library directory on POSIX, so the
executable starts without any environment variable (the resources still need to
be found at run time).  Windows has no rpath: `swimdui.dll` must be next to the
executable or on `PATH` — see [platforms.md](platforms.md#windows).

The [native binding README](../native/README.md) has the binding's own
architecture notes, the four-platform build commands and the dui-class ↔
SwiftUI mapping table.

## The application model

A GUI program does all of its work inside the callback it passes to `duiRun`:

```swift
import Dui

duiRun {
    // The dui application is initialised and its window framework is up.
    // Build the window here, then the control tree.
    let window = duiWindow(title: "Hello", width: 390, height: 300,
                           background: 0xFF0B0C10, decorations: 2,
                           onClosed: {})
    let root = duiCreate(parent: window, className: "VBox")
    let label = duiCreate(parent: root, className: "Label")
    duiSet(handle: label, name: "text", value: "Hello, dui!")
}
// duiRun returns when the window closes.
```

- `duiRun` blocks and runs dui's message loop on the calling thread.  Everything
  the program does with the UI happens in the callbacks (the `duiRun` body,
  `duiAfter`, and control event handlers) — all on that one UI thread.
- The window must be created inside the `duiRun` body; `duiCreate` additionally
  needs the window.  Creating a window outside `duiRun` fails and reports to
  stderr.
- Controls form a tree: the window is not itself a control, but its root box is
  added to it with `duiAddChild(parent: window, child: root)` (or by passing the
  window handle as the `parent` of `duiCreate`).  The root of a window must be a
  box (`Box`, `VBox`, `HBox`, …): that is dui's requirement.
- One application, one window.  `duiQuit()` (or closing the window) ends the
  message loop and makes `duiRun` return.  A program that wants a second window
  has to be written as a second process.
- `duiAfter(ms:){...}` posts a one-shot callback to the UI thread; it is how a
  program (and the test hooks) does something after the first frame.
- `duiOnReady {}` registers a callback that runs once the window has been shown,
  before the first frame is drawn — useful when the program needs
  `duiClientWidth()`/`duiClientHeight()`.

## Function reference

The Swim names and argument labels are exactly as listed.  Every function is a
free function of the `Dui` module; it returns `()` unless a result type is
shown.  Handles are `Int`: `0` means "none" (or a failed call); the window
handle is `1`; controls get handles from `16` up.

### Application

| Function | Result | What it does |
| --- | --- | --- |
| `duiRun(_ build: () -> Void)` | — | Starts dui and blocks in its message loop until the window closes.  `build` runs once the framework is ready, on the UI thread; create the window and control tree there. |
| `duiQuit()` | — | Ends the application: closes the window and makes `duiRun` return. |
| `duiAfter(ms: Int, _ action: () -> Void)` | — | Runs `action` once, `ms` milliseconds from now, on the UI thread.  `ms < 1` is clamped to 1. |
| `duiLog(_ message: String)` | — | Writes a line to stderr (flushed; does not go through `print`). |
| `duiVersion()` | `String` | The binding's version string: `SwimUI Dui binding 1.0 (dui + Skia)`. |

### Window

| Function | Result | What it does |
| --- | --- | --- |
| `duiWindow(title: String, width: Int, height: Int, background: Int, decorations: Int, onClosed: () -> Void)` | `Int` | Creates the main window (only inside `duiRun`; only once) and returns its handle (`1`).  `width`/`height` are in points (the binding divides by the display scale), `background` is `0xAARRGGBB` and paints the client area, `decorations` is `0` (borderless, no shadow) or `2` (native caption bar and shadow), `onClosed` runs when the user closes the window.  A non-positive width/height falls back to 390×844. |
| `duiClientWidth()` / `duiClientHeight()` | `Int` | The window's client area in points. |
| `duiOnReady(_ action: () -> Void)` | — | Registers the callback that runs after the window is shown, before the first frame.  At most one; the last registration wins. |
| `duiClose()` | — | Closes the window; the same as `duiQuit()`. |

### Control tree

| Function | Result | What it does |
| --- | --- | --- |
| `duiCreate(parent: Int, className: String)` | `Int` | Creates a control of the dui class `className` (`"VBox"`, `"Label"`, …; see [Controls](#controls)) and adds it to `parent` — the window handle, or a container handle.  Returns `0` (and reports to stderr) for an unknown class. |
| `duiAddChild(parent: Int, child: Int)` | — | Adds (or re-parents) `child` under `parent`; the window handle makes `child` the window's root box. |
| `duiInsertChild(parent: Int, index: Int, child: Int)` | — | Inserts `child` at `index` (clamped) into a container. |
| `duiRemoveChild(parent: Int, child: Int)` | — | Removes `child` from `parent` and **destroys it and its subtree**; handles of the subtree become invalid. |
| `duiClearChildren(parent: Int)` | — | Removes and destroys every child of `parent`. |
| `duiDestroy(handle: Int)` | — | Destroys a control (and its subtree), detaching it from its parent first. |
| `duiFind(root: Int, name: String)` | `Int` | Finds the first control with dui's `name` attribute below `root` (a control or the window); `0` when not found. |

Handle liveness: dui owns the controls and deletes a subtree when its parent is
deleted.  Every handle is registered with dui's own liveness token, so using a
handle whose control has been destroyed is reported as an error instead of
dereferencing freed memory — see [Errors](#errors).

### Attributes

dui controls are configured exactly as in dui's XML: an attribute **name** and a
**value string**.  The binding forwards the pair to `Control::SetAttribute`, so
every dui attribute works, and dui's documentation and examples carry over.

| Function | What it does |
| --- | --- |
| `duiSet(handle: Int, name: String, value: String)` | Sets a dui attribute from its string form. |
| `duiSetInt(handle: Int, name: String, value: Int)` | The same, formatting the integer (`%lld`). |
| `duiSetDouble(handle: Int, name: String, value: Double)` | The same, formatting with four decimals (`%.4f`). |
| `duiSetBool(handle: Int, name: String, value: Bool)` | The same, as `"true"`/`"false"`. |
| `duiSetColor(handle: Int, name: String, argb: Int)` | Sets a colour attribute.  The value is `0xAARRGGBB`; a value below `0x1000000` is treated as opaque `0xRRGGBB`; `0` clears the attribute.  dui's `"#AARRGGBB"` string form is written for you. |
| `duiSetFont(handle: Int, size: Int, bold: Bool)` | Registers a font of `size` points (bold or not) on the fly and sets it on a text control.  Works on `Label` and controls derived from it (`Button`, `CheckBox`, `Switch`, `Progress`, `Slider`, …); a `RichEdit` rejects it. |
| `duiSetShape(handle: Int, shape: Int, fill: Int, stroke: Int, strokeWidth: Int, cornerRadius: Int)` | Configures the binding's `Shape` control (see [Shape](#shape)).  `fill`/`stroke` are `0xAARRGGBB`; `0` means "none". |

### Reading values back

| Function | Result | What it does |
| --- | --- | --- |
| `duiGetText(handle: Int)` | `String` | The text of a `Label`/`Button`/`CheckBox`/`Switch`/`Progress`/`Slider` or of a `RichEdit`; `""` otherwise. |
| `duiGetValue(handle: Int)` | `Double` | The value of a `Progress`, `Slider`, `RangeSlider` or `CircleProgress`; `0` otherwise. |
| `duiGetChecked(handle: Int)` | `Bool` | Whether a `CheckBox`/`Switch`/`Option` is selected; `false` otherwise. |
| `duiGetVisible(handle: Int)` | `Bool` | Whether the control is visible. |
| `duiGetType(handle: Int)` | `String` | The dui class name of the control (for the window handle: `"Window"`; for the binding's own controls: `"Shape"`, `"TapVBox"`, …). |
| `duiGetX(handle:)`, `duiGetY(handle:)`, `duiGetWidth(handle:)`, `duiGetHeight(handle:)` | `Int` | The laid-out frame of the control in dui's window coordinates.  These are the coordinates dui lays out in after DPI scaling; the `duiClient*` pair is divided by the display scale instead, because a program sizes in points. |

### Events

There are four event kinds (see [Constants](#constants)):

| Function | What it does |
| --- | --- |
| `duiOn(handle: Int, event: Int, action: () -> Void)` | Subscribes `action` to an event of a control.  The usual call shape is a trailing closure: `duiOn(handle: button, event: eventClick) { … }`.  The subscription lives until the application ends; there is no unsubscribe.  Subscribing to `CLICK` on the **window** handle means "the window closed". |
| `duiRaise(handle: Int, event: Int)` | Raises an event on a control as a pointer would, so a test can drive the program without a mouse.  For `SELECT` on a check box it toggles the box first, then sends the event (matching what a click does). |

A control's own state changes may fire events too: writing `value` on a slider
raises `VALUE_CHANGED`, and writing `text` on a `RichEdit` raises
`TEXT_CHANGED`.  The events are delivered on the UI thread.

### Tests and documentation

These are the hooks the documentation, the build scripts and the tests use to
drive a GUI program without a person.  A plain application never needs them.

| Function | Result | What it does |
| --- | --- | --- |
| `duiImagePath()` | `String` | The path in `SWIMDUI_IMAGE` (or `SWIMUI_IMAGE`), `""` when unset. |
| `duiAutoQuitMs()` | `Int` | The time in `SWIMDUI_QUIT_MS` (or `SWIMUI_QUIT_MS`), `0` when unset. |
| `duiSnapshot(after: Int, path: String)` | — | Writes a PNG of the window to `path` after `after` milliseconds (the binding also snapshots automatically when `SWIMDUI_IMAGE` is set at startup — the layer uses that). |

`SWIMDUI_IMAGE` is how `scripts/run-demo.sh --smoke` and the tests capture a
frame; the binding automatically schedules the snapshot 900 ms after the window
is shown and `SWIMDUI_QUIT_MS` auto-closes it, so a headless test never starts
an interactive window.

## Constants

The binding's constants are plain `Int` values.  There are no Swim enums for
them, so declare them where you use them (the SwiftUI layer does exactly this):

```swift
// native/include/swimdui.h
let eventClick = 1
let eventSelect = 2
let eventTextChanged = 3
let eventValueChanged = 4

let shapeRect = 1
let shapeRoundedRect = 2
let shapeCircle = 3
let shapeLine = 4

let decorationsNone = 0
let decorationsFull = 2
```

## Attributes and formats

The values are dui's own; the ones that matter most:

| Attribute | Value format | Notes |
| --- | --- | --- |
| `width`, `height` | int (`"140"`), `"stretch"`, `"auto"`, or a percentage (`"50%"`) | int is fixed size in points; `stretch` fills the parent; `auto` sizes to content; `%` is relative to the parent.  Default is `stretch`. |
| `min_width`, `min_height`, `max_width`, `max_height` | int / percentage | Constraints. |
| `margin`, `padding` | `"left,top,right,bottom"`, or a single int for all four sides | `padding` is inside the control, `margin` outside. |
| `halign`, `valign` | `"left"/"center"/"right"`, `"top"/"center"/"bottom"` | Where the control sits inside the space the layout gives it. |
| `align` | `"hcenter,vcenter"`, `"left,top"`, … | `halign` and `valign` at once (horizontal values `left`/`hcenter`/`right`, vertical `top`/`vcenter`/`bottom`). |
| `text_align` | `"left,top"`, `"hcenter,vcenter"`, … | Text alignment inside a label (use `hcenter`/`vcenter` here, not `center`). |
| `bkcolor` | colour | Background. |
| `normal_color`, `hot_color`, `pushed_color`, `disabled_color` | colour | Per-state background colour (buttons, check boxes, …). |
| `normal_text_color`, `hot_text_color`, … | colour | Per-state text colour. |
| `border_color`, `normal_border_color`, … | colour | Border colours. |
| `border_size` | int or `"l,t,r,b"` | Border width. |
| `border_round` | `"8"` or `"x,y"` | Corner radius. |
| `child_margin_x`, `child_margin_y` | int | Spacing between the children of a `VBox`/`HBox` (the equivalent of SwiftUI's `spacing:`). |
| `child_halign`, `child_valign` | `"left"`/`"center"`/… | Default alignment of the container's children. |
| `selected` | `"true"`/`"false"` | Check box, switch, option. |
| `min`, `max`, `value` | number | Slider and progress range and current value. |
| `text`, `prompt_text` | string | Label/button text; text field placeholder. |
| `single_line`, `multi_line` | `"true"`/`"false"` | Text layout of a label / text field. |
| `name` | string | The name `duiFind` searches for; unique per window is recommended. |
| `enabled`, `visible`, `mouse_enabled` | `"true"`/`"false"` | Behaviour switches; `enabled=false` greys a control out and stops it receiving input.  Focus: `no_focus`, `tab_stop`, `show_focus_rect`. |
| `cursor_type` | `"hand"`, `"arrow"`, `"ibeam"`, … | Mouse cursor over the control. |
| `float` | `"true"`/`"false"` | Absolute positioning inside the parent (used by `ZStack`-like layouts). |

**Colours.**  The Swim surface takes `Int` colours as `0xAARRGGBB`; dui's
attribute string is `"#AARRGGBB"` and the binding writes it for you.  A value
without the alpha byte (`0xRRGGBB`) is treated as opaque, and `0` clears the
attribute.  `0xAARRGGBB` is the same convention as dui's `#AARRGGBB` XML
strings.

**Fonts.**  `duiSetFont` registers a font id of that exact point size (bold
variant included) and sets it on the control, so a program can follow a type
ramp by calling it with different sizes.  There is no font-family API in the
binding: dui's theme font is used.

**Events from attributes.**  dui raises some events when an attribute is
written (a slider's `value`, a text field's `text`), which is why a test that
writes `value` and then calls `duiRaise` sees two notifications.  This is
documented dui behaviour, not a binding quirk.

## Controls

`duiCreate` accepts the following class names.  They are dui's classes, except
`Shape`/`TapBox`/`TapVBox`/`TapHBox`, which the binding adds (`native/src/`).

| Class | dui base | Use it for |
| --- | --- | --- |
| `Box`, `VBox`, `HBox`, `HFlowBox`, `VFlowBox` | dui boxes | Layout containers.  `VBox`/`HBox` are the vertical/horizontal stacks (`child_margin_y`/`child_margin_x`, `child_halign`/`child_valign`).  `Box` positions children freely (`float` + `halign`/`valign`). |
| `TapBox`, `TapVBox`, `TapHBox` | the binding's `TapBox<Base>` | The same layout containers, but a completed press raises `CLICK` — what an `.onTapGesture` on a stack needs. |
| `ScrollBox`, `VScrollBox`, `HScrollBox`, `ListBox`, `VListBox`, `HListBox`, `ListBoxItem`, `GridBox` | dui | Scrolling, lists and grids.  Children are built with `duiCreate`; there is no item-model API. |
| `Control` | dui | Spacer / divider / placeholder; size it with `width`/`height`, paint with `bkcolor`. |
| `Label` | dui | Text: `text`, `text_align`, `single_line`/`multi_line`, `normal_text_color`, `duiSetFont`. |
| `Button` | dui | `text`, state colours (`normal_color`, `hot_color`, `pushed_color`), `normal_text_color`, `border_round`. |
| `RichEdit` | dui | Single- or multi-line text field: `text`, `prompt_text`, `single_line`.  It is a scrolling host, not a `Label` — `duiSetFont` rejects it. |
| `CheckBox`, `Option` | dui | Check box / radio option: `text`, `selected`, `selected_*` colours. |
| `Switch` | dui | Toggle: `text`, `selected` (and `duiGetChecked`). |
| `Slider`, `RangeSlider` | dui `Progress` | `min`, `max`, `value`; `duiGetValue`.  `VALUE_CHANGED` events. |
| `Progress`, `CircleProgress` | dui | `min`, `max`, `value`; `duiGetValue`. |
| `Combo`, `SpinBox`, `TabBox`, `TreeView`, `RichText` | dui | The remaining dui controls the binding exposes; configure them with dui's attributes. |
| `Shape` | the binding's `ShapeControl` | Rectangles, rounded rectangles, circles and lines painted with dui's renderer — see below. |

Anything else (`"Wibble"`) fails with a stderr report and returns handle `0`.
The list lives in `native/src/shim.cpp` (`create_control`); adding a class is a
few lines there.

### Shape

dui has no shape control (rectangles are borders, circles are images), so the
binding adds one for the layer's `Rectangle`/`RoundedRectangle`/`Circle`/
`Divider`.  Create it as a normal control and configure it with
`duiSetShape`:

```swift
let circle = duiCreate(parent: root, className: "Shape")
duiSetShape(handle: circle, shape: shapeCircle,
            fill: 0xFF34C759, stroke: 0, strokeWidth: 0, cornerRadius: 0)
duiSetInt(handle: circle, name: "width", value: 40)
duiSetInt(handle: circle, name: "height", value: 40)
```

The shapes are `shapeRect`, `shapeRoundedRect` (use `cornerRadius`),
`shapeCircle` (fills a circle of the smaller side) and `shapeLine` (a horizontal
line of `strokeWidth` height, or `fill` when no stroke).  The control also
accepts the attributes `shape` (`"rect"`, `"rounded_rect"`, `"circle"`,
`"line"`), `fill` (hex), `border_round` and `border_size`, for symmetry with
dui's controls.  A `Shape` takes its size from the layout, not from text.

## Environment variables

| Variable | Read by | Meaning |
| --- | --- | --- |
| `SWIMDUI_LIB_DIR` | the compiler | The directory holding `libswimdui` (the import library on Windows); default `<repo>/build/native`.  It changes the **link** only: at run time POSIX uses the rpath and Windows searches the executable's directory/`PATH`. |
| `SWIMDUI_RESOURCE_DIR` | the library, at startup | dui's theme resources (`fonts/`, `lang/`, `themes/`).  The native build stages a copy in `build/native/resources/`; the compiled-in fallback is `<DUI_PREFIX>/share/dui/resources`.  Without resources the application cannot start (the binding prints which directory it tried and exits). |
| `SWIMDUI_IMAGE` (or `SWIMUI_IMAGE`) | the library | Where to write a PNG snapshot of the window; the binding schedules it automatically after the first frames. |
| `SWIMDUI_QUIT_MS` (or `SWIMUI_QUIT_MS`) | the library | Auto-close the window after that many milliseconds.  Always set this for a non-interactive run. |
| `SWIMDUI_PIXEL_ORDER` | the library | `"bgra"` forces the snapshot pixel order; the binding already picks it per platform (auto on Windows/Wayland).  Rarely needed. |
| `DUI_PREFIX` | `native/CMakeLists.txt`, `scripts/build-native.sh`, `scripts\build-native.ps1` | The installed dui to link against. |

The compiler-level environment (`SWIM_CACHE`, `SWIM_PATH`, `SWIM_CC`) applies to
every program and is documented in [internals.md](internals.md).

## A worked example

A complete, runnable program: a window with a label, a button that changes it
and a switch that reports its state.

```swift
// examples-style: a raw Dui program
import Dui

let eventClick = 1
let eventSelect = 2

duiLog("dui version: \(duiVersion())")

duiRun {
    let window = duiWindow(title: "Hello, Dui", width: 390, height: 260,
                           background: 0xFF0B0C10, decorations: 2,
                           onClosed: {})
    if window == 0 {
        return
    }

    let root = duiCreate(parent: window, className: "VBox")
    duiSet(handle: root, name: "padding", value: "24,24,24,24")
    duiSetInt(handle: root, name: "child_margin_y", value: 16)
    duiSet(handle: root, name: "width", value: "stretch")
    duiSet(handle: root, name: "height", value: "stretch")
    duiSetColor(handle: root, name: "bkcolor", argb: 0xFF0B0C10)

    let label = duiCreate(parent: root, className: "Label")
    duiSet(handle: label, name: "text", value: "taps: 0")
    duiSetColor(handle: label, name: "normal_text_color", argb: 0xFFF2F3F7)
    duiSetFont(handle: label, size: 24, bold: true)

    var taps = 0
    let button = duiCreate(parent: root, className: "Button")
    duiSet(handle: button, name: "text", value: "Tap me")
    duiSet(handle: button, name: "width", value: "160")
    duiSetInt(handle: button, name: "height", value: 36)
    duiSetColor(handle: button, name: "normal_color", argb: 0xFF2F6BFF)
    duiSetColor(handle: button, name: "hot_color", argb: 0xFF5B8CFF)
    duiSetColor(handle: button, name: "normal_text_color", argb: 0xFFFFFFFF)
    duiSetInt(handle: button, name: "border_round", value: 10)
    duiOn(handle: button, event: eventClick) {
        taps += 1
        duiSet(handle: label, name: "text", value: "taps: \(taps)")
    }

    let toggle = duiCreate(parent: root, className: "Switch")
    duiSet(handle: toggle, name: "text", value: "backup")
    duiSetBool(handle: toggle, name: "selected", value: true)
    duiOn(handle: toggle, event: eventSelect) {
        duiLog("backup is now \(duiGetChecked(handle: toggle))")
    }

    if !duiImagePath().isEmpty {
        duiAfter(ms: 200) {
            duiSnapshot(after: 60, path: duiImagePath())
        }
    }
}
```

What happens:

1. `import Dui` makes the functions available and makes the compiler compile the
   shim and link `libswimdui`.
2. `duiRun` starts dui (loading its theme resources), then runs the closure.
3. `duiWindow` creates a 390×260 decorated window.  `duiCreate` with the window
   handle makes the `VBox` the window's root; the `VBox` stretches and lays out
   its three children vertically with 16 points between them.
4. The button's `duiOn` closure runs on the UI thread whenever it is clicked (or
   `duiRaise`d), and updates the label's `text` attribute.
5. `duiImagePath()` is non-empty when `SWIMDUI_IMAGE` is set; the program then
   snapshots itself.  When `SWIMDUI_QUIT_MS` is set, the binding closes the
   window too, so the example can be run headless:

```sh
make native
SWIMDUI_IMAGE=build/example.png SWIMDUI_QUIT_MS=3000 \
  ./bin/Swim run /path/to/example.sw
# -> build/example.png
```

On Windows:

```powershell
scripts\build-native.ps1
$env:SWIMDUI_IMAGE = "build\example.png"
$env:SWIMDUI_QUIT_MS = "3000"
.\bin\Swim.cmd run path\to\example.sw
```

The same program without the two variables is an interactive window for as long
as the user keeps it open.

## Errors

The binding has no error *values* in the Swim surface.  It follows the same
design as dui's other bindings:

- Every C ABI function records its last error, and the Swim-side shim
  (`runtime/swimdui.c`) prints it as

  ```
  swimdui: <where>: <error>
  ```

  to stderr when the call failed.  `<where>` is the operation (`create`,
  `add child`, `set color`, `on`, …).  The call itself returns a neutral value:
  `0` for handles, `""` for strings, `false` for booleans, and does nothing for
  the setters.  A program can check for `0`/empty when it cares.
- Some states are fatal and explain themselves on stderr before the process
  exits: a missing/incompatible `libswimdui` ABI version (rebuild it with
  `scripts/build-native.sh`), dui's theme resources not loading (set
  `SWIMDUI_RESOURCE_DIR`), and `duiRun` returning without a window.
- Attribute names/values are dui's; a misspelled attribute is reported by dui
  (stderr, not fatal).  Unknown control classes and events are reported by the
  binding.

There is no `duiLastError()` function in Swim; the last-error string is only
visible through the C ABI (`swimdui_last_error()`), and its message already went
to stderr by the time a Swim call returns.

dui itself writes its frame/paint timing statistics to stderr when the
application shuts down (`PaintWindow, ...`, `FontMgr_Skia, ...`).  That output is
dui's diagnostics, not the program's: it is normal on exit and does not mean
anything failed.  Program output goes through `print`/`duiLog`.

## Limitations

- **One application, one window per process.**  No modal dialogs, menus, trays
  or sheets in the binding.
- **The event surface is four kinds** — click, select, text-changed,
  value-changed.  There is no keyboard-event or drag-and-drop API; a control can
  only be configured with attributes.
- **No item models.**  `ListBox`/`TreeView` items are ordinary child controls
  created with `duiCreate`; there is no virtual-list data source in the binding.
- **No image function.**  There is no `duiSetImage`; the way to show an image is
  dui's own image attributes (`bkimage`, `normal_image`, `hot_image`, …) passed
  through `duiSet` with dui's attribute syntax, with paths resolved through
  dui's resources.  The SwiftUI layer does not wrap this yet.
- **Fonts are size+bold only** (dui's theme family), and only for `Label`-derived
  controls.  richtext editing uses dui's editor defaults.
- **Subscriptions cannot be removed.**  The application lives until its window
  closes, which is the lifetime the binding assumes.
- **Snapshots need the CPU renderer.**  The binding selects dui's raster backend
  so the window pixels can be read back; that is what every platform supports
  without extra set-up, and it is what makes the documentation screenshots and
  the tests possible.
- **`duiGetX/Y/Width/Height` are not DPI-normalised** the way `duiClient*` is:
  read the client size in points and the control frames in dui's layout
  coordinates.
- **Raw attributes are your responsibility.**  This layer is dui's API, not a
  validated SwiftUI-like API; the view layer in
  [swiftui.md](swiftui.md) is the supported, checked surface for applications.

## Testing

- `tests/binding/NativeTest.sw` — a `.sw` program that drives the whole raw
  surface (window, classes, attributes, reads, events, tree edits, snapshot)
  and prints `ok:`/`FAIL:` lines; `tests/binding_test.sh` /
  `tests\binding_test.ps1` run it under
  `SWIMDUI_IMAGE`/`SWIMDUI_QUIT_MS` and check the output and the PNGs.
  `make test-binding` runs it (14 checks).  The same suite also runs the layer test
  (`tests/binding/SwimUITest.sw`) and the demo; `make test-all` runs it together
  with the language suite.  It needs a desktop session (or `xvfb-run` with the
  X11-built dui on Linux) and the native binding built.
- `tests/native/smoke.c` — the same idea at the C ABI level, with no Swim
  involved:

  ```sh
  cc -std=c11 -I native/include tests/native/smoke.c \
     -L build/native -lswimdui -Wl,-rpath,build/native -o build/smoke
  SWIMDUI_RESOURCE_DIR=build/native/resources SWIMDUI_QUIT_MS=2000 ./build/smoke
  ```

  On Windows with MSVC:

  ```bat
  cl /nologo /std:c11 /D_CRT_SECURE_NO_WARNINGS /I native\include tests\native\smoke.c ^
     /Fe:build\smoke.exe /link /LIBPATH:build\native swimdui.lib
  set SWIMDUI_RESOURCE_DIR=build\native\resources
  set SWIMDUI_QUIT_MS=2000
  build\smoke.exe
  ```

  It prints the ABI/version, builds a window, raises a button click, reads the
  label back and snapshots the window.  `scripts/build-native.sh` /
  `scripts\build-native.ps1` is a prerequisite (it builds the library).  On
  Windows the DLL must be next to `smoke.exe` or on `PATH`.
- The demo programs (`examples/ui/`) exercise the same surface through the
  SwiftUI-shaped layer; `make demo` / `scripts\run-demo.ps1` runs them and
  `scripts/run-demo.sh --program <file>` runs any one of them.
