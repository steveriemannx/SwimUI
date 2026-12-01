// Dui.sw -- the raw `Dui` module of SwimUI: dui controls, attributes,
// events, timers and snapshots, bound to the C library `libswimdui`.
//
// A `.sw` file that writes `import Dui` gets the free functions below.
// They are declared here exactly like any other Swim function; the
// `@extern("c_symbol")` attribute says which C function implements one,
// and `Dui.link` (next to this file) says how the C side is compiled and
// linked.  The compiler therefore needs no table of dui functions: adding
// one is editing this file and its C shim.
//
// The ABI between the generated program and the shim is the runtime value
// ABI: every argument and the result is a `SwimValue`.  `runtime/swimdui.c`
// (declared in `runtime/swimdui_module.h`) converts those values to the flat
// C ABI of `native/include/swimdui.h`; keep the two in sync when a function
// changes.  The SwiftUI-shaped layer built on this module is `SwimUI.sw`.
//
// See docs/dui.md (the raw module) and docs/internals.md (how a module
// binds a C library).

// MARK: - the application

@extern("swimdui_sw_run")
func duiRun(_ build: () -> Void)

@extern("swimdui_sw_quit")
func duiQuit()

@extern("swimdui_sw_after")
func duiAfter(ms: Int, _ action: () -> Void)

@extern("swimdui_sw_log")
func duiLog(_ message: String)

@extern("swimdui_sw_version")
func duiVersion() -> String

// MARK: - tests and documentation

@extern("swimdui_sw_image_path")
func duiImagePath() -> String

@extern("swimdui_sw_auto_quit_ms")
func duiAutoQuitMs() -> Int

@extern("swimdui_sw_snapshot")
func duiSnapshot(after: Int, path: String)

// MARK: - the window

@extern("swimdui_sw_window")
func duiWindow(title: String, width: Int, height: Int, background: Int, decorations: Int, onClosed: () -> Void) -> Int

@extern("swimdui_sw_client_width")
func duiClientWidth() -> Int

@extern("swimdui_sw_client_height")
func duiClientHeight() -> Int

@extern("swimdui_sw_on_ready")
func duiOnReady(_ ready: () -> Void)

@extern("swimdui_sw_close")
func duiClose()

// MARK: - the tree

@extern("swimdui_sw_create")
func duiCreate(parent: Int, className: String) -> Int

@extern("swimdui_sw_add_child")
func duiAddChild(parent: Int, child: Int)

@extern("swimdui_sw_insert_child")
func duiInsertChild(parent: Int, index: Int, child: Int)

@extern("swimdui_sw_remove_child")
func duiRemoveChild(parent: Int, child: Int)

@extern("swimdui_sw_clear_children")
func duiClearChildren(parent: Int)

@extern("swimdui_sw_destroy")
func duiDestroy(handle: Int)

@extern("swimdui_sw_find")
func duiFind(root: Int, name: String) -> Int

// MARK: - attributes

@extern("swimdui_sw_set")
func duiSet(handle: Int, name: String, value: String)

@extern("swimdui_sw_set_int")
func duiSetInt(handle: Int, name: String, value: Int)

@extern("swimdui_sw_set_double")
func duiSetDouble(handle: Int, name: String, value: Double)

@extern("swimdui_sw_set_bool")
func duiSetBool(handle: Int, name: String, value: Bool)

@extern("swimdui_sw_set_color")
func duiSetColor(handle: Int, name: String, argb: Int)

@extern("swimdui_sw_set_font")
func duiSetFont(handle: Int, size: Int, bold: Bool)

@extern("swimdui_sw_set_shape")
func duiSetShape(handle: Int, shape: Int, fill: Int, stroke: Int, strokeWidth: Int, cornerRadius: Int)

// MARK: - reading values back

@extern("swimdui_sw_get_text")
func duiGetText(handle: Int) -> String

@extern("swimdui_sw_get_value")
func duiGetValue(handle: Int) -> Double

@extern("swimdui_sw_get_checked")
func duiGetChecked(handle: Int) -> Bool

@extern("swimdui_sw_get_visible")
func duiGetVisible(handle: Int) -> Bool

@extern("swimdui_sw_get_type")
func duiGetType(handle: Int) -> String

@extern("swimdui_sw_get_x")
func duiGetX(handle: Int) -> Int

@extern("swimdui_sw_get_y")
func duiGetY(handle: Int) -> Int

@extern("swimdui_sw_get_width")
func duiGetWidth(handle: Int) -> Int

@extern("swimdui_sw_get_height")
func duiGetHeight(handle: Int) -> Int

// MARK: - events

@extern("swimdui_sw_on")
func duiOn(handle: Int, event: Int, action: () -> Void)

@extern("swimdui_sw_raise")
func duiRaise(handle: Int, event: Int)
