"""The `Dui` native module of SwimUI: the C-level binding of dui.

A `.sw` source that writes ``import Dui`` gets the free functions below.  They
are not declared anywhere in ``.sw`` source: the compiler knows them from this
table, checks their arguments like those of any other function and emits a
direct call to the C shim in ``runtime/swimdui.c``.  The shim in turn calls the
native binding ``libswimdui`` (``native/``), which hosts the dui application;
``swimdui_*`` is the flat C ABI documented in ``native/include/swimdui.h``.

The module is the only part of SwimUI that the language implementation has to
know about:

* :mod:`swimc.modules` accepts the import and records it on the project,
* :mod:`swimc.checker` type-checks calls against :data:`DUI_FUNCS`,
* :mod:`swimc.codegen_c` emits ``#include "swimdui_module.h"`` and the calls,
* :mod:`swimc.cli` compiles ``runtime/swimdui.c`` into the program and links
  the binding library.

The function names are dui-shaped: a control is created by its dui class name
(``"VBox"``, ``"Label"``, …) and configured with dui's own attribute names
through ``duiSet`` and its typed shorthands.  The SwiftUI-shaped layer is the
`SwimUI` Swim module in ``examples/ui``, not part of this table.

Keep :data:`DUI_FUNCS` in sync with ``runtime/swimdui_module.h`` and
``runtime/swimdui.c``.
"""

from __future__ import annotations

# The name a `.sw` file imports.
MODULE_NAME = "Dui"

# What the compiler adds to a program that imports the module.
SHIM_HEADER = "swimdui_module.h"
SHIM_SOURCE = "swimdui.c"

# The native binding: `build/native/libswimdui.<ext>`; `scripts/build-native.sh`
# builds it and SWIMDUI_LIB_DIR points a build somewhere else.
LIBRARY_NAME = "swimdui"
LIBRARY_DIR_ENV = "SWIMDUI_LIB_DIR"

# The directory of the binding's C ABI header, relative to the repository root.
ABI_INCLUDE_DIR = "native/include"

# kind -> the Swift type the argument (or the result) has.
KINDS = ("int", "double", "string", "bool", "closure")
RESULT_KINDS = ("int", "double", "string", "bool", "void")

# Event constants of the binding (native/include/swimdui.h).
EVENT_CLICK = 1
EVENT_SELECT = 2
EVENT_TEXT_CHANGED = 3
EVENT_VALUE_CHANGED = 4

# Shape constants of the binding.
SHAPE_RECT = 1
SHAPE_ROUNDED_RECT = 2
SHAPE_CIRCLE = 3
SHAPE_LINE = 4

# Decorations of a window.
DECORATIONS_NONE = 0
DECORATIONS_FULL = 2

# Swift name -> (C function, [(argument label, kind)], result kind).
DUI_FUNCS = {
    # -- the application ----------------------------------------------------
    "duiRun": ("swimdui_sw_run", [("_", "closure")], "void"),
    "duiQuit": ("swimdui_sw_quit", [], "void"),
    "duiAfter": ("swimdui_sw_after",
                 [("ms", "int"), ("_", "closure")], "void"),
    "duiLog": ("swimdui_sw_log", [("_", "string")], "void"),
    "duiVersion": ("swimdui_sw_version", [], "string"),
    # -- tests and documentation --------------------------------------------
    "duiImagePath": ("swimdui_sw_image_path", [], "string"),
    "duiAutoQuitMs": ("swimdui_sw_auto_quit_ms", [], "int"),
    "duiSnapshot": ("swimdui_sw_snapshot",
                    [("after", "int"), ("path", "string")], "void"),
    # -- the window ---------------------------------------------------------
    "duiWindow": ("swimdui_sw_window",
                  [("title", "string"), ("width", "int"), ("height", "int"),
                   ("background", "int"), ("decorations", "int"),
                   ("onClosed", "closure")], "int"),
    "duiClientWidth": ("swimdui_sw_client_width", [], "int"),
    "duiClientHeight": ("swimdui_sw_client_height", [], "int"),
    "duiOnReady": ("swimdui_sw_on_ready", [("_", "closure")], "void"),
    "duiClose": ("swimdui_sw_close", [], "void"),
    # -- the tree -----------------------------------------------------------
    "duiCreate": ("swimdui_sw_create",
                  [("parent", "int"), ("className", "string")], "int"),
    "duiAddChild": ("swimdui_sw_add_child",
                    [("parent", "int"), ("child", "int")], "void"),
    "duiInsertChild": ("swimdui_sw_insert_child",
                       [("parent", "int"), ("index", "int"),
                        ("child", "int")], "void"),
    "duiRemoveChild": ("swimdui_sw_remove_child",
                       [("parent", "int"), ("child", "int")], "void"),
    "duiClearChildren": ("swimdui_sw_clear_children", [("parent", "int")],
                         "void"),
    "duiDestroy": ("swimdui_sw_destroy", [("handle", "int")], "void"),
    "duiFind": ("swimdui_sw_find",
                [("root", "int"), ("name", "string")], "int"),
    # -- attributes ---------------------------------------------------------
    "duiSet": ("swimdui_sw_set",
               [("handle", "int"), ("name", "string"),
                ("value", "string")], "void"),
    "duiSetInt": ("swimdui_sw_set_int",
                  [("handle", "int"), ("name", "string"),
                   ("value", "int")], "void"),
    "duiSetDouble": ("swimdui_sw_set_double",
                     [("handle", "int"), ("name", "string"),
                      ("value", "double")], "void"),
    "duiSetBool": ("swimdui_sw_set_bool",
                   [("handle", "int"), ("name", "string"),
                    ("value", "bool")], "void"),
    "duiSetColor": ("swimdui_sw_set_color",
                    [("handle", "int"), ("name", "string"),
                     ("argb", "int")], "void"),
    "duiSetFont": ("swimdui_sw_set_font",
                   [("handle", "int"), ("size", "int"),
                    ("bold", "bool")], "void"),
    "duiSetShape": ("swimdui_sw_set_shape",
                    [("handle", "int"), ("shape", "int"), ("fill", "int"),
                     ("stroke", "int"), ("strokeWidth", "int"),
                     ("cornerRadius", "int")], "void"),
    # -- reading values back ------------------------------------------------
    "duiGetText": ("swimdui_sw_get_text", [("handle", "int")], "string"),
    "duiGetValue": ("swimdui_sw_get_value", [("handle", "int")], "double"),
    "duiGetChecked": ("swimdui_sw_get_checked", [("handle", "int")], "bool"),
    "duiGetVisible": ("swimdui_sw_get_visible", [("handle", "int")], "bool"),
    "duiGetType": ("swimdui_sw_get_type", [("handle", "int")], "string"),
    "duiGetX": ("swimdui_sw_get_x", [("handle", "int")], "int"),
    "duiGetY": ("swimdui_sw_get_y", [("handle", "int")], "int"),
    "duiGetWidth": ("swimdui_sw_get_width", [("handle", "int")], "int"),
    "duiGetHeight": ("swimdui_sw_get_height", [("handle", "int")], "int"),
    # -- events -------------------------------------------------------------
    "duiOn": ("swimdui_sw_on",
              [("handle", "int"), ("event", "int"),
               ("action", "closure")], "void"),
    "duiRaise": ("swimdui_sw_raise",
                 [("handle", "int"), ("event", "int")], "void"),
}


def is_dui_function(name: str) -> bool:
    """Whether `name` is a free function of the module."""
    return name in DUI_FUNCS
