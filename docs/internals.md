# SwimUI implementation notes

This document is for developers who want to modify the Swim compiler, the
native `Dui` binding, or the SwiftUI-shaped view layer.

SwimUI has three parts:

| Part | Where | What it is |
| --- | --- | --- |
| The language | `src/swimc/`, `runtime/`, `bin/Swim` | **Swim**: Swift syntax compiled directly to C (atomic ARC; no GC, no intermediate language). |
| The native binding | `native/`, `runtime/swimdui.c` | `libswimdui`, a flat C ABI (`native/include/swimdui.h`) over [dui](https://github.com/rhett-lee/dui)/Skia, exposed to Swim as the `Dui` module. |
| The view layer | `examples/ui/SwimUI.sw` | A regular Swim module that wraps `Dui` in SwiftUI-shaped views (`Text`, `Button`, `VStack`, `State`, …).  It is documented in [swiftui.md](swiftui.md). |

The language reference is [swim.md](swim.md) / [language.md](language.md), the
raw binding reference is [dui.md](dui.md), and the platform matrix is
[platforms.md](platforms.md).

## Compilation pipeline

```
swimc/cli.py
  ├─ modules.py   : import resolution → multi-file project (dependency order,
  │                 merged AST, line offsets), native modules recorded
  ├─ lexer.py     : source → token stream (with string interpolation parts)
  ├─ parser.py    : token stream → AST (ast_nodes.py)
  ├─ types.py     : AST → Registry (types/members/functions/aliases/extensions)
  ├─ checker.py   : pure-Python static semantic checks / diagnostics
  ├─ codegen_c.py : Registry + AST → C source + type metadata + line mapping
  └─ cc           : C source + runtime/swimrt*.c (+ runtime/swimdui.c for a
                    native-module program) → native executable, linked with
                    -lswimdui
```

Entry point: `bin/Swim` (a shell launcher) → `src/swimc/main.py` →
`swimc.cli:main`.

### 1. Lexer (`src/swimc/lexer.py`)

- Emits `Token(kind, value, line, col)` with kinds
  `ident/keyword/number/string/op/punct/eof`.
- String literals are split into `parts`: `("text", str)` or
  `("expr", source, line, col)`; interpolation expressions are parsed
  recursively by the parser.
- Comments (`//`, nested `/* */`) and multiline-string dedenting are handled in
  the lexer.
- No newline tokens are produced; the few line-sensitive places (such as a bare
  `return`) use the token's line.
- Operator tokens use Swift's ASCII operator characters plus Unicode characters
  in the math/symbol categories (`Sm`, `So`, `Sk`), so operators such as `≤`
  or `√` tokenize naturally.
- `lexer.preprocess` evaluates `#if`/`#elseif`/`#else`/`#endif` before
  tokenizing and replaces `#available(...)`/`#unavailable(...)` with a boolean.
  Inactive lines are replaced with empty lines so line numbers (and error
  mapping) are unchanged.  Compile-time flags are set with
  `lexer.set_defines([...])` from the CLI `-D` options; built-in conditions are
  `SWIM`, `swift(...)`, `compiler(...)`, `os(...)`, `arch(...)` and
  `canImport(...)`.

### 1.5 Module loading (`src/swimc/modules.py`)

- `load_project(entry)` starts at the entry file and resolves every `import`:
  - built-in module names (`Foundation`, `Swift`, `Math`, ...) → no-op;
  - native module names (`NATIVE_MODULES`: `Dui`) → recorded on the project,
    no file is loaded (see [Native modules](#native-modules));
  - retired GUI-module names (`RETIRED_NATIVE_MODULES`) → a compile error that
    points at `import Dui`;
  - otherwise search for `<Name>.sw` or `<Name>/main.sw` in "importing file
    directory → entry file directory → cwd → `SWIM_PATH`";
  - report an error listing the search locations when not found.  The view
    layer is a Swim module like any other: `examples/ui/SwimUI.sw` is found
    through `SWIM_PATH=$PWD/examples/ui`, which the `Makefile`, the test
    runner and `scripts/run-demo.sh` set.
- Dependencies are collected in post-order (dependencies before dependents);
  each file is loaded once.  Import cycles are cut by first-visit order.
- Merging concatenates each file's `top_items` and rewrites every AST node's
  `line` with the file's line offset.  A `line_owner` table (composed line →
  real file + line) is built for diagnostics.
- Validation: duplicate types/global variables/same-signature functions across
  files are errors; only the entry file may declare `@main`.
- `Project` stores file order, the merged AST, `line_owner`, per-file source
  text, the import graph and `native_modules`.  `Swim deps` uses this
  information directly.

### 2. Parser (`src/swimc/parser.py`)

- Recursive descent plus Pratt expression parsing (Swift precedence table in
  `PREC`).
- Dedicated functions for type parsing, generic parameters/constraints, closure
  signatures and patterns (`switch` cases, `catch`).
- A token pre-pass (`_scan_operator_declarations`) collects
  `operator`/`precedencegroup` declarations first: it extends the Pratt
  precedence table, records right-associative operators and knows which
  symbols are prefix/postfix.  Operator functions (`func ** (...)`) are parsed
  with the operator token as their name.
- Type names may be dotted (`Outer.Inner`); nested type declarations are parsed
  as ordinary members of their enclosing type.
- `where T: Protocol` clauses are merged into the generic parameter's
  constraint list while parsing; same-type constraints are parsed and ignored.
- Backtracking (`Backtrack` exception) implements generic inference for
  `Box<Int>(...)` and `Box<Int>.case(...)`.
- Top-level declarations/statements are kept in source order in
  `Module.top_items` (execution order depends on it).

### 3. Type system and symbol tables (`src/swimc/types.py`)

- `Ty`: an immutable type representation (`kind` + `name` + `args` + `labels`)
  covering integers/floats/strings/arrays/dictionaries/optionals/tuples/
  closures/named types/generic parameters/ranges/types.
- `Registry`:
  - Two passes over the module build `TypeInfo` (struct/class/enum/protocol),
    `FuncInfo`, `EnumCaseInfo`, `ComputedProp` and `ExtensionInfo`.
  - Resolves inheritance, protocol constraints, type aliases and extension
    members.
  - Provides queries such as `find_methods` / `find_functions` / `field_type` /
    `resolve_type`, and performs generic substitution (`substitute`).
- Error enums (`enum E: Error`) are recorded with `is_error`; codegen emits the
  exception type hierarchy.
- Nested types are registered recursively with qualified names
  (`Outer.Inner`) and mangled C names (`Outer_Inner`).
- Operator functions are collected in `Registry.operators` keyed by
  `(fixity, symbol)`; static operators declared in types/extensions are
  registered the same way.

### 4. Static checking (`src/swimc/checker.py`) and the C backend (`src/swimc/codegen_c.py`)

- `checker.py` performs the front-end's static semantics on the AST built by
  the parser and the symbol tables from `types.py`.  It is pure Python and
  emits nothing.  It reports mutability errors (assignment to `let` constants,
  `let` properties, static `let`s and read-only subscripts), unknown members on
  user types and built-in values, implicit conversion failures, missing
  arguments, invalid enum cases, misplaced `fallthrough`, `guard` blocks that
  do not exit, non-`nil` returns from failable initializers, user-defined
  assignment operators, retired native-module references and similar errors.
  It also type-checks native-module calls (see below).  Diagnostics carry
  composed line numbers so the CLI maps them back to the originating module
  file.
- `codegen_c.py` is the **direct C backend** and the only code generator.  It
  lowers the checked AST to C targeting `runtime/swimrt.h`.

The C backend is deliberately *dynamic* at run time so that it can support the
full language on top of a small static checker:

- All values are pointers to refcounted objects (`SwimValue = SwimObj*`).  Each
  object has an `_Atomic int64_t` refcount and a `SwimType*` descriptor holding
  its kind, name, parent, fields, enum cases, methods, properties and raw
  values.
- **Value semantics**: storing a value scans its descriptor kind and deep-copies
  value types (`SwimCopy`), while reference types (classes, closures, frames)
  are retained.
- **Assignment/coercion**: stores are wrapped in `SwimCoerce`, and expression
  results are materialised into cleanup-managed temporaries.
- **Dispatch**: method calls become `SwimCallMethod(recv, "name", "labels",
  argc, argv)`; the runtime matches signature by name/labels/arity/argument
  types, fills defaults, binds inout cells and invokes a uniform
  `SwimValue (*)(SwimFrame*, int, SwimValue*)` function.
- **Type descriptors** are emitted with forward declarations, then one
  `__swim_register()` registers every method, initializer, property,
  subscript, operator, enum case and `deinit`.
- **Statements** lower to runtime iteration, pattern predicates, `setjmp`
  exception frames, `defer` scopes and `goto`-based break/continue.
- **ARC**: temporaries are released at statement boundaries; frames and
  closures own their references.  Weak/unowned holders register with their
  target's weak list; `deinit` runs derived-first after the refcount reaches
  zero.
- **Errors**: C compiler diagnostics are mapped back through `line_map`.

### 5. Compiler CLI (`src/swimc/cli.py`)

- Subcommands `run/build/check/emit/deps/new/test/version`; plain
  `Swim file.sw` is equivalent to `run`.
- Generated files and binaries are cached in the system temp directory under
  `Swim-build-cache/src-<hash>` (override with `SWIM_CACHE` / `--cache-dir`).
  The cache key includes the paths and sources of **all** project modules, the
  compiler version, the runtime source hash, the native shim/ABI files, C
  compiler flags and the memory-management mode.
- `deps` reuses `modules.Project` to print the import graph and dependency
  execution order.
- C compiler subprocess for a console program: `cc -std=c11 -O2 -w -I runtime
  <generated.c> runtime/swimrt_core.c runtime/swimrt_collections.c
  runtime/swimrt_call.c runtime/swimrt_builtin.c runtime/swimrt_error.c
  -o <binary> -lm`.  For a program that imports `Dui`, `NativeLink` adds
  `-I native/include`, `runtime/swimdui.c`, `-L <libdir> -lswimdui` and
  `-Wl,-rpath,<libdir>`, and those native files also participate in the cache
  key.
- `--mm` accepts only `atomicArc` (Swift-style atomically refcounted ARC); that
  is the only memory-management mode of the C backend.

## Memory management

- Every heap object (`SwimObj`) starts with an `_Atomic int64_t` reference
  count and a `SwimType*` descriptor.  `SwimRetain`/`SwimRelease` use C11 atomic
  operations (`memory_order_relaxed` increments, `acq_rel` decrements); the
  object is freed when the count reaches zero.  This is the same model as
  Swift's ARC and makes objects safe to share between threads.
- Reference types (classes, closures, frames) are retained on store.  Value
  types (String, Array, Dictionary, Set, Tuple, struct, enum, Optional, Range)
  are copied on store by `SwimCopy`, preserving Swift value semantics.
- There is no tracing GC and no cycle collector.  As with Swift ARC, reference
  cycles leak unless broken manually with `weak`/`unowned` properties.
- `weak` storage keeps a refcounted holder object registered in the target's
  intrusive weak list.  The holder never retains the target; when the target's
  reference count reaches zero the runtime zeroes every registered holder slot
  before running class deinitializers.  `unowned` uses the same holder without
  optionality and traps if the target was released.
- Classes declare a `deinit`; the runtime walks the class chain most-derived
  first after the refcount hits zero (weak slots are zeroed first), then frees
  the stored members.
- Each function activation allocates a `SwimFrame` (a refcounted slot array).
  Closures capture their creating frame and retain it.  Frames and temporaries
  are released by `__attribute__((cleanup))` on normal control flow.  Exception
  unwinding uses `setjmp`/`longjmp` (C cleanups cannot run during a longjmp);
  the runtime runs pending `defer` blocks explicitly while unwinding, but
  temporaries in unwound C frames are not released.

## Native modules

A native module lets a `.sw` file call into a C library as if the functions
were Swift free functions: no `extern`, no declarations, no C types in the
source.  `Dui` is the one native module of this checkout; the mechanism is
general and is what the view layer is built on.

```
 import Dui                      .sw source
   │
 src/swimc/modules.py            NATIVE_MODULES: accepts the import, records it
   │
 src/swimc/native_dui.py         DUI_FUNCS: the Swift-visible function table
   │
 src/swimc/checker.py            infer_native_call: labels/kinds/closures
 src/swimc/codegen_c.py          native_call_code: one C call, include the shim
   │
 src/swimc/cli.py                NativeLink: add the shim source, -I, -L -l
   │
 runtime/swimdui.c               SwimValue <-> C values; closure trampolines
   │
 libswimdui                      native/ — the flat C ABI over dui/Skia
```

### `modules.py`: the module name

```python
NATIVE_MODULES = {
    "Dui": {"shim": "swimdui", "library": "swimdui"},
}
```

`ProjectLoader` recognises the name before trying to resolve a file; the import
is recorded on `Project.native_modules` (in import order, deduplicated).  The
retired GUI-module names live in `RETIRED_NATIVE_MODULES` and produce an error
whose hint is `import Dui`: those modules were retired with the old backend, and
this is the only place the old names still appear in the compiler.

### `native_dui.py`: the function table

`DUI_FUNCS` maps each Swim name to `(c_function, [(label, kind), ...],
result_kind)`, e.g.

```python
"duiWindow": ("swimdui_sw_window",
              [("title", "string"), ("width", "int"), ("height", "int"),
               ("background", "int"), ("decorations", "int"),
               ("onClosed", "closure")], "int"),
```

Kinds: `int`, `double`, `string`, `bool`, `closure`; results add `void`.  The
same file names the shim (`SHIM_HEADER`/`SHIM_SOURCE`), the library
(`LIBRARY_NAME`), the library-directory override variable
(`LIBRARY_DIR_ENV = "SWIMDUI_LIB_DIR"`), the ABI include directory
(`native/include`) and the event/shape/decoration constants.

Three files must agree when a function is added or changed:
`native_dui.py`, `runtime/swimdui_module.h`, `runtime/swimdui.c`; the ABI itself
is `native/include/swimdui.h` and the implementation `native/src/`.

### `checker.py`: type-checking calls

`infer_native_call` is the whole rule set:

- the module must be imported (`add 'import Dui'` otherwise);
- each argument goes to the parameter with its label (or by position, or into
  the last parameter for a trailing closure); duplicate/missing/unknown labels
  are errors;
- a `closure` argument must be a `() -> Void` closure; `int`/`double`/`string`/
  `bool` arguments are checked for the corresponding Swift type (`Int` must be
  an integer type, `double` a float type — `duiWindow(width: 390.0)` is an
  error);
- the result type is the table's result kind, so `let w = duiWindow(...)` is an
  `Int` and `duiGetText(...)` is a `String` without annotations.

The values themselves are dynamic at run time; the checker uses the same
conservative fallback as everywhere else (`unknown`/`never` infer to unknown
and are accepted).

### `codegen_c.py`: emission

- If the project has a native module, `emit()` adds
  `#include "swimdui_module.h"` after `swimrt.h`.
- `call_code` sends a call of a known `Dui` name to `native_call_code`, which
  reorders the argument expressions by label and emits one direct C call of the
  shim, e.g. `swimdui_sw_window(...)`.
- A `Dui` call is valid only when the module was imported; the error message is
  the same as the checker's, so `emit` and `check` agree.

### `cli.py`: `NativeLink`

`NativeLink(project.native_modules)` is what turns the module into compiler and
linker flags:

| Field | For `Dui` |
| --- | --- |
| `sources` | `runtime/swimdui.c` (compiled into the program) |
| `include_dirs` | `native/include` (the C ABI header) |
| `library_dir` | `$SWIMDUI_LIB_DIR` if set, else `<repo>/build/native` |
| `link_flags` | `-L<dir> -lswimdui`, plus `-Wl,-rpath,<dir>` on non-Windows |
| `files` | the shim, its header and `native/include/swimdui.h` (hashed into the build cache key) |

Every `.sw` program therefore compiles to a plain C program; the C++/dui side is
never compiled per program, and the rpath means the linked executable finds the
shared library without `LD_LIBRARY_PATH`/`DYLD_LIBRARY_PATH`.  The library
directory can be changed at build time; the *resources* are a run-time
concern (`SWIMDUI_RESOURCE_DIR`, see [dui.md](dui.md#environment-variables)).

### `runtime/swimdui.c`: the C shim

The generated program is untyped (`SwimValue`), the ABI is typed.  The shim
(`runtime/swimdui_module.h` + `runtime/swimdui.c`, compiled into every program
that imports `Dui`) does the conversion:

- `int` ↔ `SwimUnboxInt`, `double` ↔ `SwimUnboxDouble`, `bool` ↔
  `SwimUnboxBool`, `string` ↔ `SwimStringData`/`SwimCStr`;
- colours are normalised to `0xAARRGGBB` (`0xRRGGBB` becomes opaque, negative
  becomes "no colour");
- a `() -> Void` closure becomes a `swimdui_cb` plus an opaque user id: a
  `SwimDuiClosure` cell retains the `SwimValue` and a C trampoline
  (`swimdui_sw_invoke`) calls it with `SwimCallValue`;
- after every ABI call the shim reads `swimdui_last_error()` and prints
  `swimdui: <where>: <error>` to stderr if the call failed (the Swim surface has
  no error values);
- at start-up `swimdui_sw_run` checks `swimdui_abi_version()` against
  `SWIMDUI_ABI_VERSION` and exits with a "rebuild the binding" message on a
  mismatch.

Closure cells are intentionally never freed: the application lives until its
window closes, and the subscriptions registered with the binding live just as
long (see [Event subscriptions](#event-subscriptions)).

## The native binding (`native/`)

`native/` is ~1,700 lines of C++ compiled once into
`build/native/libswimdui.<ext>` by CMake:

| File | What it is |
| --- | --- |
| `include/swimdui.h` | the complete C ABI: versions/errors, application, window, tree, attributes, reads, events, tests |
| `src/shim.cpp` | the implementation of that ABI over dui; the handle table, windows, controls, attributes, events and snapshots |
| `src/shape.cpp` | the `Shape` control dui does not have (fill/stroke of rect, rounded rect, circle, line via dui's renderer) |
| `src/png.cpp` | the small PNG writer for snapshots (no external image library at the ABI boundary) |
| `CMakeLists.txt` | finds `dui::dui` from `DUI_PREFIX`, builds the shared library, stages dui's resources |

dui is consumed as an installed CMake package, not as a source subtree: its link
closure (Skia, the vendored image libraries, the platform frameworks) only
exists in its installed `duiConfig.cmake` — the same trade pydui, DuiSharp and
ruby_dui make.

### Handles and liveness

The ABI has no pointers: every live object is an `int64_t` handle (`0` = none,
`1` = the window, `16+` = controls).  dui owns the controls (a `Box` deletes its
children, a window deletes its root box), so a handle table that remembered only
`Control*` would hand out a dangling pointer after a subtree was removed.  The
binding therefore stores, per handle, the pointer **and dui's liveness token**
(`SupportWeakCallback::GetWeakFlag()`):

- every lookup checks the weak flag first: an expired flag means "the control
  was destroyed" and is reported as an error — reading an expired
  `std::weak_ptr` touches only the control block, never the object;
- `remove_child`/`clear_children`/`destroy` walk the subtree and drop its
  handles from the table (`forget_subtree`) before dui deletes anything, so a
  stale handle is caught twice (forgotten entry, then weak-flag check);
- handles are never reused; a program that keeps one after a `remove` gets a
  clean stderr diagnostic instead of a crash.

The window is a separate handle-`1` special case with its own lifetime flag: all
window operations fail cleanly when the window is gone.

### Event subscriptions

`swimdui_on(handle, event, cb, user)` subscribes a plain C callback.  The
binding keeps a `CallbackCell { cb, user }` allocated for the application's
lifetime and lambda-captures it into dui's own event:

- controls: `Control::AttachEvent(dui-event, lambda)` — dui calls the closure on
  the UI thread, the lambda calls `cb(user)` and returns `true`;
- the window: subscribing to `CLICK` means "closing", implemented with
  `AttachWindowCloseMsg`; the window reports only that event;
- `swimdui_raise` sends the dui event directly, which is how tests drive a
  program (`SELECT` on a check box/switch toggles it first, matching a real
  click).

Cells are never freed and there is no unsubscribe: the application's lifetime is
the window's lifetime, and the shim's closure cells are kept for the same
reason.  dui delivers events on the UI thread, so a Swim closure invoked from an
event runs on the same thread that called `swimdui_run` — the binding assumes
every call comes from there.

### Snapshots

`swimdui_snapshot(delay_ms, path)` schedules a one-shot timer, then

1. invalidates and updates the window so the layout/styles have settled,
2. `IRender::MakeImageSnapshot()` → `IBitmap`,
3. `LockPixelBits()` and `png.cpp` writes the PNG with the right channel order
   (`BGRA` on Windows/Wayland and on request via `SWIMDUI_PIXEL_ORDER`, `RGBA`
   elsewhere),
4. `UnLockPixelBits()` and the bitmap is deleted.

The window is created with dui's **raster (CPU) render backend**
(`kRaster_BackendType`) precisely so that the pixels are readable; that is what
every platform supports without extra set-up, and it is what makes the
documentation screenshots and the binding tests possible.  `SWIMDUI_IMAGE`
makes the binding schedule this snapshot automatically 900 ms after the window
is shown, and `SWIMDUI_QUIT_MS` closes the window afterwards.

### Resources

dui's themes/fonts are needed at run time (the XML skin files, fonts, language
files).  `resource_directory()` resolves, in order:
`SWIMDUI_RESOURCE_DIR`, then `resources/` next to the executable, then the
compiled-in `SWIMDUI_DEFAULT_RESOURCE_DIR` (`<DUI_PREFIX>/share/dui/resources`
at build time).  `native/CMakeLists.txt` stages a copy into
`build/native/resources` so a program run from the checkout finds the themes;
without any of them dui fails to start and the binding prints which directory it
tried.

## Compiler changes this project relies on

The project was rebuilt on the direct-to-C compiler.  Four behaviours are
load-bearing for SwimUI and the language; they are worth knowing when changing
the compiler or the runtime:

1. **A global read inside a method.**  `codegen_c.expr_code` resolves an
   identifier that is not a local/parameter *first* as a global
   (`lookup_global`, emitting `SwimGlobalGet`) and only then falls back to a
   member access on `self`.  Without that order an unqualified top-level `let`
   read inside a method became `SwimGetMember(self, ...)` and evaluated to nil.
   Regression test: `tests/cases/42_global_in_method.sw`.
2. **Enum-case argument typing.**  A bare `.case` is only meaningful once the
   expected type is known, and the runtime's `SwimEnumCaseAny` fallback picks
   the wrong enum when a case name is shared (`.center` exists on four of the
   layer's enums).  The compiler therefore gives expressions their expected
   type wherever a static type exists:
   - free-function call sites: `codegen_c.arg_expectations` returns the
     declared parameter types and `expected_arg_type` passes them to
     `gen_expr`; the checker's `_bind_and_check` passes the same types to
     `infer`;
   - method-call arguments: the overload is resolved by labels/arity and the
     enum-case disambiguation of the argument's declared parameter type is
     used for codegen (this is what makes
     `Text(...).multilineTextAlignment(.center)` work);
   - default-argument values: the `*_def` emitter uses the parameter's declared
     type, so `VStack(alignment: HorizontalAlignment = .center, …)` builds a
     `HorizontalAlignment` (this was the bug that made every `VStack { … }` die
     with `unknown function 'horizontalName'`);
   - `x == .case` comparisons: the right-hand side is typed from the left
     operand.

   As a defensive measure the runtime now reports
   `type 'T' has no method 'name'` instead of returning nil when a dynamic
   method lookup fails, so a mis-typed argument names the real problem instead
   of surfacing as "cannot call … on nil" in the next chained call.  Regression
   tests: `tests/cases/43_enum_case_argument.sw` (free-function call sites) and
   `tests/cases/44_enum_case_typing.sw` (methods, defaults, comparisons).
3. **Return-type walk robustness.**  When a function has no declared return
   type, `checker.infer_return_type` scans its body for `return` statements
   (`_collect_return_types`).  That walk only descends AST nodes and ignores
   the plain values stored in node fields (labels, strings, type lists), so
   inference works for nested control flow and does not crash on a body whose
   fields are not nodes.  Codegen relies on it to emit the dynamic return type
   for such functions.
4. **Native modules.**  The `Dui` binding is wired through `modules.py`
   (`NATIVE_MODULES`), `native_dui.py` (`DUI_FUNCS`), `checker.infer_native_call`,
   `codegen_c.native_call_code` and `cli.NativeLink`; see
   [Native modules](#native-modules).  Nothing in a `.sw` file mentions C —
   that is the rule the mechanism exists to keep.

## Add a native module

The recipe is mechanical; `Dui` is the worked example.

1. **The C side.**  Write a small C ABI over the library you want (`native/` in
   this repository): opaque handles or plain values only, plain function
   pointers for callbacks (`void (*cb)(int64_t user)`), no C++ types at the
   boundary, and a `last_error` function if you want the shim to report
   failures.  Install it as a shared library with a C ABI header.
2. **The C shim.**  Add `runtime/<name>_module.h`/`.c` (mirror
   `runtime/swimdui_module.h`/`runtime/swimdui.c`): one
   `SwimValue <name>_sw_<fn>(SwimValue...)` per Swift function, converting
   `SwimValue` ↔ C values and wrapping closures in cells with a trampoline.
   Report errors from the library by printing `"<name>: <where>: <error>"` to
   stderr.
3. **The table.**  Add `src/swimc/native_<name>.py` with the `MODULE_NAME`,
   `SHIM_HEADER`, `SHIM_SOURCE`, `LIBRARY_NAME`, `LIBRARY_DIR_ENV`,
   `ABI_INCLUDE_DIR` and `DUI_FUNCS`-style table.  Mirror the kinds in the
   checker's `NATIVE_KINDS`/`NATIVE_RESULTS`.
4. **The compiler.**  `modules.NATIVE_MODULES["<Name>"] = {"shim": "<name>",
   "library": "<name>"}`; teach `checker.infer_native_call` and
   `codegen_c.native_call_code` about the module (or generalise the `Dui`
   special case into a table-driven path — the data structures are already
   shaped that way); extend `cli.NativeLink` with the shim sources, include
   dirs, link flags and rpath for the library.
5. **The build.**  Add a `scripts/build-<name>.sh` / Makefile target, and
   decide where the library is found at run time (an env var, next to the
   executable, or an rpath).
6. **Test it** at both levels: a C smoke program against the ABI, and a `.sw`
   program against the module (the `tests/native/` and `tests/binding/` pair for
   `Dui` is the model).
7. **Document it**: a `docs/<name>.md` reference in the shape of
   [dui.md](dui.md), plus the table row in
   [internals.md](internals.md#native-modules).

Keeping the table in `native_dui.py`, the shim header and the shim source in
sync is the one invariant: the checker and the emitter both trust the table.

## The SwiftUI-shaped view layer

`examples/ui/SwimUI.sw` is not part of the compiler or the binding: it is an
ordinary Swim module (found through `SWIM_PATH`) that wraps the raw `Dui`
functions in value-typed views, `State` objects and modifiers, and runs the
application with `WindowGroup`/`launch`.  Because it is an ordinary module it
gets the compiler's full checking, and because it is compiled together with the
application it costs nothing extra at run time.  The layer's API and the
mapping to `Dui`/dui classes are documented in [swiftui.md](swiftui.md) and
`native/README.md`.

## Test framework

`python3 tests/run_tests.py` (also `make test`):

- `tests/cases/*.sw`: single-file language programs; stdout is compared with
  `tests/expected/<name>.out`.
- `tests/projects/<name>/main.sw`: multi-file projects; expected output is
  `tests/expected/<name>.out`.
- `tests/errors/*.sw` and `tests/errors/<name>/main.sw`: expected compile
  failures; the first line of `tests/errors/<name>.err` must appear in the
  compiler output.
- Runs in parallel (`--jobs`); `--filter` filters and `--update` regenerates
  expected output.
- Tests use `bin/Swim run` (the full compile + run pipeline) and
  `SWIM_CACHE=<tmp>/Swim-test-cache`.
- An optional `tests/cases/<name>.flags` file supplies extra compiler flags
  (for example `-D FANCY`) to that test program.

GUI/native tests:

- `tests/native/smoke.c` — the C-ABI level: links `libswimdui` directly, builds
  a window, raises a click, reads a label, snapshots.
- `tests/binding_test.py` — the end-to-end suite; it runs three programs under
  `SWIMDUI_IMAGE`/`SWIMDUI_QUIT_MS` and checks both their stdout and their PNGs:
  - `tests/binding/NativeTest.sw` — the raw `Dui` surface (window, every
    control class, attributes, reads, events, tree edits);
  - `tests/binding/SwimUITest.sw` — the `SwimUI` view layer (state changes
    re-render and patch the mounted controls; the before/after snapshots must
    differ);
  - `examples/ui/LibraryApp.sw` — the showcase demo runs, snapshots and exits.
- `make test-binding` runs it; `make check` type-checks all three programs and
  the layer itself.  `make demo-snapshot` is the manual visual check (it writes
  `build/demo.png` and exits).

## Known implementation trade-offs

- **Dynamic runtime**: the C backend does not monomorphise generics or emit
  specialised struct layouts.  Every value is a refcounted object, so generic
  functions/types work by type erasure and method dispatch by name+signature.
- **Static analysis is intentionally conservative**: `checker.py` implements
  the checks the language and the test suite require; deeply generic code and
  built-in library calls fall back to dynamic dispatch instead of being
  statically verified.  The C backend is the final source of truth.
- **Exception unwinding and cleanup**: `setjmp`/`longjmp` cannot run C cleanup
  handlers, so `defer` blocks are executed by the runtime while unwinding, but
  temporaries in the unwound C frames are not released.
- **Copy-on-store**: value types are deep-copied on every store.  This keeps
  Swift value semantics correct without COW bookkeeping, at the cost of copies
  when large arrays/structs are passed around by value.
- **Top-level variable types** must be inferable from their initializer,
  otherwise an explicit annotation is required.
- **Dict/set iteration order** is insertion order (not guaranteed by the
  language); tests sort before printing when order matters.
- **Integer overflow** follows C semantics; `%` is the C remainder operator and
  integer `/` truncates toward zero.
- **Multi-file modules are merged into a single translation unit**, so
  declarations share one flat namespace (duplicate names across files are
  compile errors).  The view layer follows the same rule: everything
  `import SwimUI` provides is in one file.
- **GUI programs are single-threaded by contract**: the binding and the dui
  event loop assume all UI calls come from the thread that called `duiRun`.

## License

This project is released under the MIT License (see `LICENSE`) and is an
independent implementation: it uses no code from the official Swift repository
or the Swift standard library.
