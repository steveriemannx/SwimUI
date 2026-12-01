// NativeTest.sw -- drives the raw `import Dui` surface of the C backend: the
// window, the control kinds, the attribute setters and getters, events, timers
// and snapshots.  tests/binding_test.sh runs it and checks the printed lines.
//
//   SWIMDUI_IMAGE=build/test/native.png SWIMDUI_QUIT_MS=4000 \
//       ./bin/Swim run tests/binding/NativeTest.sw
//
// Environment: SWIMDUI_IMAGE is where the snapshots are written (`<path>` and
// `<path>.after.png`); SWIMDUI_QUIT_MS is the safety auto-quit.

import Dui

// The event and shape constants of the binding (native/include/swimdui.h).
let eventClick = 1
let eventSelect = 2
let eventTextChanged = 3
let eventValueChanged = 4

let shapeRect = 1
let shapeRoundedRect = 2
let shapeCircle = 3
let shapeLine = 4

// The result counters of the test.
var failures = 0
var buttonTaps = 0
var switchChanges = 0
var textChanges = 0
var valueChanges = 0
var boxTaps = 0
var insertedChild = 0

func pass(_ name: String, _ value: String) {
    duiLog("ok: \(name)=\(value)")
}

func check(_ name: String, _ got: String, _ want: String) {
    if got == want {
        pass(name, got)
    } else {
        failures += 1
        duiLog("FAIL: \(name): got '\(got)', want '\(want)'")
    }
}

func checkTrue(_ name: String, _ got: Bool) {
    if got {
        pass(name, "true")
    } else {
        failures += 1
        duiLog("FAIL: \(name): got false")
    }
}

func checkClose(_ name: String, _ got: Double, _ want: Double) {
    var difference = got - want
    if difference < 0.0 {
        difference = 0.0 - difference
    }
    if difference < 0.001 {
        pass(name, "\(got)")
    } else {
        failures += 1
        duiLog("FAIL: \(name): got \(got), want \(want)")
    }
}

func finish() {
    duiLog("summary: failures=\(failures) taps=\(buttonTaps) switches=\(switchChanges) texts=\(textChanges) values=\(valueChanges) boxes=\(boxTaps)")
    if failures > 0 {
        exit(1)
    }
    exit(0)
}

duiLog("version: \(duiVersion())")
duiLog("abi: \(duiVersion())")

duiRun {
    let window = duiWindow(title: "native test", width: 420, height: 560,
                           background: 0xFF0B0C10, decorations: 2,
                           onClosed: {})
    checkTrue("window", window != 0)
    checkTrue("client-width", duiClientWidth() > 0)
    checkTrue("client-height", duiClientHeight() > 0)

    let root = duiCreate(parent: window, className: "VBox")
    duiSetColor(handle: root, name: "bkcolor", argb: 0xFF0B0C10)
    duiSet(handle: root, name: "padding", value: "16,16,16,16")
    duiSetInt(handle: root, name: "child_margin_y", value: 8)
    duiSet(handle: root, name: "width", value: "stretch")
    duiSet(handle: root, name: "height", value: "stretch")

    // -- a label: text, font, colour, and reading it back -------------------
    let label = duiCreate(parent: root, className: "Label")
    duiSet(handle: label, name: "text", value: "taps: 0")
    duiSetBool(handle: label, name: "mouse_enabled", value: false)
    duiSetColor(handle: label, name: "normal_text_color", argb: 0xFFF2F3F7)
    duiSetFont(handle: label, size: 18, bold: true)
    check("label-text", duiGetText(handle: label), "taps: 0")
    check("label-type", duiGetType(handle: label), "Label")
    checkTrue("label-visible", duiGetVisible(handle: label))

    // -- a button: the click callback the program installs ------------------
    let button = duiCreate(parent: root, className: "Button")
    duiSet(handle: button, name: "text", value: "Tap me")
    duiSet(handle: button, name: "width", value: "140")
    duiSetInt(handle: button, name: "height", value: 32)
    duiSetColor(handle: button, name: "normal_color", argb: 0xFF2F6BFF)
    duiSetColor(handle: button, name: "hot_color", argb: 0xFF5B8CFF)
    duiSetColor(handle: button, name: "normal_text_color", argb: 0xFFFFFFFF)
    duiOn(handle: button, event: eventClick) {
        buttonTaps += 1
        duiSet(handle: label, name: "text", value: "taps: \(buttonTaps)")
    }
    duiRaise(handle: button, event: eventClick)
    check("after-tap", duiGetText(handle: label), "taps: 1")
    check("button-text", duiGetText(handle: button), "Tap me")

    // -- disabled and hidden read back --------------------------------------
    duiSetBool(handle: button, name: "enabled", value: false)
    duiSetBool(handle: button, name: "visible", value: false)
    checkTrue("button-hidden", duiGetVisible(handle: button) == false)
    duiSetBool(handle: button, name: "visible", value: true)
    duiSetBool(handle: button, name: "enabled", value: true)

    // -- a text field -------------------------------------------------------
    let field = duiCreate(parent: root, className: "RichEdit")
    duiSetBool(handle: field, name: "single_line", value: true)
    duiSet(handle: field, name: "prompt_text", value: "name")
    duiSet(handle: field, name: "text", value: "hello")
    duiSetInt(handle: field, name: "height", value: 30)
    duiSetColor(handle: field, name: "normal_text_color", argb: 0xFFF2F3F7)
    check("field-text", duiGetText(handle: field), "hello")
    duiOn(handle: field, event: eventTextChanged) {
        textChanges += 1
    }
    duiRaise(handle: field, event: eventTextChanged)
    check("field-changed", "\(textChanges)", "1")

    // -- a switch -----------------------------------------------------------
    let toggle = duiCreate(parent: root, className: "Switch")
    duiSet(handle: toggle, name: "text", value: "backup")
    duiSetBool(handle: toggle, name: "selected", value: true)
    duiSetBool(handle: toggle, name: "mouse_enabled", value: true)
    checkTrue("switch-on", duiGetChecked(handle: toggle))
    duiOn(handle: toggle, event: eventSelect) {
        switchChanges += 1
    }
    duiRaise(handle: toggle, event: eventSelect)
    checkTrue("switch-off", duiGetChecked(handle: toggle) == false)
    check("switch-changed", "\(switchChanges)", "1")

    // -- a slider -----------------------------------------------------------
    let slider = duiCreate(parent: root, className: "Slider")
    duiSetInt(handle: slider, name: "min", value: 0)
    duiSetInt(handle: slider, name: "max", value: 100)
    duiSetDouble(handle: slider, name: "value", value: 42.5)
    duiSetInt(handle: slider, name: "height", value: 24)
    checkClose("slider-value", duiGetValue(handle: slider), 42.5)
    duiOn(handle: slider, event: eventValueChanged) {
        valueChanges += 1
    }
    duiSetDouble(handle: slider, name: "value", value: 70.0)
    duiRaise(handle: slider, event: eventValueChanged)
    checkClose("slider-changed", duiGetValue(handle: slider), 70.0)
    // The attribute write fired one change and the explicit raise another.
    check("slider-events", "\(valueChanges)", "2")

    // -- a progress bar -----------------------------------------------------
    let progress = duiCreate(parent: root, className: "Progress")
    duiSetInt(handle: progress, name: "min", value: 0)
    duiSetInt(handle: progress, name: "max", value: 100)
    duiSetDouble(handle: progress, name: "value", value: 30.0)
    duiSetInt(handle: progress, name: "height", value: 8)
    checkClose("progress-value", duiGetValue(handle: progress), 30.0)

    // -- a scroll box with rows built from a VBox ---------------------------
    let scroll = duiCreate(parent: root, className: "ScrollBox")
    duiSet(handle: scroll, name: "width", value: "stretch")
    duiSet(handle: scroll, name: "height", value: "320")
    let rows = duiCreate(parent: scroll, className: "VBox")
    duiSet(handle: rows, name: "width", value: "stretch")
    duiSetInt(handle: rows, name: "child_margin_y", value: 4)
    var rowIndex = 0
    while rowIndex < 6 {
        let row = duiCreate(parent: rows, className: "Label")
        duiSet(handle: row, name: "text", value: "row \(rowIndex)")
        duiSetInt(handle: row, name: "height", value: 24)
        rowIndex += 1
    }
    check("row-type", duiGetType(handle: rows), "VBox")

    // -- shapes -------------------------------------------------------------
    let circle = duiCreate(parent: root, className: "Shape")
    duiSetShape(handle: circle, shape: shapeCircle, fill: 0xFF34C759,
                stroke: 0, strokeWidth: 0, cornerRadius: 0)
    duiSetInt(handle: circle, name: "width", value: 40)
    duiSetInt(handle: circle, name: "height", value: 40)
    check("shape-type", duiGetType(handle: circle), "Shape")

    // -- a tappable container ----------------------------------------------
    let row = duiCreate(parent: root, className: "TapVBox")
    duiSet(handle: row, name: "name", value: "tappable")
    duiSetInt(handle: row, name: "height", value: 36)
    duiOn(handle: row, event: eventClick) {
        boxTaps += 1
    }
    let found = duiFind(root: window, name: "tappable")
    checkTrue("find", found != 0)
    duiRaise(handle: found, event: eventClick)
    check("box-taps", "\(boxTaps)", "1")

    // -- the tree: insert and remove ---------------------------------------
    let rowBox = duiCreate(parent: root, className: "HBox")
    duiSetInt(handle: rowBox, name: "height", value: 24)
    let first = duiCreate(parent: rowBox, className: "Label")
    duiSet(handle: first, name: "text", value: "first")
    let second = duiCreate(parent: rowBox, className: "Label")
    duiSet(handle: second, name: "text", value: "second")
    duiInsertChild(parent: rowBox, index: 0, child: second)
    duiRemoveChild(parent: rowBox, child: second)
    check("insert-remove", duiGetText(handle: first), "first")

    // -- the snapshot pair: the second one must differ ---------------------
    let image = duiImagePath()
    if !image.isEmpty {
        duiAfter(ms: 200) {
            duiSnapshot(after: 60, path: image)
        }
        duiAfter(ms: 500) {
            duiSet(handle: label, name: "text", value: "changed for the snapshot")
            duiSetColor(handle: root, name: "bkcolor", argb: 0xFF101824)
            duiSnapshot(after: 60, path: image + ".after.png")
        }
    }
    duiAfter(ms: 900) {
        finish()
    }
}

// If the application returned without finish() running, the run itself failed.
duiLog("FAIL: duiRun returned before finish()")
exit(1)
