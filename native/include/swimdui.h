/*
 * swimdui.h -- the flat C ABI of the native `Dui` module of SwimUI.
 *
 * SwimUI is a Swift-syntax language (Swim) with a SwiftUI-shaped view layer on
 * top of [dui], the cross-platform C++ UI library rendered with Skia.  A `.sw`
 * program never sees C++: the compiler emits calls of `swimdui_*` functions
 * declared here (through the small `runtime/swimdui.h` shim), and this library
 * -- built from `native/src` -- owns the dui application, the window and the
 * control tree.
 *
 * The ABI follows the bindings that dui already has (pydui, DuiSharp,
 * ruby_dui):
 *
 *   - every live object is an opaque `int64_t` handle; 0 is "none";
 *   - controls are built by dui's class name ("VBox", "Label", "Button", …)
 *     and configured with dui's own XML attribute names through
 *     `swimdui_set_str` and its typed shorthands, so dui's documentation and
 *     examples carry over;
 *   - callbacks never cross the boundary as C++ objects: the caller passes a
 *     plain function pointer plus an opaque `user` value, and the shim keeps
 *     the subscription;
 *   - a failure does not abort the process; the call reports it through
 *     `swimdui_last_error` and the program decides what to do.
 *
 * Every call must be made on the thread that called `swimdui_run` (the UI
 * thread).  The one exception is `swimdui_after`, which may be called from a
 * callback only -- as all calls here are.
 */
#ifndef SWIMDUI_H
#define SWIMDUI_H

#include <stdint.h>

#if defined(_WIN32) && defined(SWIMDUI_BUILD)
#define SWIMDUI_API __declspec(dllexport)
#elif defined(_WIN32)
#define SWIMDUI_API __declspec(dllimport)
#else
#define SWIMDUI_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* The ABI version; the Swim-side shim refuses a library that disagrees. */
#define SWIMDUI_ABI_VERSION 1

/* Window decorations (`swimdui_window`). */
enum
{
    SWIMDUI_DECORATIONS_NONE = 0,
    SWIMDUI_DECORATIONS_FULL = 2
};

/* The events a program can subscribe to (`swimdui_on`, `swimdui_raise`). */
enum
{
    SWIMDUI_EVENT_CLICK = 1,
    SWIMDUI_EVENT_SELECT = 2,
    SWIMDUI_EVENT_TEXT_CHANGED = 3,
    SWIMDUI_EVENT_VALUE_CHANGED = 4
};

/* The shapes of the built-in `Shape` control. */
enum
{
    SWIMDUI_SHAPE_RECT = 1,
    SWIMDUI_SHAPE_ROUNDED_RECT = 2,
    SWIMDUI_SHAPE_CIRCLE = 3,
    SWIMDUI_SHAPE_LINE = 4
};

/* A callback receives the `user` value it was registered with. */
typedef void (*swimdui_cb)(int64_t user);

/* -- versions and errors ------------------------------------------------- */

/* The ABI version of the loaded library. */
SWIMDUI_API int32_t swimdui_abi_version(void);

/* The version of the binding: "SwimUI Dui binding 1.0 (dui + Skia)". */
SWIMDUI_API const char *swimdui_version(void);

/* What the last call failed with; "" after a successful call.  The pointer is
 * owned by the library and valid until the next call on this thread. */
SWIMDUI_API const char *swimdui_last_error(void);

/* -- the application ----------------------------------------------------- */

/* Starts the application and blocks until the window is closed.  `ready` runs
 * once the framework is initialized, on the UI thread; the program builds the
 * window and the control tree there. */
SWIMDUI_API void swimdui_run(swimdui_cb ready, int64_t user);

/* Ends the application: the window closes and swimdui_run returns. */
SWIMDUI_API void swimdui_quit(void);

/* Runs `cb(user)` once, `delay_ms` from now, on the UI thread. */
SWIMDUI_API void swimdui_after(int64_t delay_ms, swimdui_cb cb, int64_t user);

/* Writes a line to stderr. */
SWIMDUI_API void swimdui_log(const char *message);

/* -- tests and documentation --------------------------------------------- */

/* The path in SWIMDUI_IMAGE (or SWIMUI_IMAGE), or "". */
SWIMDUI_API const char *swimdui_image_path(void);

/* The time in SWIMDUI_QUIT_MS (or SWIMUI_QUIT_MS), or 0. */
SWIMDUI_API int64_t swimdui_auto_quit_ms(void);

/* Writes a PNG of the window to `path` after `delay_ms` (as the layout and the
 * styles settle). */
SWIMDUI_API void swimdui_snapshot(int64_t delay_ms, const char *path);

/* -- the window ---------------------------------------------------------- */

/* Creates the main window (only inside `ready`).  `background` is 0xAARRGGBB
 * and paints the client area; `decorations` is SWIMDUI_DECORATIONS_*. */
SWIMDUI_API int64_t swimdui_window(const char *title, int32_t width,
                                   int32_t height, uint32_t background,
                                   int32_t decorations,
                                   swimdui_cb on_closed, int64_t user);

/* The client area of the main window: what the layout has to fit in. */
SWIMDUI_API int32_t swimdui_client_width(void);
SWIMDUI_API int32_t swimdui_client_height(void);

/* Registers the callback that runs once the window is shown, before the first
 * frame is drawn; the program renders its first tree there. */
SWIMDUI_API void swimdui_on_ready(swimdui_cb action, int64_t user);

/* Closes the main window (and so ends swimdui_run). */
SWIMDUI_API void swimdui_close(void);

/* -- the control tree ---------------------------------------------------- */

/* Creates a control of the dui class `class_name` ("VBox", "Label", "Button",
 * …) and adds it to `parent`: the window handle for the root container, or a
 * container handle.  Also accepts "Shape", the control of this binding. */
SWIMDUI_API int64_t swimdui_create(int64_t parent, const char *class_name);

/* Adds `child` to `parent` (a container, or the window for a new root). */
SWIMDUI_API void swimdui_add_child(int64_t parent, int64_t child);

/* Inserts `child` into `parent` at `index`. */
SWIMDUI_API void swimdui_insert_child(int64_t parent, int32_t index,
                                      int64_t child);

/* Removes `child` from `parent`, destroying it (and its subtree). */
SWIMDUI_API void swimdui_remove_child(int64_t parent, int64_t child);

/* Removes every child of `parent`, destroying them. */
SWIMDUI_API void swimdui_clear_children(int64_t parent);

/* Destroys a control (and its subtree).  Detaching it from its parent first
 * when it has one. */
SWIMDUI_API void swimdui_destroy(int64_t handle);

/* Finds the first control named `name` below `root` (a control or the
 * window).  The name is dui's "name" attribute. */
SWIMDUI_API int64_t swimdui_find(int64_t root, const char *name);

/* -- attributes ---------------------------------------------------------- */

/* Sets a dui attribute (the XML name and value: "width", "stretch",
 * "bkcolor", "text", …).  An unknown attribute is reported, not fatal. */
SWIMDUI_API void swimdui_set_str(int64_t handle, const char *name,
                                 const char *value);

/* Typed shorthands for the same attribute surface: they format the value the
 * way dui parses it and call swimdui_set_str. */
SWIMDUI_API void swimdui_set_int(int64_t handle, const char *name,
                                 int64_t value);
SWIMDUI_API void swimdui_set_double(int64_t handle, const char *name,
                                    double value);
SWIMDUI_API void swimdui_set_bool(int64_t handle, const char *name,
                                  int32_t value);

/* Sets a colour attribute.  The value is 0xAARRGGBB (a value without an alpha
 * byte is treated as opaque); 0 clears the attribute. */
SWIMDUI_API void swimdui_set_color(int64_t handle, const char *name,
                                   uint32_t argb);

/* Registers a font of `size` points and sets it on a text-bearing control. */
SWIMDUI_API void swimdui_set_font(int64_t handle, int32_t size, int32_t bold);

/* Configures the built-in `Shape` control.  `fill`/`stroke` are 0xAARRGGBB;
 * 0 means "none". */
SWIMDUI_API void swimdui_set_shape(int64_t handle, int32_t shape,
                                   uint32_t fill, uint32_t stroke,
                                   int32_t stroke_width,
                                   int32_t corner_radius);

/* -- reading values back ------------------------------------------------- */

/* The text of a label, button, check box, switch or text field; "" when the
 * control has no text. */
SWIMDUI_API const char *swimdui_get_text(int64_t handle);

/* The value of a slider or a progress bar; 0 when it has none. */
SWIMDUI_API double swimdui_get_value(int64_t handle);

/* Whether a check box or a switch is selected. */
SWIMDUI_API int32_t swimdui_get_checked(int64_t handle);

/* Whether the control is visible. */
SWIMDUI_API int32_t swimdui_get_visible(int64_t handle);

/* The dui class name of the control. */
SWIMDUI_API const char *swimdui_get_type(int64_t handle);

/* The laid-out frame of the control, in window coordinates. */
SWIMDUI_API int32_t swimdui_get_x(int64_t handle);
SWIMDUI_API int32_t swimdui_get_y(int64_t handle);
SWIMDUI_API int32_t swimdui_get_width(int64_t handle);
SWIMDUI_API int32_t swimdui_get_height(int64_t handle);

/* -- events -------------------------------------------------------------- */

/* Subscribes to an event; the subscription lives until the application ends. */
SWIMDUI_API void swimdui_on(int64_t handle, int32_t event, swimdui_cb cb,
                            int64_t user);

/* Raises an event of a control as a pointer would, so a test can drive the
 * program. */
SWIMDUI_API void swimdui_raise(int64_t handle, int32_t event);

#ifdef __cplusplus
}
#endif

#endif /* SWIMDUI_H */
