/* swimdui.c -- the C shim of the `Dui` native module of SwimUI.
 *
 * See runtime/swimdui.h for what this is and native/include/swimdui.h for the
 * C ABI of the binding it calls.  Every function converts the dynamic
 * `SwimValue`s of the generated program to the flat values of the binding and
 * back; nothing here knows about the layout of the UI.
 */

#include "swimdui_module.h"

/* The ABI of the native binding (native/include/swimdui.h). */
#include "swimdui.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* A `() -> Void` closure of the program, kept alive for as long as the binding
 * holds the callback.  A cell is never freed: the application lives until its
 * window closes, and the callbacks it registered live just as long. */
typedef struct SwimDuiClosure {
    SwimValue fn;
} SwimDuiClosure;

static void swimdui_sw_report(const char *where) {
    const char *error = swimdui_last_error();
    if (error != NULL && error[0] != '\0') {
        fprintf(stderr, "swimdui: %s: %s\n", where, error);
        fflush(stderr);
    }
}

static SwimDuiClosure *swimdui_sw_keep(SwimValue fn) {
    SwimDuiClosure *cell = (SwimDuiClosure *)calloc(1, sizeof(*cell));
    if (cell == NULL) return NULL;
    cell->fn = fn;
    SwimRetain(fn);
    return cell;
}

/* The `swimdui_cb` the binding calls: run the Swim closure it stands for. */
static void swimdui_sw_invoke(int64_t user) {
    SwimDuiClosure *cell = (SwimDuiClosure *)(intptr_t)user;
    if (cell == NULL || cell->fn == NULL) return;
    SwimValue result = SwimCallValue(cell->fn, 0, NULL);
    SwimRelease(result);
}

static SwimDuiClosure *swimdui_sw_subscribe(SwimValue action) {
    if (action == NULL) return NULL;
    return swimdui_sw_keep(action);
}

static int64_t swimdui_sw_int(SwimValue value) {
    return (int64_t)SwimUnboxInt(value);
}

static int32_t swimdui_sw_i32(SwimValue value) {
    return (int32_t)SwimUnboxInt(value);
}

static double swimdui_sw_double(SwimValue value) {
    return SwimUnboxDouble(value);
}

static int swimdui_sw_bool(SwimValue value) {
    return SwimUnboxBool(value) ? 1 : 0;
}

/* The bytes of a Swim string, NUL terminated and owned by the caller. */
static char *swimdui_sw_cstr(SwimValue value) {
    int64_t len = SwimStringLen(value);
    const char *data = SwimStringData(value);
    char *out = (char *)malloc((size_t)len + 1);
    if (out == NULL) return NULL;
    if (len > 0 && data != NULL) memcpy(out, data, (size_t)len);
    out[len] = '\0';
    return out;
}

/* 0xRRGGBB (opaque), 0xAARRGGBB, or a negative value for "no colour". */
static uint32_t swimdui_sw_argb(int64_t color) {
    if (color < 0) return 0u;
    if (color <= 0xFFFFFF) return 0xFF000000u | (uint32_t)(color & 0xFFFFFF);
    return (uint32_t)(color & 0xFFFFFFFF);
}

static SwimValue swimdui_sw_string(const char *bytes) {
    if (bytes == NULL) return SwimCStr("");
    return SwimCStr(bytes);
}

/* -- the application ----------------------------------------------------- */

SwimValue swimdui_sw_run(SwimValue build) {
    int abi = swimdui_abi_version();
    if (abi != SWIMDUI_ABI_VERSION) {
        fprintf(stderr,
                "swimdui: the Dui binding has ABI version %d, this runtime "
                "needs %d; rebuild it with scripts/build-native.sh\n",
                abi, SWIMDUI_ABI_VERSION);
        fflush(stderr);
        exit(1);
    }
    SwimDuiClosure *cell = swimdui_sw_keep(build);
    swimdui_run(swimdui_sw_invoke, (int64_t)(intptr_t)cell);
    swimdui_sw_report("run");
    return SwimVoid();
}

SwimValue swimdui_sw_quit(void) {
    swimdui_quit();
    swimdui_sw_report("quit");
    return SwimVoid();
}

SwimValue swimdui_sw_after(SwimValue ms, SwimValue action) {
    SwimDuiClosure *cell = swimdui_sw_subscribe(action);
    if (cell != NULL) {
        swimdui_after(swimdui_sw_int(ms), swimdui_sw_invoke,
                      (int64_t)(intptr_t)cell);
        swimdui_sw_report("after");
    }
    return SwimVoid();
}

SwimValue swimdui_sw_log(SwimValue message) {
    char *text = swimdui_sw_cstr(message);
    if (text != NULL) {
        swimdui_log(text);
        free(text);
    }
    return SwimVoid();
}

SwimValue swimdui_sw_version(void) {
    return swimdui_sw_string(swimdui_version());
}

/* -- tests and documentation --------------------------------------------- */

SwimValue swimdui_sw_image_path(void) {
    return swimdui_sw_string(swimdui_image_path());
}

SwimValue swimdui_sw_auto_quit_ms(void) {
    return SwimInt(swimdui_auto_quit_ms());
}

SwimValue swimdui_sw_snapshot(SwimValue delay_ms, SwimValue path) {
    char *text = swimdui_sw_cstr(path);
    if (text != NULL) {
        swimdui_snapshot(swimdui_sw_int(delay_ms), text);
        swimdui_sw_report("snapshot");
        free(text);
    }
    return SwimVoid();
}

/* -- the window ---------------------------------------------------------- */

SwimValue swimdui_sw_window(SwimValue title, SwimValue width, SwimValue height,
                            SwimValue background, SwimValue decorations,
                            SwimValue on_closed) {
    char *text = swimdui_sw_cstr(title);
    SwimDuiClosure *cell = swimdui_sw_subscribe(on_closed);
    int64_t handle = swimdui_window(
        text != NULL ? text : "", swimdui_sw_i32(width),
        swimdui_sw_i32(height), swimdui_sw_argb(swimdui_sw_int(background)),
        swimdui_sw_i32(decorations), cell != NULL ? swimdui_sw_invoke : NULL,
        (int64_t)(intptr_t)cell);
    if (text != NULL) free(text);
    swimdui_sw_report("window");
    return SwimInt(handle);
}

SwimValue swimdui_sw_client_width(void) {
    return SwimInt((int64_t)swimdui_client_width());
}

SwimValue swimdui_sw_client_height(void) {
    return SwimInt((int64_t)swimdui_client_height());
}

SwimValue swimdui_sw_on_ready(SwimValue action) {
    SwimDuiClosure *cell = swimdui_sw_subscribe(action);
    swimdui_on_ready(cell != NULL ? swimdui_sw_invoke : NULL,
                     (int64_t)(intptr_t)cell);
    return SwimVoid();
}

SwimValue swimdui_sw_close(void) {
    swimdui_close();
    return SwimVoid();
}

/* -- the tree ------------------------------------------------------------ */

SwimValue swimdui_sw_create(SwimValue parent, SwimValue class_name) {
    char *text = swimdui_sw_cstr(class_name);
    int64_t handle = swimdui_create(swimdui_sw_int(parent),
                                    text != NULL ? text : "");
    if (text != NULL) free(text);
    swimdui_sw_report("create");
    return SwimInt(handle);
}

SwimValue swimdui_sw_add_child(SwimValue parent, SwimValue child) {
    swimdui_add_child(swimdui_sw_int(parent), swimdui_sw_int(child));
    swimdui_sw_report("add child");
    return SwimVoid();
}

SwimValue swimdui_sw_insert_child(SwimValue parent, SwimValue index,
                                  SwimValue child) {
    swimdui_insert_child(swimdui_sw_int(parent), swimdui_sw_i32(index),
                         swimdui_sw_int(child));
    swimdui_sw_report("insert child");
    return SwimVoid();
}

SwimValue swimdui_sw_remove_child(SwimValue parent, SwimValue child) {
    swimdui_remove_child(swimdui_sw_int(parent), swimdui_sw_int(child));
    swimdui_sw_report("remove child");
    return SwimVoid();
}

SwimValue swimdui_sw_clear_children(SwimValue parent) {
    swimdui_clear_children(swimdui_sw_int(parent));
    swimdui_sw_report("clear children");
    return SwimVoid();
}

SwimValue swimdui_sw_destroy(SwimValue handle) {
    swimdui_destroy(swimdui_sw_int(handle));
    swimdui_sw_report("destroy");
    return SwimVoid();
}

SwimValue swimdui_sw_find(SwimValue root, SwimValue name) {
    char *text = swimdui_sw_cstr(name);
    int64_t handle = swimdui_find(swimdui_sw_int(root),
                                  text != NULL ? text : "");
    if (text != NULL) free(text);
    swimdui_sw_report("find");
    return SwimInt(handle);
}

/* -- attributes ---------------------------------------------------------- */

static char *swimdui_sw_name(SwimValue name) {
    return swimdui_sw_cstr(name);
}

SwimValue swimdui_sw_set(SwimValue handle, SwimValue name, SwimValue value) {
    char *attr = swimdui_sw_name(name);
    char *text = swimdui_sw_cstr(value);
    if (attr != NULL && text != NULL) {
        swimdui_set_str(swimdui_sw_int(handle), attr, text);
        swimdui_sw_report("set");
    }
    free(attr);
    free(text);
    return SwimVoid();
}

SwimValue swimdui_sw_set_int(SwimValue handle, SwimValue name,
                             SwimValue value) {
    char *attr = swimdui_sw_name(name);
    if (attr != NULL) {
        swimdui_set_int(swimdui_sw_int(handle), attr, swimdui_sw_int(value));
        swimdui_sw_report("set int");
        free(attr);
    }
    return SwimVoid();
}

SwimValue swimdui_sw_set_double(SwimValue handle, SwimValue name,
                                SwimValue value) {
    char *attr = swimdui_sw_name(name);
    if (attr != NULL) {
        swimdui_set_double(swimdui_sw_int(handle), attr,
                           swimdui_sw_double(value));
        swimdui_sw_report("set double");
        free(attr);
    }
    return SwimVoid();
}

SwimValue swimdui_sw_set_bool(SwimValue handle, SwimValue name,
                              SwimValue value) {
    char *attr = swimdui_sw_name(name);
    if (attr != NULL) {
        swimdui_set_bool(swimdui_sw_int(handle), attr, swimdui_sw_bool(value));
        swimdui_sw_report("set bool");
        free(attr);
    }
    return SwimVoid();
}

SwimValue swimdui_sw_set_color(SwimValue handle, SwimValue name,
                               SwimValue argb) {
    char *attr = swimdui_sw_name(name);
    if (attr != NULL) {
        swimdui_set_color(swimdui_sw_int(handle), attr,
                          swimdui_sw_argb(swimdui_sw_int(argb)));
        swimdui_sw_report("set color");
        free(attr);
    }
    return SwimVoid();
}

SwimValue swimdui_sw_set_font(SwimValue handle, SwimValue size,
                              SwimValue bold) {
    swimdui_set_font(swimdui_sw_int(handle), swimdui_sw_i32(size),
                     swimdui_sw_bool(bold));
    swimdui_sw_report("set font");
    return SwimVoid();
}

SwimValue swimdui_sw_set_shape(SwimValue handle, SwimValue shape,
                               SwimValue fill, SwimValue stroke,
                               SwimValue stroke_width, SwimValue corner_radius) {
    swimdui_set_shape(swimdui_sw_int(handle), swimdui_sw_i32(shape),
                      swimdui_sw_argb(swimdui_sw_int(fill)),
                      swimdui_sw_argb(swimdui_sw_int(stroke)),
                      swimdui_sw_i32(stroke_width),
                      swimdui_sw_i32(corner_radius));
    swimdui_sw_report("set shape");
    return SwimVoid();
}

/* -- reading values back ------------------------------------------------- */

SwimValue swimdui_sw_get_text(SwimValue handle) {
    const char *text = swimdui_get_text(swimdui_sw_int(handle));
    swimdui_sw_report("get text");
    return swimdui_sw_string(text);
}

SwimValue swimdui_sw_get_value(SwimValue handle) {
    double value = swimdui_get_value(swimdui_sw_int(handle));
    swimdui_sw_report("get value");
    return SwimDouble(value);
}

SwimValue swimdui_sw_get_checked(SwimValue handle) {
    int checked = swimdui_get_checked(swimdui_sw_int(handle));
    swimdui_sw_report("get checked");
    return SwimBool(checked != 0);
}

SwimValue swimdui_sw_get_visible(SwimValue handle) {
    int visible = swimdui_get_visible(swimdui_sw_int(handle));
    swimdui_sw_report("get visible");
    return SwimBool(visible != 0);
}

SwimValue swimdui_sw_get_type(SwimValue handle) {
    return swimdui_sw_string(swimdui_get_type(swimdui_sw_int(handle)));
}

SwimValue swimdui_sw_get_x(SwimValue handle) {
    return SwimInt((int64_t)swimdui_get_x(swimdui_sw_int(handle)));
}

SwimValue swimdui_sw_get_y(SwimValue handle) {
    return SwimInt((int64_t)swimdui_get_y(swimdui_sw_int(handle)));
}

SwimValue swimdui_sw_get_width(SwimValue handle) {
    return SwimInt((int64_t)swimdui_get_width(swimdui_sw_int(handle)));
}

SwimValue swimdui_sw_get_height(SwimValue handle) {
    return SwimInt((int64_t)swimdui_get_height(swimdui_sw_int(handle)));
}

/* -- events -------------------------------------------------------------- */

SwimValue swimdui_sw_on(SwimValue handle, SwimValue event, SwimValue action) {
    SwimDuiClosure *cell = swimdui_sw_subscribe(action);
    if (cell != NULL) {
        swimdui_on(swimdui_sw_int(handle), swimdui_sw_i32(event),
                   swimdui_sw_invoke, (int64_t)(intptr_t)cell);
        swimdui_sw_report("on");
    }
    return SwimVoid();
}

SwimValue swimdui_sw_raise(SwimValue handle, SwimValue event) {
    swimdui_raise(swimdui_sw_int(handle), swimdui_sw_i32(event));
    swimdui_sw_report("raise");
    return SwimVoid();
}
