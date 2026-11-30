# examples/ui/ — the SwiftUI-shaped layer over the `Dui` binding

| File | What it is |
| --- | --- |
| [`SwimUI.sw`](SwimUI.sw) | the declarative layer (the module the examples import): `View`, `State`, the containers, the controls, the modifiers, `Scene`/`WindowGroup`/`launch`, and the build → style → mount/patch pipeline |
| [`CounterApp.sw`](CounterApp.sw) | the smallest layer app: a counter with a tap-to-increment card and `-` / `+` / `Reset` buttons |
| [`LibraryApp.sw`](LibraryApp.sw) | the demo: a phone-sized (390 × 844) photo library, fully interactive |
| [`shots/demo.png`](shots/demo.png) | the demo's snapshot, written by the layer's snapshot hook (see [Running](#running)) |

A program imports the layer as a Swim module:

```swift
import SwimUI
```

`SwimUI.sw` itself imports `Dui`, so the merged program also has the flat module
available. The layer sits next to the programs that import it, so the apps need
no `SWIM_PATH` of their own; programs elsewhere (the tests) find it through
`SWIM_PATH=examples/ui` (`scripts/run-demo.sh` exports it).

## Shape of an application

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

- **State** lives in a model object as `State<T>` values; writing
  `model.count.value = …` re-renders the window and patches the mounted dui
  controls (identity, focus and caret survive).
- **Views** are functions returning `View` (`func CounterView(_:) -> View`),
  composed with the SwiftUI syntax: containers with trailing closures,
  `.modifiers`, `ForEach`, `if`/`else`.
- **The application** is a `@main struct` with `var body: Scene` and a
  `static func main()` that calls `launch(...)` — Swim's `@main` requires the
  static entry point, and the scene is passed to `launch`.

The full reference is [docs/swiftui.md](../../docs/swiftui.md); the flat module
under it is [docs/dui.md](../../docs/dui.md).

## Running

```console
$ ../../scripts/run-demo.sh                               # build and run the demo
$ ../../scripts/run-demo.sh --program examples/ui/CounterApp.sw
$ ../../scripts/run-demo.sh --smoke                       # one frame, then quit
$ ../../scripts/run-demo.sh --snapshot shots/demo.png     # write a PNG, then quit
```

The programs read `SWIMDUI_IMAGE` (snapshot path) and `SWIMDUI_QUIT_MS` (close
after that many milliseconds) at run time; `run-demo.sh --smoke/--snapshot` sets
both. `shots/demo.png` was produced from `LibraryApp.sw` with:

```console
$ SWIM_PATH=$PWD/examples/ui \
  SWIMDUI_RESOURCE_DIR=$PWD/build/native/resources \
  SWIMDUI_IMAGE=examples/ui/shots/demo.png SWIMDUI_QUIT_MS=3000 \
  ./bin/Swim run examples/ui/LibraryApp.sw
```

The window is a borderless 390 × 844 point phone canvas; the snapshot is
780 × 1688 pixels because dui renders at the 2× display scale of a Retina Mac.
The committed file is that image losslessly recompressed (Pillow,
`optimize=True`, identical pixels) so it stays around 120 KB instead of the
~5 MB an RGBA PNG of this size takes.

The app is interactive: the segmented row swaps the hero file, the slider moves
the upload percent, the switch toggles the auto-backup mode, tapping a photo row
selects it, `+` changes the album count, the bottom tabs switch and a toast
reports what happened.
