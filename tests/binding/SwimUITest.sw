// SwimUITest.sw -- drives the SwiftUI-shaped `import SwimUI` layer end to end:
// state changes, the re-render/patch pass, a button click raised as a pointer
// would, the text of the mounted dui controls and two snapshots that must
// differ.  tests/binding_test.py runs it and checks the printed lines.
//
//   SWIMDUI_IMAGE=build/test/layer.png SWIMDUI_QUIT_MS=6000 \
//       SWIM_PATH=examples/ui ./bin/Swim run tests/binding/SwimUITest.sw
//
// Environment: SWIMDUI_IMAGE is the base of `<path>` and `<path>.after.png`;
// SWIMDUI_QUIT_MS is the safety auto-quit.

import SwimUI

final class TestRow {
    let title: String
    let selected = State(false)

    init(_ title: String) {
        self.title = title
    }
}

final class TestModel {
    let count = State(0)
    let toggle = State(false)
    let slider = State(25.0)
    let text = State("")
    let rows = [TestRow("row one"), TestRow("row two")]
}

let testModel = TestModel()
var testScheduled = false
var failures = 0
var taps = 0

func pass(_ name: String, _ value: String) {
    printLog("ok: \(name)=\(value)")
}

func fail(_ name: String, _ value: String) {
    failures += 1
    printLog("FAIL: \(name): \(value)")
}

func checkTrue(_ name: String, _ got: Bool) {
    if got {
        pass(name, "true")
    } else {
        fail(name, "false")
    }
}

func checkText(_ name: String, _ haystack: String, _ needle: String) {
    if haystack.contains(needle) {
        pass(name, needle)
    } else {
        fail(name, "text is '\(haystack)', wanted '\(needle)'")
    }
}

func checkClose(_ name: String, _ got: Double, _ want: Double) {
    var difference = got - want
    if difference < 0.0 {
        difference = 0.0 - difference
    }
    if difference < 0.01 {
        pass(name, "\(got)")
    } else {
        fail(name, "got \(got), want \(want)")
    }
}

func selectedRows() -> Int {
    var selected = 0
    for row in testModel.rows {
        if row.selected.value {
            selected += 1
        }
    }
    return selected
}

func scheduleTests() {
    let image = imagePath()
    after(250) {
        if !image.isEmpty {
            snapshot(after: 0, path: image + ".before.png")
        }
    }
    // The writes a program makes in its callbacks; all of them are coalesced
    // into one re-render pass.
    after(400) {
        testModel.count.value = 5
        testModel.toggle.value = true
        testModel.slider.value = 80.0
        testModel.text.value = "typed"
        testModel.rows[0].selected.value = true
    }
    after(650) {
        let tapped = tapButton("Add")
        if tapped {
            taps += 1
        }
        checkTrue("tap-add", tapped)
    }
    after(900) {
        let texts = renderedTexts()
        checkText("count-patched", texts, "count=6")
        checkText("toggle-text", texts, "toggle=true")
        checkText("slider-text", texts, "slider=80")
        checkText("field-text", texts, "text=typed")
        checkText("rows-text", texts, "rows=1")
        checkClose("slider-value", controlValue(viewSlider), 80.0)
        if !image.isEmpty {
            snapshot(after: 150, path: image + ".after.png")
        }
    }
    after(1200) {
        quitApp()
    }
}

func TestView() -> View {
    if !testScheduled {
        testScheduled = true
        scheduleTests()
    }
    let model = testModel
    return VStack(alignment: .leading, spacing: 10) {
        Text("count=\(model.count.value)").font(.headline)
        Text("toggle=\(model.toggle.value)").font(.caption)
        Text("slider=\(Int(model.slider.value))").font(.caption)
        Text("text=\(model.text.value)").font(.caption)
        HStack(spacing: 8) {
            Button("Add") {
                model.count.value = model.count.value + 1
            }
            .buttonStyle(.borderedProminent)
            Button("Flip") {
                model.toggle.value = !model.toggle.value
            }
            .buttonStyle(.bordered)
        }
        Slider(value: model.slider, minimum: 0.0, maximum: 100.0)
            .frame(height: 20)
        Toggle("Switch", isOn: model.toggle)
        TextField("Type here", text: model.text)
            .frame(height: 30)
        ForEach(model.rows) { row in
            Button(row.title) {
                row.selected.value = !row.selected.value
            }
            .buttonStyle(.plain)
            .padding(8)
            .background(Color.surface)
            .cornerRadius(8)
        }
        Text("rows=\(selectedRows())").font(.caption)
        Spacer()
    }
    .padding(16)
    .expand()
    .background(Color.background)
}

@main
struct SwimUITestApp {
    var body: Scene {
        WindowGroup("SwimUI test", width: 340, height: 620,
                    background: Color.background) {
            TestView()
        }
    }

    static func main() {
        setThemeVariant("light")
        launch(SwimUITestApp().body)
        printLog("summary: failures=\(failures) taps=\(taps)")
        if failures > 0 {
            exit(1)
        }
        exit(0)
    }
}
