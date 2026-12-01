/* swimdui.h -- the C shim of the `Dui` native module of SwimUI.
 *
 * A `.sw` source that writes `import Dui` calls the `dui*` free functions; they
 * are declared as `@extern("swimdui_sw_*")` functions in
 * `examples/ui/Dui.sw`, so the compiler emits a direct call to the
 * `swimdui_sw_*` functions declared here (the module's `Dui.link` is what
 * compiles this shim into the program and links the binding).  This shim turns
 * the dynamic `SwimValue`s of the generated program into the flat C ABI of the
 * native binding (`swimdui_*`, native/include/swimdui.h), and the values the
 * binding returns back into `SwimValue`s.
 *
 * Why a shim at all: the generated program speaks `SwimValue` (an untyped,
 * reference-counted object), while the binding speaks numbers, C strings and
 * plain C function pointers.  The shim is also where closures cross: a
 * `() -> Void` closure of the program becomes a `swimdui_cb` plus an opaque
 * id, and the binding calls it back on the UI thread.
 *
 * The shim is compiled into every program that imports the module; the binding
 * itself is the shared library `libswimdui` built from `native/`
 * (`scripts/build-native.sh`).
 *
 * Keep this file in sync with `examples/ui/Dui.sw` and
 * `native/include/swimdui.h`.
 */
#ifndef SWIMDUI_SHIM_H
#define SWIMDUI_SHIM_H

#include "swimrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -- the application ----------------------------------------------------- */
SwimValue swimdui_sw_run(SwimValue build);
SwimValue swimdui_sw_quit(void);
SwimValue swimdui_sw_after(SwimValue ms, SwimValue action);
SwimValue swimdui_sw_log(SwimValue message);
SwimValue swimdui_sw_version(void);

/* -- tests and documentation --------------------------------------------- */
SwimValue swimdui_sw_image_path(void);
SwimValue swimdui_sw_auto_quit_ms(void);
SwimValue swimdui_sw_snapshot(SwimValue delay_ms, SwimValue path);

/* -- the window ---------------------------------------------------------- */
SwimValue swimdui_sw_window(SwimValue title, SwimValue width, SwimValue height,
                            SwimValue background, SwimValue decorations,
                            SwimValue on_closed);
SwimValue swimdui_sw_client_width(void);
SwimValue swimdui_sw_client_height(void);
SwimValue swimdui_sw_on_ready(SwimValue action);
SwimValue swimdui_sw_close(void);

/* -- the tree ------------------------------------------------------------ */
SwimValue swimdui_sw_create(SwimValue parent, SwimValue class_name);
SwimValue swimdui_sw_add_child(SwimValue parent, SwimValue child);
SwimValue swimdui_sw_insert_child(SwimValue parent, SwimValue index,
                                  SwimValue child);
SwimValue swimdui_sw_remove_child(SwimValue parent, SwimValue child);
SwimValue swimdui_sw_clear_children(SwimValue parent);
SwimValue swimdui_sw_destroy(SwimValue handle);
SwimValue swimdui_sw_find(SwimValue root, SwimValue name);

/* -- attributes ---------------------------------------------------------- */
SwimValue swimdui_sw_set(SwimValue handle, SwimValue name, SwimValue value);
SwimValue swimdui_sw_set_int(SwimValue handle, SwimValue name,
                             SwimValue value);
SwimValue swimdui_sw_set_double(SwimValue handle, SwimValue name,
                                SwimValue value);
SwimValue swimdui_sw_set_bool(SwimValue handle, SwimValue name,
                              SwimValue value);
SwimValue swimdui_sw_set_color(SwimValue handle, SwimValue name,
                               SwimValue argb);
SwimValue swimdui_sw_set_font(SwimValue handle, SwimValue size,
                              SwimValue bold);
SwimValue swimdui_sw_set_shape(SwimValue handle, SwimValue shape,
                               SwimValue fill, SwimValue stroke,
                               SwimValue stroke_width, SwimValue corner_radius);

/* -- reading values back ------------------------------------------------- */
SwimValue swimdui_sw_get_text(SwimValue handle);
SwimValue swimdui_sw_get_value(SwimValue handle);
SwimValue swimdui_sw_get_checked(SwimValue handle);
SwimValue swimdui_sw_get_visible(SwimValue handle);
SwimValue swimdui_sw_get_type(SwimValue handle);
SwimValue swimdui_sw_get_x(SwimValue handle);
SwimValue swimdui_sw_get_y(SwimValue handle);
SwimValue swimdui_sw_get_width(SwimValue handle);
SwimValue swimdui_sw_get_height(SwimValue handle);

/* -- events -------------------------------------------------------------- */
SwimValue swimdui_sw_on(SwimValue handle, SwimValue event, SwimValue action);
SwimValue swimdui_sw_raise(SwimValue handle, SwimValue event);

#ifdef __cplusplus
}
#endif

#endif /* SWIMDUI_SHIM_H */
