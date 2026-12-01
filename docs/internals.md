# SwimUI implementation notes

This document is for developers who want to modify the Swim compiler, the
native `Dui` binding, or the SwiftUI-shaped view layer.

SwimUI has three parts, and the language part is a **single self-hosted
compiler**: the toolchain is [`src/swim/`](../src/swim), written in Swim, and
it implements the whole language, the `@extern`/`.link` foreign-function support
and the toolchain commands.  It is built from source by the hand-written C seed
compiler in [`cseed/`](../cseed), which compiles `src/swim/main.sw` into stage 1
and nothing else; stage 1 then compiles itself into stage 2, and the two stages
emit byte-identical C.  There is no second compiler and no scripting runtime in
the chain.  See [bootstrap.md](bootstrap.md) for the chain and the fixed point,
and [cseed.md](cseed.md) for the seed and its limits.

| Part | Where | What it is |
| --- | --- | --- |
| The language | `src/swim/`, `cseed/`, `runtime/`, `bin/Swim`, `bin\Swim.cmd` | **Swim**: Swift syntax compiled directly to C (atomic ARC; no GC, no intermediate language). |
| The native binding | `native/`, `runtime/swimdui.c` | `libswimdui`, a flat C ABI (`native/include/swimdui.h`) over [dui](https://github.com/rhett-lee/dui)/Skia, exposed to Swim as the `Dui` module. |
| The view layer | `examples/ui/SwimUI.sw` | A regular Swim module that wraps `Dui` in SwiftUI-shaped views (`Text`, `Button`, `VStack`, `State`, …).  It is documented in [swiftui.md](swiftui.md). |

The language reference is [swim.md](swim.md) / [language.md](language.md), the
raw binding reference is [dui.md](dui.md), and the platform matrix is
[platforms.md](platforms.md).

## Compilation pipeline

```
bin/Swim, bin\Swim.cmd           the launchers: exec build/cseed-stage1/swim[.exe]
  │
src/swim/cli.sw                  : run / build / check / emit / deps / version
  ├─ modules.sw   : import resolution → multi-file project (dependency order,
  │                 merged AST, line offsets), .link sidecars recorded
  ├─ lexer.sw     : source → token stream (with string interpolation parts)
  ├─ parser.sw    : token stream → AST (ast.sw)
  ├─ types.sw     : AST → Registry (types/members/functions/aliases/extensions)
  ├─ checker.sw   : static semantic checks / diagnostics
  ├─ codegen.sw   : Registry + AST → C source + type metadata + line mapping
  └─ C compiler   : C source + runtime/swimrt*.c (+ the C sources a module's
                    .link names, e.g. runtime/swimdui.c) → native executable,
                    linked with the libraries its .link names (-lswimdui);
                    cc/clang/gcc on POSIX, cl.exe (MSVC) on Windows
```

Entry point: `bin/Swim` (POSIX `sh`) or `bin\Swim.cmd` (Windows CMD) →
`build/cseed-stage1/swim[.exe]` (bootstrapped by `scripts/bootstrap-from-c.sh`
or `scripts\bootstrap-from-c.ps1` when missing) → `src/swim/main.sw`.

The compiler is written in Swim and bootstrapped by the C seed in `cseed/`
(POSIX `make bootstrap`, Windows `scripts\bootstrap-from-c.ps1`: the platform C
compiler → `cseed` → stage 1 → stage 2, fixed point).  The seed mirrors the
same pipeline in C (`cseed/src/*.c`) but only has to compile
`src/swim/*.sw`: it has no static checker, no `@extern`/`.link` support and no
product CLI.  When you change the language, change `src/swim/` and mirror it in
`cseed/src/`; `make cseed-diff` / `tests\bootstrap\cseed_diff.ps1` keeps the
front ends equal and `make bootstrap` / `scripts\bootstrap-from-c.ps1` keeps
the emitted-C fixed point sound
(see [bootstrap.md](bootstrap.md#5-what-to-do-when-changing-the-language)).

### The host platform layer and MSVC-compatible C

The compiler, the runtime and the generated C are portable C11, but they are
not POSIX-only: a small platform layer and a set of MSVC compatibility macros
are what make the same pipeline build with `cc`, `clang`, `gcc` and `cl.exe`.

- **Host layer** — `cseed/src/proc.c` (and the seed's `main.c`/`modules.c`) and
  `runtime/swimrt_system.c` hold the only host-specific code: files,
  directories, environment, cwd, temp paths and subprocesses.  POSIX uses
  `fork`/`exec`, `realpath`, `mkstemp`; Win32 uses `CreateProcessA` (CRT-
  compatible argument quoting, inherited or redirected stdio),
  `GetFullPathNameA` and temp files.  Path separators, drive letters and the
  Windows `SWIM_PATH` separator (`;`) are handled there, not in the compiler
  proper.  Host OS/arch detection is compile-time (`_WIN32`, `_MSC_VER`,
  `__APPLE__`, …), never `uname(2)`.
- **Environment** — `SWIM_CC` selects the C compiler on every platform
  (`cc` by default, `cl` in `bin\Swim.cmd`); `SWIM_RUNTIME` points at
  `runtime/` (`bin/Swim`/`bin\Swim.cmd` pin it); `SWIM_PATH` is `:`-separated
  on POSIX and `;`-separated on Windows.
- **No MSVC-incompatible constructs in emitted C** — no compound literals
  `(T[]){…}`, no designated initializers `.field = …`, no
  `__attribute__((cleanup))` and no `<stdatomic.h>`:
  - call sites use the variadic wrappers from `runtime/swimrt.h` — for example
    `SwimCallGlobalVN`, `SwimCallMethodVN`, `SwimConstructVN`,
    `SwimSubscriptGetVN`, `SwimArrayFromVN` — which build the fixed
    `SwimValue args[]` internally from a `va_list` (the old emitted
    `(SwimValue[]){…}` arrays are gone);
  - struct/type descriptors use positional initializers in declaration order
    (the registry's insertion order is what makes the output deterministic);
  - cleanup is attribute-based on GCC/Clang and explicit on MSVC:
    `SWIM_TEMP(v)`/`SWIM_FRAME_TEMP(v)`/`SWIM_ITER_TEMP(v)`/`SWIM_TRYFRAME(v)`
    expand their `SWIM_CLEANUP(...)` attribute only where the compiler supports
    it, and the codegen emits `SWIM_TEMP_CLEANUP`/`SWIM_FRAME_CLEANUP`/
    `SWIM_ITER_CLEANUP` before early returns and loop exits plus
    `SWIM_SCOPE_CLEANUP`/`SWIM_TRY_CLEANUP` at scope exits (all of these are
    no-ops on GCC/Clang, where the attributes do the work);
  - ARC atomics go through `SWIM_ATOMIC_*`: `_Atomic`/C11 atomics on POSIX,
    `_Interlocked*64` (`<intrin.h>`) on `_MSC_VER`.
- **Fixed point, per platform** — stage 1 and stage 2 on the same platform must
  emit identical C.  The POSIX scripts `cmp` the text; the PowerShell scripts
  compare SHA256 hashes.  Windows `emit` writes CRLF line endings, so
  cross-platform comparisons normalise line endings rather than comparing raw
  bytes.
- **Drivers** — POSIX: `bin/Swim`, `scripts/bootstrap-from-c.sh`,
  `scripts/build-native.sh`, `scripts/run-demo.sh`, `install.sh`,
  `tests/run_tests.sh`, `tests/binding_test.sh`,
  `tests/bootstrap/cseed_*_diff.sh`, the `Makefile`.  Windows:
  `bin\Swim.cmd`, `scripts\bootstrap-from-c.ps1`, `scripts\build-native.ps1`,
  `scripts\run-demo.ps1`, `install.ps1`, `tests\run_tests.ps1`,
  `tests\binding_test.ps1`, `tests\bootstrap\cseed_diff.ps1` (PowerShell 5.1 +
  CMD; no MinGW/LLVM requirement).

### 1. Lexer (`src/swim/lexer.sw`, `src/swim/token.sw`)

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
- `preprocess` (in `lexer.sw`) evaluates `#if`/`#elseif`/`#else`/`#endif` before
  tokenizing and replaces `#available(...)`/`#unavailable(...)` with a boolean.
  Inactive lines are replaced with empty lines so line numbers (and error
  mapping) are unchanged.  Compile-time flags are set with
  `set_defines([...])` from the CLI `-D` options; built-in conditions are
  `SWIM`, `swift(...)`, `compiler(...)`, `os(...)`, `arch(...)` and
  `canImport(...)`.

### 1.5 Module loading (`src/swim/modules.sw`)

- `load_project(entry)` starts at the entry file and resolves every `import`:
  - built-in module names (`Foundation`, `Swift`, `Math`, ...) → no-op;
  - retired GUI-module names (`RETIRED_NATIVE_MODULES`) → a compile error that
    points at `import Dui`;
  - otherwise search for `<Name>.sw` or `<Name>/main.sw` in "importing file
    directory → entry file directory → cwd → `SWIM_PATH`";
  - report an error listing the search locations when not found.  The view
    layer and the raw module are Swim modules like any other:
    `examples/ui/Dui.sw` and `examples/ui/SwimUI.sw` are found through
    `SWIM_PATH=$PWD/examples/ui`, which the `Makefile`, the test runner and
    `scripts/run-demo.sh` / `scripts\run-demo.ps1` set.
  - a module that declares `@extern` functions must have a `<Module>.link`
    sidecar; `collect_link` requires it and records the parsed
    [`LinkSpec`](#extern-declarations-and-link-specifications).
- Dependencies are collected in post-order (dependencies before dependents);
  each file is loaded once.  Import cycles are cut by first-visit order.
- Merging concatenates each file's `top_items` and rewrites every AST node's
  `line` with the file's line offset.  A `line_owner` table (composed line →
  real file + line) is built for diagnostics.
- Validation: duplicate types/global variables/same-signature functions across
  files are errors; only the entry file may declare `@main`.
- `Project` stores file order, the merged AST, `line_owner`, per-file source
  text, the import graph and `links` (the link specs of every imported module,
  deduplicated, in import order).  `Swim deps` uses this information directly.

### 2. Parser (`src/swim/parser.sw`)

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

### 3. Type system and symbol tables (`src/swim/types.sw`)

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

### 4. Static checking (`src/swim/checker.sw`) and the C backend (`src/swim/codegen.sw`)

- `checker.sw` performs the front-end's static semantics on the AST built by
  the parser and the symbol tables from `types.sw`.  It emits nothing.  It
  reports mutability errors (assignment to `let` constants,
  `let` properties, static `let`s and read-only subscripts), unknown members on
  user types and built-in values, implicit conversion failures, missing
  arguments, invalid enum cases, misplaced `fallthrough`, `guard` blocks that
  do not exit, non-`nil` returns from failable initializers, user-defined
  assignment operators, retired native-module references and similar errors.
  `@extern` calls are checked like any other free function, from the
  declaration (see below).  Diagnostics carry
  composed line numbers so the CLI maps them back to the originating module
  file.
- `codegen.sw` is the **direct C backend** and the only code generator.  It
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
- **Dispatch**: method calls become `SwimCallMethodVN(recv, "name", "labels",
  argc, …)` (and globals `SwimCallGlobalVN`, constructors `SwimConstructVN`,
  and so on); the `*VN` wrappers build the `SwimValue[]` argument array
  internally, because MSVC has no compound literals.  The runtime matches
  signature by name/labels/arity/argument types, fills defaults, binds inout
  cells and invokes a uniform `SwimValue (*)(SwimFrame*, int, SwimValue*)`
  function.
- **Type descriptors** are emitted with forward declarations, then one
  `__swim_register()` registers every method, initializer, property,
  subscript, operator, enum case and `deinit`.
- **Statements** lower to runtime iteration, pattern predicates, `setjmp`
  exception frames, `defer` scopes and `goto`-based break/continue.
- **ARC**: temporaries are released at statement boundaries; frames and
  closures own their references.  On GCC/Clang the `SWIM_TEMP`/`SWIM_FRAME_TEMP`/
  `SWIM_ITER_TEMP`/`SWIM_TRYFRAME` declarations carry the `cleanup` attribute;
  on MSVC (`_MSC_VER`) the attribute is empty and the codegen emits explicit
  `SWIM_TEMP_CLEANUP`/`SWIM_FRAME_CLEANUP`/`SWIM_ITER_CLEANUP` calls before
  returns and loop exits plus `SWIM_SCOPE_CLEANUP`/`SWIM_TRY_CLEANUP` at scope
  exits (all no-ops under GCC/Clang).  Weak/unowned holders register with their
  target's weak list; `deinit` runs derived-first after the refcount reaches
  zero.
- **Errors**: C compiler diagnostics are mapped back through `line_map`.

### 5. Compiler CLI (`src/swim/cli.sw`)

- Subcommands `run/build/check/emit/deps/new/test/version`; plain
  `Swim file.sw` is equivalent to `run`.
- Generated files and binaries are cached in the system temp directory under
  `Swim-build-cache/src-<hash>` (override with `SWIM_CACHE` / `--cache-dir`).
  The cache key includes the paths and sources of **all** project modules, the
  compiler version, the runtime source hash, the `.link` files and their extra
  sources plus the headers of their include directories, C compiler flags and
  the memory-management mode.
- `deps` reuses `modules.sw`'s `Project` to print the import graph and dependency
  execution order.
- C compiler subprocess for a console program, POSIX: `cc -std=c11 -O2 -w
  -I runtime <generated.c> runtime/swimrt_core.c runtime/swimrt_collections.c
  runtime/swimrt_call.c runtime/swimrt_builtin.c runtime/swimrt_error.c
  runtime/swimrt_system.c -o <binary> -lm`.  Windows uses MSVC through the
  same code path (`SWIM_CC=cl`): `cl /nologo /std:c11 /O2
  /D_CRT_SECURE_NO_WARNINGS /I runtime <generated.c> runtime\swimrt_*.c
  /Fe:<binary>.exe`, without the POSIX `-std`/`-lm` flags.  For every module
  with a `.link` sidecar (e.g. `Dui`), `LinkContext` adds its `include` dirs as
  `-I`, its `source` files to the command, and its `library`/`library_dir` as
  `-L <dir> -l<name>` plus `-Wl,-rpath,<dir>` on POSIX (on Windows:
  `/LIBPATH:<dir> <name>.lib`; the DLL is a run-time concern); those files also
  participate in the cache key.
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
  are released by `__attribute__((cleanup))` on normal control flow under
  GCC/Clang; under MSVC the codegen emits the explicit
  `SWIM_FRAME_CLEANUP`/`SWIM_TEMP_CLEANUP`/`SWIM_SCOPE_CLEANUP` calls described
  above.  Exception unwinding uses `setjmp`/`longjmp` (C cleanups cannot run
  during a longjmp); the runtime runs pending `defer` blocks explicitly while
  unwinding, but temporaries in unwound C frames are not released.

## Extern declarations and link specifications

A `.sw` module binds a C library with bodyless `@extern` declarations; a
sidecar `<Module>.link` next to it says how the C side is compiled and linked.
There is no table of "native modules" in the compiler: `Dui` is the worked
example, and it is ordinary Swim source.

```
 examples/ui/Dui.sw        @extern("swimdui_sw_create") func duiCreate(...)
 examples/ui/Dui.link      source = ../../runtime/swimdui.c
                           include = ../../native/include
                           library = swimdui, library_dir = ../../build/native
   │
 src/swim/parser.sw        attribute → "extern(\"c_symbol\")" on the FuncDecl
 src/swim/types.sw         FuncInfo.extern_symbol + the declaration rules
 src/swim/checker.sw       the declaration is type-checked like any other
                           function; calls resolve labels/types normally
 src/swim/codegen.sw       emits `extern SwimValue c_symbol(SwimValue, ...);`
                           and a direct call `c_symbol(args...)`
 src/swim/modules.sw       requires/parses the module's .link → Project.links
 src/swim/cli.sw           LinkContext: -I, extra C sources, -L, -l, rpath on
                           POSIX (DLL + import library on Windows), and the
                           link files take part in the build cache key
   │
 runtime/swimdui.c        the C shim: SwimValue ↔ the typed C ABI
 libswimdui               native/ — implemented over dui/Skia
```

The compiler is the only implementation of these rules.  The C seed in
`cseed/` does not implement `@extern` or `.link`: its only job is to compile
`src/swim/*.sw` into stage 1, and the compiler sources use no `@extern`.
Programs that bind a C library (including the whole `Dui`/SwimUI stack) are
therefore always built by `bin/Swim` / `bin\Swim.cmd`, i.e. by the compiler.  See
[bootstrap.md](bootstrap.md#3-the-seeds-role-and-limitations).

### The declaration

```swift
@extern("swimdui_sw_window")
func duiWindow(title: String, width: Int, height: Int, background: Int,
               decorations: Int, onClosed: () -> Void) -> Int
```

- Only style-shaped checks that are expressible in a declaration are allowed:
  it must be a top-level function, have no body, no generics, no default
  parameter values, no variadic parameters and no `inout` parameters; extern
  names cannot be overloaded and one C symbol cannot be bound twice.
- The attribute is stored in the AST as `extern("<symbol>")` (`ast.sw`'s
  `extern_symbol` reads it back); the parser writes that spelling and the
  registry records the symbol on `FuncInfo.extern_symbol`.
- **The ABI is the runtime value ABI.**  Every parameter and the result cross
  the boundary as a `SwimValue`, so codegen can emit one prototype per
  declaration (`extern SwimValue <symbol>(SwimValue, ...);`) and a direct call
  with the argument expressions reordered by label.  Adapting those dynamic
  values to a typed C ABI is the job of the C shim (below); a library whose ABI
  is not already `SwimValue`-shaped needs such a shim, exactly like the other
  dui bindings need a binding layer.
- Being ordinary declarations, `@extern` functions take part in normal
  checking: labels, argument types, return types and `let x = duiWindow(...)`
  inference all come from the declaration (`duiWindow(width: 390.0)` is an
  error).  A call without `import Dui` is a call to an unresolved free function,
  which the language compiles as a dynamic call; it then fails at run time
  (`unknown function 'duiLog'`) instead of at compile time.

### The `.link` sidecar

```
# examples/ui/Dui.link; paths are relative to this file
source     = ../../runtime/swimdui.c     # compiled into the program
include    = ../../native/include        # extra -I
library    = swimdui                     # -l / swimdui.lib
library_dir = ../../build/native         # -L; the rpath on POSIX, the DLL dir on Windows
library_dir_env = SWIMDUI_LIB_DIR        # environment override for library_dir
# rpath = ...                            # extra rpath (POSIX only)
```

- Lines are `key = value`, `#` starts a comment, keys may repeat
  (`source`/`include`/`library`/`library_dir`/`rpath`).
- `library_dir_env` lets a checkout point the *link* at another build without
  editing the file: `SWIMDUI_LIB_DIR` overrides the directory and the rpath
  (the tests and `run-demo.sh` / `run-demo.ps1` use it).
- The loader (`modules.sw`) parses a module's sidecar when that module is
  imported and a `@extern` declaration is present; a missing sidecar is a
  compile error pointing at the declaration.  Every spec is merged into
  `Project.links`; the CLI turns them into flags and hashes the `.link` files,
  the extra sources and the headers of the include directories into the build
  cache key (changing the shim rebuilds the program).
- Resources remain a *run-time* concern (`SWIMDUI_RESOURCE_DIR`).  On POSIX
  the rpath means the executable finds `libswimdui.dylib`/`.so` without
  `LD_LIBRARY_PATH`/`DYLD_LIBRARY_PATH`; on Windows `swimdui.dll` must be next
  to the executable or on `PATH` (the import library only resolves the link).

### The `Dui` module and its shim

`examples/ui/Dui.sw` declares the 38 raw functions (application, window, tree,
attributes, reads, events); `Dui.link` adds `runtime/swimdui.c` and
`native/include` and links `libswimdui`.

The generated program is untyped (`SwimValue`), the binding's ABI
(`native/include/swimdui.h`) is typed, so `runtime/swimdui.c` is the adapter
(declared in `runtime/swimdui_module.h`):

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

Adding a function is now two coordinated edits, one per side: a declaration in
`Dui.sw` and its `SwimValue` implementation in `runtime/swimdui.c` (which must
agree with the typed ABI in `native/include/swimdui.h`).  The compiler does not
need to change.

### Bind a new C library

1. **The C side.**  A small C ABI over the library (`native/` is the model):
   opaque handles or plain values only, plain function pointers for callbacks,
   no C++ types at the boundary, plus a `last_error` function if you want
   failures reported.
2. **The shim.**  A `runtime/<name>_module.h`/`.c` pair with one
   `SwimValue <name>_sw_<fn>(SwimValue ...)` per Swim function, doing the
   conversion the shim above does.  This is compiled into the program by the
   `.link` file.
3. **The declarations.**  `examples/ui/<Name>.sw` (or any directory on
   `SWIM_PATH`) with one `@extern("<c_symbol>")` declaration per function, plus
   `<Name>.link` naming the shim source, the include directories, the library,
   its directory and (POSIX) the rpath.  On Windows the same link spec names
   the import library's directory; the `swimdui.dll` itself must be findable at
   run time (next to the executable or on `PATH`).
4. **Test it** at both levels: a C smoke program against the ABI
   (`tests/native/smoke.c`) and a `.sw` program against the module
   (`tests/binding/`, `tests/extern/` for a minimal one).
5. **Document it** with a reference in the shape of [dui.md](dui.md).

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
exists in its installed `duiConfig.cmake` — the same trade the other dui
bindings make.

The build is one CMake project for all four platforms; `DUI_PREFIX` (default
`../.dui-prefix`, also from the environment) finds `dui::dui`.  On UNIX outside
Apple the project recreates the pkg-config imported targets dui's config refers
to (EGL/GLES/EGL, Wayland, xkbcommon, X11, …) before `find_package(dui)`, so an
X11 or Wayland install resolves; `-DSWIMDUI_WAYLAND=ON` mirrors a Wayland-built
dui into consumers (`DUI_WAYLAND=1`).  On Windows the target adds `NOMINMAX`
and `WIN32_LEAN_AND_MEAN`, builds `swimdui.dll` plus its import library
(`swimdui.lib`), and `native/include/swimdui.h` switches between
`__declspec(dllexport)` (with `SWIMDUI_BUILD`, defined for the DLL build) and
`__declspec(dllimport)` (consumers).  On POSIX the target is a plain
`libswimdui.dylib`/`.so` with an `SOVERSION` and macOS rpath handling, no
framework or bundle.  `scripts/build-native.sh` (POSIX) and
`scripts\build-native.ps1` (Windows) are thin wrappers over these two CMake
commands; `make native` is the POSIX entry point.  `native/CMakeLists.txt`
stages dui's theme resources into `build/native/resources/`, which is what
`SWIMDUI_RESOURCE_DIR` points at in the tests and demos.

Linking follows the platform split described in
[Extern declarations and link specifications](#extern-declarations-and-link-specifications):
on POSIX `Dui.link` supplies `-L` + `-lswimdui` + the rpath, on Windows the
import library is linked and `swimdui.dll` is resolved at run time (next to the
executable or on `PATH`).  `SWIMDUI_LIB_DIR` overrides the link directory on
both.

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

1. **A global read inside a method.**  `codegen.sw`'s `expr_code` resolves an
   identifier that is not a local/parameter *first* as a global
   (`lookup_global`, emitting `SwimGlobalGet`) and only then falls back to a
   member access on `self`.  Without that order an unqualified top-level `let`
   read inside a method became `SwimGetMember(self, ...)` and evaluated to nil.
   Regression test: `tests/cases/46_global_in_method.sw`.
2. **Enum-case argument typing.**  A bare `.case` is only meaningful once the
   expected type is known, and the runtime's `SwimEnumCaseAny` fallback picks
   the wrong enum when a case name is shared (`.center` exists on four of the
   layer's enums).  The compiler therefore gives expressions their expected
   type wherever a static type exists:
   - free-function call sites: `arg_expectations` (codegen.sw) returns the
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
   tests: `tests/cases/47_enum_case_argument.sw` (free-function call sites) and
   `tests/cases/48_enum_case_typing.sw` (methods, defaults, comparisons).
3. **Return-type walk robustness.**  When a function has no declared return
   type, `checker.sw`'s `infer_return_type` scans its body for `return` statements
   (`_collect_return_nodes`).  That walk only descends AST nodes and ignores
   the plain values stored in node fields (labels, strings, type lists), so
   inference works for nested control flow and does not crash on a body whose
   fields are not nodes.  Codegen relies on it to emit the dynamic return type
   for such functions.
4. **`@extern` and `.link`.**  The `Dui` binding is wired through the
   declarations in `examples/ui/Dui.sw`, the link spec in `Dui.link`,
   `types.sw` (declaration rules and `FuncInfo.extern_symbol`),
   `codegen.sw` (`collect_extern_func`/`extern_call_code`), `modules.sw`
   (`LinkSpec`, `collect_link`) and `cli.sw` (`LinkContext`); see
   [Extern declarations and link specifications](#extern-declarations-and-link-specifications).
   The compiler contains no Dui-specific code — nothing in a `.sw` file mentions
   C, and adding a function is editing `Dui.sw` plus the C shim.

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

The language suite is POSIX shell — `tests/run_tests.sh` (also `make test`,
`89/89` passing) — with a PowerShell 5.1 twin (`tests\run_tests.ps1`) that runs
the same cases, projects, flags files and expected output on Windows:

- `tests/cases/*.sw`: single-file language programs; stdout is compared with
  `tests/expected/<name>.out`.  An optional `tests/cases/<name>.flags` file
  supplies extra compiler flags to that program (for example `-D FANCY`).
- `tests/projects/<name>/main.sw`: multi-file projects; expected output is
  `tests/expected/<name>.out`.
- `tests/extern/<name>/main.sw`: multi-file projects whose module binds a C
  function (`@extern` + `<Module>.link` + the C file); expected output is
  `tests/expected/<name>.out`.
- `tests/errors/*.sw` and `tests/errors/<name>/main.sw`: expected compile
  failures; the first line of `tests/errors/<name>.err` must appear in the
  compiler output.
- `--filter TEXT` selects cases, `--verbose` prints each result, and
  `SWIM_BIN=<compiler>` runs the suite against another compiler binary
  (`SWIM_BIN=build/cseed-stage1/swim sh tests/run_tests.sh` for a bootstrap
  check).  The script drives `bin/Swim` (the full compile + run pipeline) and
  uses `SWIM_CACHE=<tmp>/Swim-test-cache`.  On Windows the same knobs are
  `-Filter`, `-Verbose` and `-Swim`/`SWIM_BIN`, and the runner drives
  `bin\Swim.cmd`.

GUI/native tests (`make test-binding`, 14 checks; `tests\binding_test.ps1` on
Windows):

- `tests/native/smoke.c` — the C-ABI level: links `libswimdui` directly, builds
  a window, raises a click, reads a label, snapshots.
- `tests/binding_test.sh` — the end-to-end suite; it runs three programs under
  `SWIMDUI_IMAGE`/`SWIMDUI_QUIT_MS` and checks both their stdout and their PNGs:
  - `tests/binding/NativeTest.sw` — the raw `Dui` surface (window, every
    control class, attributes, reads, events, tree edits);
  - `tests/binding/SwimUITest.sw` — the `SwimUI` view layer (state changes
    re-render and patch the mounted controls; the before/after snapshots must
    differ);
  - `examples/ui/LibraryApp.sw` — the showcase demo runs, snapshots and exits.
- `make check` type-checks all three programs and the layer itself.
  `make demo-snapshot` is the manual visual check (it writes `build/demo.png`
  and exits).

Bootstrap tests:

- `tests/bootstrap/cseed_*_diff.sh` — the C seed's differential harnesses.
  `cseed_lexer_diff.sh` compares `cseed lexdump` with the compiler's lexer dump,
  `cseed_parser_diff.sh` compares `cseed astdump` with the parser dump, and
  `cseed_codegen_diff.sh` checks the seed contract: the seed emits C for every
  `src/swim/*.sw`, stage 1 and stage 2 emit too, and stage 1's C equals stage 2's
  byte for byte (the seed's own generator is a newer implementation, so it is
  not diffed against the fork's generator).  The corpus is the examples, the
  console programs, the test cases, the multi-file projects and
  `src/swim/*.sw`; `make cseed-diff` runs all of them.  On Windows
  `tests\bootstrap\cseed_diff.ps1` is the single harness — the same three
  comparisons (tokens, AST dumps, and the seed contract/fixed point) with
  SHA256 where bytes are compared — and `scripts\bootstrap-from-c.ps1` runs the
  bootstrap itself.
- `make bootstrap` rebuilds the compiler with the C seed, runs the language
  suite against stage 1, compiles stage 1 with itself and verifies the
  emitted-C fixed point for every self-host source.

## Known implementation trade-offs

- **Dynamic runtime**: the C backend does not monomorphise generics or emit
  specialised struct layouts.  Every value is a refcounted object, so generic
  functions/types work by type erasure and method dispatch by name+signature.
- **Static analysis is intentionally conservative**: `checker.sw` implements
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
