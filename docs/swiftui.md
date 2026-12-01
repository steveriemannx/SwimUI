# The SwiftUI-shaped layer (`examples/ui/SwimUI.sw`)

`import SwimUI` (the module `examples/ui/SwimUI.sw`) gives a declarative,
SwiftUI-shaped API on top of the raw `Dui` module.  It is an ordinary Swim
module — the compiler knows nothing about it — and it works in three stages:
**build** a view tree, **style** it (inheritance and layout context), then
**mount** it as dui controls and **patch** those controls when state changes.

A program that imports `SwimUI` is a GUI program: it needs the native binding
built once (Windows, macOS, Linux or FreeBSD — see
[dui.md](dui.md#requirements-and-build) and
[platforms.md](platforms.md)); type-checking it needs none of that
(`make check` / `bin\Swim.cmd check`).

- [A first app](#a-first-app)
- [How it works](#how-it-works)
- [The API](#the-api)
- [State and re-rendering](#state-and-re-rendering)
- [Layout](#layout)
- [The mapping to dui](#the-mapping-to-dui)
- [Test helpers](#test-helpers)
- [Where it differs from SwiftUI](#where-it-differs-from-swiftui)
- [Gotchas](#gotchas)
- [Adding a view](#adding-a-view)

## A first app

```swift
import SwimUI

// The model: observable state, read by the views.
final class CounterModel {
    let count = State(0)
}

let counterModel = CounterModel()

// The content of the window: a plain function of the model.
func CounterView(_ model: CounterModel) -> View {
    VStack(spacing: 12) {
        Text("Count: \(model.count.value)").font(.title)
        HStack(spacing: 8) {
            Button("Add") { model.count.value = model.count.value + 1 }
                .buttonStyle(.borderedProminent)
            Button("Reset") { model.count.value = 0 }
        }
    }
    .padding(20)
}

@main
struct CounterApp {
    var body: Scene {
        WindowGroup("Counter", width: 390, height: 500,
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

`examples/ui/CounterApp.sw` is this program (with a tap-to-increment card);
`examples/ui/LibraryApp.sw` is the full demo.  Both are self-documenting: read
them next to this file.

## How it works

**Build.**  A view expression constructs `View` nodes.  A container pushes a
*builder* (a small array), runs its content closure, and every view constructed
inside appends itself to the innermost builder; the container then keeps the
collected children.  `Group` and `ForEach` splice their children into the
enclosing builder instead of adding a node of their own, so `ForEach` and
`if`/`else` inside a container produce the expected children without a result
builder in the language:

```swift
VStack {
    ForEach(model.rows) { row in
        if row.selected.value {
            Text("selected")
        } else {
            Text(row.text)
        }
    }
}
```

`emit(_:)` (called by every constructor) is what appends a node; modifiers are
plain methods that set fields on the node and return the same node, so
`Text("a").font(.title).bold()` stays one node.

**Style.**  Before anything is mounted, `resolveStyles` walks the fresh tree and
resolves what is inherited and what the layout context means:

- the colour and size/bold of a view: a child inherits its parent's
  `.foregroundColor()` and `.font()` unless it sets its own;
- the meaning of `.expand()` and `.layoutGrow()`: in a `VStack` (and a vertical
  `List`/`ScrollView`) `.expand()` fills the width, in an `HStack` it fills the
  height, in a `ZStack` and at the root it fills both;
- the alignment a parent gives each child (dui aligns each *child*, see
  [Layout](#layout)).

Doing this once up front keeps `mount`/`applyView` small: they are a flat
sequence of dui attribute writes.

**Mount.**  One view is one dui control — the layer adds no wrapper border.
`Text` → `Label`, `Button` → `Button`, `TextField` → `RichEdit`, `Toggle` →
a row with a `Switch`, `Slider` → `Slider`, `ProgressView` → `Progress`,
`VStack` → `VBox`, `HStack` → `HBox`, `ZStack` → `Box`, `List`/`ScrollView` →
`ScrollBox` around an inner `VBox`/`HBox`, `Spacer`/`Divider` → `Control`,
shapes → `Shape` (the binding's own shape control).  Padding, background,
corner radius and border are attributes of that one control.

**Patch.**  `State.value` writes schedule one re-render (coalesced through
`duiAfter(ms: 1)`).  The body is built again and walked against the mounted tree
in lockstep: the same kind at the same position keeps its controls and only its
properties are written again (identity, focus and caret survive), a different
kind replaces that subtree (`duiRemoveChild` — dui destroys the old subtree —
then `duiInsertChild` at the same index).  That is also why the tests can read
the text back out of the mounted controls and why a text field keeps the caret
while the rest of the screen changes.

## The API

### Types

| Type | Use |
| --- | --- |
| `View` | a view node; every constructor returns one, every modifier returns it |
| `State<T>` | observable state: `let count = State(0)`, read/write `count.value` |
| `Color` | `Color(0xRRGGBB)` / `Color(0xAARRGGBB)`; static colours: `.clear`, `.white`, `.black`, `.red`, `.orange`, `.green`, and the theme-aware `.primary`, `.secondary`, `.accent`, `.background`, `.surface`, `.surface2` (light values by default, dark after `setThemeVariant("dark")`) |
| `Font` | `.largeTitle`, `.title`, `.title2`, `.title3`, `.headline`, `.body`, `.callout`, `.subheadline`, `.footnote`, `.caption`, `.caption2` (sizes 34…11, the top five bold) |
| `HorizontalAlignment` | `.leading`, `.center`, `.trailing` (VStack) |
| `VerticalAlignment` | `.top`, `.center`, `.bottom` (HStack) |
| `Alignment` | `.center`, `.topLeading`, `.top`, `.topTrailing`, `.leading`, `.trailing`, `.bottomLeading`, `.bottom`, `.bottomTrailing` (ZStack) |
| `TextAlignment` | `.leading`, `.center`, `.trailing` |
| `Axis` | `.vertical`, `.horizontal` |
| `ButtonStyle` | `.plain`, `.bordered`, `.borderedProminent` |
| `Edge` | `.top`, `.bottom`, `.leading`, `.trailing`, `.horizontal`, `.vertical`, `.all` |
| `Scene` | the window description; `WindowGroup(...)` returns one |

### Views

| Constructor | What it is |
| --- | --- |
| `Text(_ content: String)` | a line (or, with `\n`, several lines) of text |
| `Button(_ title: String, _ action: () -> Void)` | a themed button |
| `TextField(_ placeholder: String, text: State<String>)` | an editable field bound to state |
| `Toggle(_ title: String, isOn: State<Bool>)` | a switch with a title |
| `Slider(value: State<Double>, minimum: Double = 0.0, maximum: Double = 1.0)` | a slider bound to state |
| `ProgressView(value: Double = -1.0, total: Double = 100.0)` | a progress bar; a negative `value` asks for the indeterminate bar, which dui has no mode for (see the limitations table) |
| `VStack(alignment: HorizontalAlignment = .center, spacing: Int = 8) { }` | a vertical stack |
| `HStack(alignment: VerticalAlignment = .center, spacing: Int = 8) { }` | a horizontal stack |
| `ZStack(alignment: Alignment = .center) { }` | views on top of each other (dui float layout) |
| `List { }` | a scrollable column of rows, no row chrome |
| `ScrollView(_ axis: Axis = .vertical) { }` | a scrollable area |
| `Spacer(minLength: Int = 0)` | flexible space in a stack |
| `Divider()` | a one-point separator (orientation comes from the parent) |
| `RoundedRectangle(cornerRadius: Int = 8)`, `Rectangle()`, `Circle()` | shapes; give them a frame and a fill |
| `Group { }`, `ForEach(items) { item in }` | children without a view of their own |

### Modifiers

| Modifier | Effect |
| --- | --- |
| `.padding(_ value: Int = 16)` / `.padding(_ horizontal: Int, _ vertical: Int)` / `.padding(_ edge: Edge, _ value: Int)` | space around the content |
| `.background(_ color: Color)` | a fill behind the content |
| `.foregroundColor(_ color: Color)` | the colour of the text (and, on a shape, its fill); inherited by the children of a container |
| `.fill(_ color: Color)` | the fill of a shape |
| `.cornerRadius(_ radius: Int)` | rounded corners of the background |
| `.border(_ color: Color, width: Int = 1)` | a border |
| `.frame(width:height:minWidth:minHeight:maxWidth:maxHeight:)` | the size of the view; `-1` leaves a dimension to the layout |
| `.font(_ font: Font)` / `.font(size: Int)` | the text style or a size in points |
| `.bold()` | a bold weight |
| `.opacity(_ value: Double)` | opacity, 0…1 |
| `.hidden()` | hide the view; it takes no room in the layout |
| `.disabled(_ flag: Bool = true)` | disable the view's control (button, field, switch, slider) |
| `.clipped()` | recorded but has no effect: dui has no clip attribute on a plain control |
| `.lineLimit(_ count: Int)` | `1` forces a single truncated line; any other value enables wrapping (dui cannot cap a wrapping label at exactly *n* lines) |
| `.multilineTextAlignment(_ alignment: TextAlignment)` | the alignment of the lines of a wrapping label |
| `.onTapGesture(_ action: () -> Void)` | run `action` when the view is tapped — **the view must map to a container** (`VStack`/`HStack`/`ZStack`); see the limitations table |
| `.buttonStyle(_ style: ButtonStyle)` | the look of a button |
| `.layoutGrow(_ factor: Double)` | the dui stretch percentage of the view in the main axis of its stack (`1.0` = fill what is left) |
| `.expand()` | fill the room the container gives the view on its cross axis (the stand-in for `.frame(maxWidth: .infinity)`) |

### Application and helpers

| Function | Use |
| --- | --- |
| `WindowGroup(_ title: String = "", width: Int = 390, height: Int = 844, background: Color = …, borderless: Bool = true, _ content: () -> Void) -> Scene` | the window; borderless by default (a phone-like canvas at exactly width × height) |
| `launch(_ scene: Scene)` | start the application (blocks until the window closes) |
| `runApp(_ title:width:height:_ content:)` | a shortcut for small programs |
| `setThemeVariant(_ name: String)` | `"light"` (the palette of the examples), `"dark"` or `"system"`; call before `launch`.  dui's own theme assets are light themed, so this only changes the colours the layer paints itself |
| `clientWidth()`, `clientHeight()` | the client area of the window, in points |
| `snapshot(after:path:)` | a PNG of the window, `milliseconds` from now |
| `after(_ milliseconds: Int, _ action: () -> Void)` | run once, later, on the UI thread |
| `quitApp()` | end the application |
| `printLog(_ message: String)` | a line on the console |
| `swimUIVersion()` | the Dui binding's version string |
| `renderNow()` | build the body again and patch (called by `State` writes) |
| `imagePath()`, `autoQuitMs()` | `SWIMDUI_IMAGE` / `SWIMDUI_QUIT_MS`; `launch` snapshots when `imagePath()` is not empty and the binding closes the window after `autoQuitMs()` |

## State and re-rendering

State lives in `State<T>` objects.  A write to `value` calls `invalidate()`,
which schedules one re-render — coalesced: many writes in one callback cause one
pass.  The app's content closure is built again and the mounted tree is patched,
so the controls keep their identity:

```swift
final class LibraryModel {
    let albums = State(12)
    let upload = State(68.0)
}

Button("+") { model.albums.value = model.albums.value + 1 }
Text("\(model.albums.value) albums")               // updates by itself
```

Writes made while a render is running are collected and applied in one more
pass, so assigning state from a view body never re-enters the render.  Writes
before the window exists are ignored (nothing is mounted yet).

## Layout

Layout is dui's, and it is deliberately simple:

- A **stack** sets only its spacing (`child_margin_y` on a `VBox`,
  `child_margin_x` on an `HBox`) and each **child's own** `halign`/`valign` is
  what the stack uses to place it: `VStack(alignment: .leading)` sets `halign =
  "left"` on every child, `HStack(alignment: .top)` sets `valign = "top"`, and a
  `ZStack` sets both on each child from its `Alignment`.
- `.expand()` fills the *cross* axis of the parent: full width in a `VStack`,
  full height in an `HStack`, both in a `ZStack` and at the root.
- `.layoutGrow(f)` fills the *main* axis: `Spacer()` is `layoutGrow(1.0)` and a
  `Spacer` in a `VStack` is `height="stretch"` (it takes the rest of the
  height), in an `HStack` `width="stretch"`.  Several grown children split what
  is left by their percentage.
- `.frame(width:)` / `.frame(height:)` fix a dimension; `.frame(minWidth:…)` /
  `.frame(maxWidth:…)` bound it.
- A wrapping `Text` (`lineLimit` > 1) gets the width of its container so dui
  can wrap it; dui wraps by character, not by word (see the limitations table).
  Plain `Text` keeps its intrinsic width.
- `List`/`ScrollView` fill the room they are given (a `ScrollBox` scrolls an
  inner `VBox`/`HBox`); give them `.layoutGrow(1.0)` in a `VStack` to take the
  remaining height, as the demo does.
- A shape needs an explicit `frame`; dui has no intrinsic size for it.

Known limitations of the mapping: there is no baseline alignment, no
`.frame(alignment:)`, no per-child cross-axis stretch other than `.expand()`, no
`.frame(maxWidth:.infinity)` (use `.expand()`), and no grid layout API.

## The mapping to dui

This is the backend story for anyone extending the layer.

| View | dui class | attributes the layer writes |
| --- | --- | --- |
| `Text` | `Label` | `text`, `text_align`, `multi_line`, `replace_newline`, `normal_text_color`, `bkcolor`, padding, `border_round`, `halign`/`valign`; `duiSetFont(size:bold:)` |
| `Button` | `Button` | `text`, `normal_text_color`, `normal_color`/`hot_color`/`pushed_color`, `border_round`, `border_size`, `border_color`, padding, `duiSetFont`; click = event 1 |
| `TextField` | `RichEdit` | `prompt_text`, `prompt_mode`, `prompt_color`, `single_line`, `normal_text_color`, `bkcolor`; text via `duiSet("text")`, read via `duiGetText`, change = event 3.  **No `duiSetFont`**: a RichEdit has no font-id support |
| `Toggle` | `HBox` + `Label` + `Control` + `Switch` | the row lays the title out and the `Switch` (class `switch`) carries `selected`; select = event 2, read via `duiGetChecked` |
| `Slider` | `Slider` (class `slider_horizontal_green`) | `min`, `max`, `value` (`duiSetDouble`); value change = event 4, read via `duiGetValue` |
| `ProgressView` | `Progress` (class `progress_horizontal_blue`) | `min`, `max`, `value` |
| `VStack`/`HStack`/`ZStack` | `TapVBox`/`TapHBox`/`TapBox` | `child_margin_x`/`child_margin_y`, padding, `bkcolor`, `border_round`; each child gets its own `halign`/`valign` |
| `List`/`ScrollView` | `ScrollBox` + inner `VBox`/`HBox` | `vscrollbar`/`hscrollbar`, spacing on the inner box |
| `Spacer` | `Control` | `width`/`height` `"stretch"`, `min_height` from `minLength` |
| `Divider` | `Control` | `width`/`height` `"stretch"` across the stack, `1` along it, `bkcolor` |
| `Rectangle`/`RoundedRectangle`/`Circle` | `Shape` | `duiSetShape(shape:fill:stroke:strokeWidth:cornerRadius:)` |

Other backend rules the layer follows:

- **Colours** are `0xAARRGGBB` ints (`duiSetColor`); a negative value — e.g.
  `Color.clear` — clears the attribute.  The layer puts explicit `bkcolor` and
  `normal_text_color` on everything it can, so the look does not depend on the
  platform theme.
- **Rounded corners** are set as `border_round = "r,r"`: dui parses that
  attribute as a size, and a single number leaves the vertical radius 0, which
  makes dui ignore it.
- **Padding** is dui's rect string `"left,top,right,bottom"`.
- **Stacks are not clickable** in dui: `.onTapGesture` works because the stack
  is created as a `TapVBox`/`TapHBox`/`TapBox` and the layer marks it
  `mouse_enabled` only while it has a tap action.  Non-interactive controls
  (`Label`, `Shape`, `Control`, `Progress`) are marked `mouse_enabled = false`
  so a click on a row's text reaches the row container.
- **Fonts** are registered on the fly by `duiSetFont(handle, size, bold)`, which
  is why the layer follows the SwiftUI type ramp; it is never called on a
  `RichEdit`.
- **The window root** must be a dui `Box`, so `launch` attaches one `VBox` to
  the window (stretch, no padding, scene background) and mounts the body's
  top-level view into it; the root view is forced to fill the client area.
- **The re-render pass** is `duiAfter(ms: 1)`; `State` writes during a pass are
  coalesced into one more pass.

## Test helpers

The layer can be driven by a machine without a pointer, which is how the demos
were verified during development:

| Function | Use |
| --- | --- |
| `renderedTexts() -> String` | the text of every label, field, button and toggle title in the mounted tree, separated by `\|` |
| `tapButton(_ title: String) -> Bool` | raise the click of the first button with that title, as a pointer would |
| `tapKind(_ kind: Int) -> Bool` | raise the tap of the first view of that kind (containers with `.onTapGesture`, for example) |
| `controlValue(_ kind: Int) -> Double` | the value of the first slider/progress of that kind |
| the `view*` kind constants | `viewText = 1`, `viewButton = 2`, `viewTextField = 3`, `viewToggle = 4`, `viewSlider = 5`, `viewProgress = 6`, `viewVStack = 7`, `viewHStack = 8`, `viewZStack = 9`, `viewSpacer = 10`, `viewDivider = 11`, `viewShape = 12`, `viewList = 13`, `viewScroll = 14` |

Plus the run-time environment variables `SWIMDUI_IMAGE` (where the program
snapshots itself) and `SWIMDUI_QUIT_MS` (when it closes), and the raw
`duiRaise`/`duiSet`/`duiGetChecked` functions from `Dui` for anything the helpers
do not cover.  These hooks are identical on every platform (`SWIM_PATH` is
`:`-separated on POSIX and `;`-separated on Windows); `scripts/run-demo.sh` and
`scripts\run-demo.ps1` set them for you.

Two things to know when asserting on a running window: `duiGetX/Y/Width/Height`
return **device pixels** (2× on a Retina/High-DPI display, so a 390 × 844 window
is 780 × 1688 pixels), and a control only has a laid-out frame after a paint —
the demos force one by passing `SWIMDUI_IMAGE`.

## Where it differs from SwiftUI

| SwiftUI | Here | Why |
| --- | --- | --- |
| `struct ContentView: View { var body: some View { … } }` | `func ContentView(_ model: Model) -> View { … }` | Swim protocols have no associated types, so a protocol-typed `body` cannot be expressed; usage inside a stack is the same |
| `@State`, `@Binding`, `@ObservedObject` | `State<T>` objects passed as parameters | no property wrappers in the language |
| `@main struct App: App { var body: some Scene }` | `@main struct App { var body: Scene { … }; static func main() { launch(App().body) } }` | `@main` calls a `static func main()`; the `App` protocol has no default implementation |
| `@ViewBuilder` result builders | the same trailing-closure syntax | the layer uses a builder stack behind the closure |
| `.frame(maxWidth: .infinity)` | `.expand()` | no infinity literal in the layer's API |
| `Slider(value: $x, in: 0...100)` | `Slider(value: model.x, minimum: 0.0, maximum: 100.0)` | `in` is a keyword of the language; `$` projections do not exist |
| `.onTapGesture` on any view | only on containers (`VStack`/`HStack`/`ZStack`, e.g. a chip or a row) | dui delivers a click to the mouse-enabled control under the pointer; a `Label` is not mouse-enabled, so the click goes to its container (that is why `Text("x").onTapGesture` is ignored — put it on the `HStack`/`VStack`) |
| `.disabled(_:)` inherited by children | disables the view's own control | dui's `enabled` does not propagate through a box |
| `Text` wraps on words | wraps on characters; use `\n` for hard line breaks | dui's `Label` has no word-wrap mode |
| `.lineLimit(3)` | caps nothing; only `1` (single line) vs "wrap" | dui's `Label` has a single-line switch, not a line cap |
| `.clipped()` | no-op | dui has no clip attribute on a plain control |
| `ProgressView()` (indeterminate) | renders an empty (0) bar | dui's `Progress` has no indeterminate mode |
| `.font(...)` on a `TextField` | ignored | a dui `RichEdit` has no font-id support |
| `.animation`, `.transition` | — | no animation API in the binding |
| `NavigationStack`, sheets, alerts, menus | — | one window, no navigation |
| `Grid`, `LazyVGrid`, `.overlay(alignment:)`, `Image` | — | not exposed by the layer (dui has more controls than the layer maps) |
| `Spacer()` anywhere | only in a stack (it is stretch on the parent's main axis) | dui stretch is a layout property, not a view |

## Gotchas

These come from the language and the compiler, not from the idea of the layer:

- **Enum cases are typed from context:** the compiler gives a shorthand case
  such as `.center` the expected type — an argument of a function or method
  call, a default value, or the left side of a comparison when it is a
  parameter, a local, a global or a field.  If a comparison has no such type
  (two untyped expressions), `.center` is ambiguous — four layer enums have a
  `.center` case — so `switch` on the value or qualify the case
  (`TextAlignment.center`) there.  The layer itself discriminates enum state
  with `switch` and never depends on an untyped case.
- **Do not call a closure stored in a property directly** (`node.action()`): the
  generated call becomes a method lookup and silently does nothing.  Bind it to
  a local first (`let action = node.action!; action()`); the layer does this
  everywhere.
- **Do not overload two methods with the same name where one has defaulted
  parameters.**  The runtime binds the first entry whose labels and argument
  types it can satisfy, so a defaulted parameter makes an overload claim more
  calls than intended.  The layer therefore declares one `frame`, one
  `ProgressView` and one three-way `padding` set.
- State writes from inside a view body are collected for the next pass; do not
  rely on them being visible in the same pass.
- Text fields write their state on every keystroke and the patch reuses the same
  `RichEdit`, so the caret and focus survive; a brand new field at a changed
  position loses the focus.
- A `Toggle` is a row (`Label` + `Switch`), not a lone `Switch`: dui draws a
  `Switch`'s `text` centred over the track, which looks broken, so the layer
  keeps the title in a label next to it.

## Adding a view

1. **Node kind** — add a `viewX` constant next to the others in
   `examples/ui/SwimUI.sw`.
2. **Constructor** — a function that creates `View(viewX)`, sets its fields and
   calls `emit` (that is what appends it to the enclosing container).
3. **Style pass** — if the view inherits or reacts to the parent (like stacks
   do), resolve that in `resolveStyles`; otherwise `applyView` is enough.
4. **Host** — map the kind in `hostClassOf` to a dui class name from
   `native/src/shim.cpp` (`create_control` lists them all), or build a composed
   host like `Toggle` does.
5. **Properties** — set them with the `duiSet*` functions in `applyView`, and
   subscribe to the view's events in `wireEvents`.
6. **Tests** — extend the driver that uses `renderedTexts`/`tapKind`/
   `controlValue` with the view and the state it shows.
