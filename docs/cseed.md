# The C bootstrap seed compiler (`cseed`)

SwimUI's compiler is written in Swim (`src/swim/`).  To build it from source
there must be a first compiler that can run without one; that is the
**hand-written C seed compiler** in `cseed/` (~15k lines of C11, no
dependencies).  With it, the build chain needs only a C compiler:

```
C compiler (cc/cl) + cseed/src/*.c ────────► build/cseed/cseed        (the C seed compiler)
                                    │  compiles src/swim/main.sw
                                    ▼
                             build/cseed-stage1/swim   (the compiler, in Swim)
                                    │  compiles itself
                                    ▼
                             build/cseed-stage2/swim  ==  stage 1 (fixed point)
```

There is no scripting runtime anywhere: the seed is C, the compiler is Swim,
the runtime is C, and the harnesses are POSIX shell or PowerShell plus the
native binaries.  See [bootstrap.md](bootstrap.md) for the chain as a whole.

## Status

**Complete and verified.**  [`scripts/bootstrap-from-c.sh`](../scripts/bootstrap-from-c.sh)
(POSIX) and [`scripts\bootstrap-from-c.ps1`](../scripts/bootstrap-from-c.ps1)
(Windows, MSVC) run the same five steps:

1. builds `cseed` with the system C compiler (`make cseed` on POSIX; the
   PowerShell script runs `cl` directly, or falls back to `clang`/`cc`/`gcc`);
2. compiles `src/swim/main.sw` into stage 1
   (`build/cseed-stage1/swim[.exe]`);
3. runs the full language suite against stage 1
   (`SWIM_BIN=build/cseed-stage1/swim sh tests/run_tests.sh` on POSIX,
   `tests\run_tests.ps1 -Swim build\cseed-stage1\swim.exe` on Windows; `89/89`
   passing);
4. compiles stage 1 with itself into stage 2
   (`build/cseed-stage2/swim[.exe]`);
5. verifies that the two stages emit **byte-identical C** for every
   `src/swim/*.sw` (18 sources) — `cmp` on POSIX, SHA256 on Windows.

The C seed is differentially verified against the compiler, both sides native
(`make cseed-diff`): token streams and AST dumps must match byte for byte.  For
the generated C the checked contract is the bootstrap itself — the seed compiles
every `src/swim/*.sw` and the two self-hosted stages reach the emitted-C fixed
point.  The seed and the self-hosted backend are two implementations of the
multi-platform generator (the seed in C, the compiler in `src/swim/codegen.sw`),
and the compiler additionally carries SwimUI's layer-facing semantics
(expected-type propagation, `@extern` calls, ...), so their emitted C differs in
known ways and is not compared byte for byte.  `@extern` declarations and
`.link` sidecars are **not** part of the seed; they exist only in the
self-hosted compiler (see [Scope](#scope-what-the-seed-must-do)).

## Scope (what the seed must do)

The seed only has to compile **the compiler's own sources** (`src/swim/*.sw`),
not arbitrary user programs:

- front end: lexer (string interpolation, multiline strings, `#if`
  preprocessing), parser (the full grammar used by `src/swim/`), module loading
  (`import` resolution + merge);
- semantic model: the registry (types, fields, methods, initializers, computed
  properties, subscripts, enum cases, protocols, extensions, global
  functions/variables, operators) and the type resolution the C backend needs;
- **C backend: byte-identical output to the compiler's backend** for the corpus
  and the self-host sources — this is the acceptance oracle and makes
  verification trivial;
- minimal CLI: `cseed emit <file.sw>` (print generated C), `cseed build
  <file.sw> -o <out>` (invoke the C compiler with `runtime/swimrt_*.c` to
  produce the executable), and the `lexdump`/`astdump`/`typedump` differential
  dumpers.

Not required in the seed: the static checker (valid input only; the
self-hosted compiler implements it), `@extern` declarations and `.link`
sidecars, the build cache, `run`/`test`/`new`/`deps` commands and diagnostic
snippets.

**The `@extern` boundary is the sharp edge of that scope.**  A `.sw` file that
binds a C library (the whole `Dui`/SwimUI stack, `tests/extern`, any user
binding) is compiled by the compiler only: the seed neither parses the
declarations' link spec nor emits the link step.  That is not a limitation in
practice, because the seed only ever compiles `src/swim/*.sw`, and the compiler
sources use no `@extern`.  Programs are always built by `bin/Swim`, i.e. by
stage 1.

## Layout

```
cseed/src/
  util.h  util.c        arena allocator, vectors, interned strings, hash map
  lexer.h  lexer.c      preprocess + lexer (bytes; interpolation parts)
  ast.h  ast.c          token/AST model: generic node + schema table + dumpers
  parser.h  parser.c    recursive descent + Pratt expressions
  types.h  types.c      registry (TypeInfo/FieldInfo/FuncInfo/...) + resolution
  codegen.h  codegen.c  AST + registry -> C source
  modules.h  modules.c  import resolution / multi-file merging
  proc.h  proc.c        host platform layer (POSIX + Win32: files, processes,
                        temp paths, cwd, env)
  dump.c                canonical token/AST dumps
  main.c                CLI: lexdump / astdump / typedump / emit / build
tests/
  run_tests.sh          the POSIX language-suite runner
  run_tests.ps1         the same suite on Windows
tests/bootstrap/
  cseed_lexer_diff.sh   cseed tokens vs the compiler's lexer dump (corpus)
  cseed_parser_diff.sh  cseed AST dump vs the compiler's parser dump (corpus)
  cseed_codegen_diff.sh cseed C output vs stage 1 `emit` (byte-identical)
  cseed_diff.ps1        the Windows harness (tokens, AST dumps, seed contract + fixed point)
  lib.sh                shared harness helpers
scripts/
  bootstrap-from-c.sh   cc-built cseed -> stage 1 -> stage 2 -> fixed point
  bootstrap-from-c.ps1  the same chain with MSVC, PowerShell 5.1
```

Build: `make cseed` -> `build/cseed/cseed` (C11, no dependencies); on Windows
`build\cseed\cseed.exe` (built by `scripts\bootstrap-from-c.ps1` or the `cl`
command above).  Mapped to Make targets on POSIX (`make cseed`,
`make cseed-diff`, `make stage1`, `make stage2`, `make bootstrap`) and to the
PowerShell scripts on Windows (`scripts\bootstrap-from-c.ps1`,
`tests\bootstrap\cseed_diff.ps1`).

## Portability

The seed, the runtime and the generated C are portable C11 with a small host
platform layer; the build needs only a C compiler and the drivers are POSIX
`sh` (macOS/Linux/FreeBSD) or PowerShell 5.1/CMD (Windows).  There is no
scripting runtime, no autotools/CMake and no shell dependency in the compiler
build chain itself.

| | POSIX (macOS/Linux/FreeBSD) | Windows (MSVC) |
|---|---|---|
| seed build | `make cseed`: `cc -std=c11 -O2 ... cseed/src/*.c` | `cl /nologo /std:c11 /O2 /D_CRT_SECURE_NO_WARNINGS /I cseed\src cseed\src\*.c /Fe:build\cseed\cseed.exe` (and `scripts\bootstrap-from-c.ps1`) |
| files/processes/temp | POSIX (`fork`/`exec`, `realpath`, `mkstemp`) | Win32 (`CreateProcessA`, `GetFullPathNameA`, temp files) |
| generated program | `cc -std=c11 -O2 -I runtime <c> runtime/*.c -lm` | `cl /nologo /std:c11 /O2 /D_CRT_SECURE_NO_WARNINGS /I runtime <c> runtime\*.c` |
| host detection | compile-time (POSIX) | compile-time `_WIN32` / `_MSC_VER` |
| driver scripts | POSIX `sh` (`make`, `bootstrap-from-c.sh`, `run_tests.sh`, `cseed_*_diff.sh`) | PowerShell 5.1 + CMD (`bootstrap-from-c.ps1`, `run_tests.ps1`, `cseed_diff.ps1`, `bin\Swim.cmd`) |

- `SWIM_CC` and `SWIM_RUNTIME` are honoured on every platform.  A Windows build
  sets `SWIM_CC` to the compiler it found (`cl` by default, or the
  `clang`/`cc`/`gcc` fallback) and `SWIM_RUNTIME=<root>\runtime`;
  `bin\Swim.cmd` sets `SWIM_CC=cl` and pins `SWIM_RUNTIME` to its own checkout,
  so `Swim` works from any directory.
- MSVC requires the runtime and the emitted C to avoid compound literals,
  designated initializers, `__attribute__((cleanup))` and `<stdatomic.h>`: the
  `*VN` variadic wrappers in `runtime/swimrt.h` replace the compound-literal
  argument arrays, and atomics go through the `_Interlocked*` intrinsic shim.
- Output is byte-oriented on both platforms; a Windows test run is best driven
  through `cmd.exe` (not PowerShell text pipelines) so UTF-8 and exit codes are
  preserved — the PowerShell scripts redirect native output to files for that
  reason.
- FreeBSD uses `/bin/sh` and the base system clang `cc`, and needs no bash and
  no GNU make: when `make cseed` is unavailable (bmake lacks `$(wildcard)`)
  `scripts/bootstrap-from-c.sh` falls back to a direct `$CC` compile of
  `cseed/src/*.c`.
- The `_MSC_VER`/`_WIN32` branches in `proc.c` are code-reviewed on this
  checkout (which is tested on macOS) and compiled/run by the Windows CI job;
  see [platforms.md](platforms.md) for the per-platform picture.

## Data-model decisions (to keep C simple)

- **Arena allocation**: one bump arena per compilation; nodes are never freed
  individually.  Vectors grow geometrically; strings are length-carrying byte
  slices (interned when used as map keys); an insertion-ordered string->void*
  hash map stores the registry.
- **Generic AST node**: one `Node` with `kind` (enum), `line`, `col`, `id` and a
  small set of generic slots grouped by value shape (`strs`, `optstrs`, `bools`,
  `nodes`, `lists`, `slists`, `tlists`).  A per-kind schema table defines the
  canonical field names/order, so the AST dump matches the self-hosted parser's
  dump exactly without ~90 C structs.
- **Errors**: `die(line, col, "message")` to stderr + exit 1 for invariant
  violations; lexer/preprocessor diagnostics go through an `ErrCtx` longjmp so
  the dumpers can print `E <line> <col> <msg>` records like the self-hosted
  tools.
- **Determinism**: every map preserves insertion (declaration) order, because
  that order determines descriptor numbering and `swf_*`/`swd_*` names in the
  generated C.  The seed and the compiler must emit identical text.
- **No checker in the seed**: valid input only, like a bootstrap compiler.

## Milestones (all complete)

| # | Milestone | Acceptance |
|---|-----------|------------|
| C1 | C lexer + preprocessor + token dump | 0 token diffs over the corpus |
| C2 | C AST + parser + AST dump | 0 AST-dump diffs over the corpus |
| C3 | C registry / type model | 0 registry-dump diffs over the corpus (the registry is now covered transitively by the emitted-C diff) |
| C4 | C code generator (`cseed emit`) | byte-identical C over the corpus, including multi-file projects and `src/swim/*.sw` |
| C5 | module loader + `cseed build` + bootstrap script | stage 1 passes 89/89; stage 1 == stage 2 emitted C for all 18 sources |

## Result

```console
$ ./scripts/bootstrap-from-c.sh
== cc builds the C seed compiler (make cseed)
...
== C seed compiles src/swim/main.sw into Stage 1
Swim 0.2.0 (direct C backend, atomic ARC, MIT)
== Stage 1 test suite (SWIM_BIN=build/cseed-stage1/swim)
89/89 tests passed
== Stage 1 compiles itself into Stage 2
Swim 0.2.0 (direct C backend, atomic ARC, MIT)
== Fixed point: Stage 1 vs Stage 2 emitted C for every self-host source
  ok   stage1 == stage2  ast
  ...  (18 sources)
== Bootstrap OK: cc -> cseed -> Stage 1 -> Stage 2 fixed point (18 sources)

$ make cseed-diff
cseed_lexer_diff.sh     PASS: 0 token diffs
cseed_parser_diff.sh    PASS: 0 AST-dump diffs
cseed_codegen_diff.sh   PASS: 0 byte diffs
```

On Windows the same run looks like:

```console
PS> powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
== Seed: the C compiler builds the C seed compiler
...
== C bootstrap OK: cl -> cseed -> Stage 1 -> Stage 2 fixed point (18 sources)
PS> powershell -File tests\bootstrap\cseed_diff.ps1
Summary: ... file(s) compared, 0 with diffs
...
RESULT: PASS (lexer tokens, AST dumps, seed contract + bootstrap fixed point)
```

The build chain for Swim from source is: **C compiler (`cc`/`cl`) -> `cseed`
(this C compiler) -> stage 1 (Swim) -> stage 2 / fixed point**.  No other
language runtime is required to build or verify the compiler.

Seed size: ~15.8k lines of C (`cseed/src/*.c`, plus ~1k lines of headers):
lexer + preprocessor, AST + parser, registry/type model, C code generator,
module loader and CLI.  Verification is byte-for-byte against the compiler at
every stage.

## Limitations

- The seed does not run the static checker and has shorter diagnostics; it
  targets valid input (the compiler is the normal toolchain).
- It does not implement `@extern` declarations or `.link` sidecars; programs
  that bind a C library are built by the compiler, never by the seed.
- Windows (MSVC) support is complete in the C sources (`proc.c`) and in the
  PowerShell/CMD scripts, and the `windows-latest` CI job compiles and runs the
  whole chain; the maintainers' checkout is macOS, so it is not executed on this
  machine.  The host layer lives in `proc.c` (POSIX and Win32 implementations);
  `realpath`/`mkstemp`/`fork` are replaced by `GetFullPathNameA`/temp
  files/`CreateProcessA` on Windows.
- Unicode classification uses range tables (letters/digits/symbol blocks) that
  match the compiler's parser for the corpus; exotic code points outside the
  tables may classify differently.
- `typedump` (registry dump) is single-file; multi-file checking is covered by
  `cseed emit` vs stage 1 `emit`.
