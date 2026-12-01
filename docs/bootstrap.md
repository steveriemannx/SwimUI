# Bootstrap and self-hosting

SwimUI has **one implementation of the Swim language**: the compiler written in
Swim itself, in [`src/swim/`](../src/swim).  There is no second front end and
no scripting runtime anywhere in the toolchain.

A language whose compiler is written in itself still needs a first compiler
that can run without one.  That is [`cseed/`](../cseed): a hand-written C
compiler whose only job is to compile the compiler's own sources.  With it,
building Swim from source needs nothing but the system C compiler:

```
 C compiler (cc/cl) + cseed/src/*.c ────────► build/cseed/cseed        (the C seed compiler)
                                    │  compiles src/swim/main.sw
                                    ▼
                             build/cseed-stage1/swim   (the compiler, in Swim)
                                    │  compiles itself
                                    ▼
                             build/cseed-stage2/swim  ==  stage 1 (fixed point)
```

This document covers the chain, the fixed point, the seed's role and limits,
the commands, and what to do when you change the language.  The chain and the
seed are platform-neutral C11; the drivers come in two families — POSIX `sh`
for macOS/Linux/FreeBSD and PowerShell 5.1 + CMD for Windows/MSVC.  The seed
itself is documented in [cseed.md](cseed.md).

## 1. The chain

| Stage | What it is | POSIX (macOS/Linux/FreeBSD) | Windows (MSVC) |
|-------|------------|-----------------------------|----------------|
| **cseed** | the hand-written C seed compiler | `cc -std=c11 cseed/src/*.c` (`make cseed`) | `cl /nologo /std:c11 /O2 /D_CRT_SECURE_NO_WARNINGS /I cseed\src cseed\src\*.c /Fe:build\cseed\cseed.exe` |
| **stage 1** | the compiler in `src/swim/`, built by the seed | `cseed build src/swim/main.sw -o build/cseed-stage1/swim` | `cseed.exe build src\swim\main.sw -o build\cseed-stage1\swim.exe` |
| **stage 2** | the same compiler source, compiled by stage 1 | `build/cseed-stage1/swim build src/swim/main.sw -o build/cseed-stage2/swim` | `build\cseed-stage1\swim.exe build src\swim\main.sw -o build\cseed-stage2\swim.exe` |

`src/swim/main.sw` is the entry point; it imports the rest of the compiler
(`modules.sw`, `lexer.sw`, `parser.sw`, `ast.sw`, `types.sw`, `checker.sw`,
`codegen.sw`, `cli.sw`, …).  The first build is the binary the repository uses:
`bin/Swim` (POSIX) and `bin\Swim.cmd` (Windows) run
`build/cseed-stage1/swim[.exe]`.  The second build exists to prove that the
compiler reproduces itself.

All three stages build from the same sources on every platform.  The host
differences live in a small platform layer rather than in the pipeline:
`cseed/src/proc.c` (POSIX `fork`/`exec`, `realpath`, `mkstemp` vs Win32
`CreateProcessA`, `GetFullPathNameA`, temp files) for the seed, and
`runtime/swimrt_system.c` plus the `SWIM_ATOMIC_*`/`SWIM_*_CLEANUP` macros in
`runtime/swimrt.h` for the runtime and generated programs (C11 atomics on POSIX,
`_Interlocked*64` on MSVC).  The emitted C avoids compound literals and
designated initializers and uses the `*VN` call wrappers, so `cl.exe` compiles
the same C that `cc`/`clang`/`gcc` do.  The drivers are POSIX `sh` on
macOS/Linux/FreeBSD and PowerShell 5.1/CMD on Windows.

### The fixed point

The bootstrap is complete when the C emitted by **stage 1** and the C emitted
by **stage 2** is **byte-identical for every self-host source** — all 18
`src/swim/*.sw` files.  Once two successive stages agree on the whole compiler,
the compiler has reproduced itself, and every later stage is the same compiler.

Comparing the **emitted C** is stronger and more precise than comparing
binaries: a binary embeds build paths, timestamps and compiler build ids.
Equal C means the two stages made the same decisions on the same input, and a
mismatch can be diffed directly (`build/cseed-fp/stage1` vs
`build/cseed-fp/stage2`).  The POSIX scripts compare with `cmp`; the PowerShell
scripts compare SHA256 hashes, because Windows text pipelines re-encode output —
`emit` output is written to files by `cmd.exe` redirection so the bytes are
preserved.

## 2. Commands

POSIX (macOS/Linux/FreeBSD):

```sh
make bootstrap      # cc -> cseed -> stage 1 -> tests -> stage 2 -> fixed point
make cseed          # build the seed alone: build/cseed/cseed
make stage1         # build the compiler: build/cseed-stage1/swim
make stage2         # compile the compiler with itself: build/cseed-stage2/swim
make cseed-diff     # the seed's differential harnesses (tokens, AST, seed contract)
make test           # the language suite (sh tests/run_tests.sh)
make test-binding   # the headless Dui/SwimUI suite
make test-all       # both suites
```

Windows (x64 Developer PowerShell, MSVC on `PATH`):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
#   -SkipTests        skip the language suite (stage 2 + fixed point still run)
#   -SkipFixedPoint   skip stage 2 and the fixed point
#   -CC <compiler>    override the C compiler (default: cl.exe, else clang/cc/gcc)
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\bootstrap\cseed_diff.ps1
```

`make bootstrap` runs [`scripts/bootstrap-from-c.sh`](../scripts/bootstrap-from-c.sh),
and `scripts\bootstrap-from-c.ps1` is its Windows equivalent.  Both:

1. build `cseed` with the platform C compiler (`cc`/`clang`/`gcc`, or MSVC
   `cl.exe`) — `make cseed` on POSIX;
2. compile `src/swim/main.sw` into `build/cseed-stage1/swim[.exe]`;
3. run the full language suite against stage 1 (`SWIM_BIN=build/cseed-stage1/swim`
   on POSIX; `tests\run_tests.ps1 -Swim build\cseed-stage1\swim.exe` on Windows);
4. compile stage 1 with itself into `build/cseed-stage2/swim[.exe]`;
5. verify the fixed point: stage 1 and stage 2 emit byte-identical C for
   every `src/swim/*.sw` (18 sources).

The POSIX script honours `SWIM_CC` (default `cc`) and `SWIM_RUNTIME` (default
this checkout's `runtime/`), and takes `--skip-tests` to skip the language suite
(stage 2 and the fixed point still run); the launcher uses it because it only
needs a working compiler.  The
PowerShell script locates `cl.exe` itself (on `PATH`, or through `vswhere.exe` +
`vcvars64.bat`), falls back to `clang`/`cc`/`gcc` when MSVC is not installed,
sets `SWIM_CC`/`SWIM_RUNTIME`, and takes `-SkipTests` / `-SkipFixedPoint` (and
`-CC` to point at a specific compiler).  Running the POSIX script without `make`
is the same thing:

```sh
sh scripts/bootstrap-from-c.sh              # full bootstrap + tests + fixed point
sh scripts/bootstrap-from-c.sh --skip-tests # just the compiler
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1 -SkipTests -SkipFixedPoint
```

### The launcher

[`bin/Swim`](../bin/Swim) is a POSIX `sh` launcher, not a compiler:

- it execs `build/cseed-stage1/swim`;
- when that binary is missing it runs
  `sh scripts/bootstrap-from-c.sh --skip-tests` first, then execs the result;
- it pins `SWIM_RUNTIME` to this checkout's `runtime/`, so a program can be
  built from any working directory.

[`bin/Swim.cmd`](../bin/Swim.cmd) is the Windows launcher:

- it execs `build\cseed-stage1\swim.exe`;
- when it is missing it runs `scripts\bootstrap-from-c.ps1 -SkipTests` first;
- it pins `SWIM_RUNTIME` to `runtime\` and defaults `SWIM_CC` to `cl`.

That means `./bin/Swim run examples/hello.sw` (or
`.\bin\Swim.cmd run examples\hello.sw` on Windows) works from a fresh checkout
with only a C compiler installed.

## 3. The seed's role and limitations

`cseed/` exists for exactly one purpose: **compile `src/swim/*.sw`**.  It is a
bootstrap compiler, not a second toolchain:

- it compiles **valid source only** — it does not run the static checker and
  has shorter diagnostics, because the self-hosted compiler (the normal
  toolchain) is where the checker lives;
- it implements the pipeline the compiler sources need: lexer and `#if`
  preprocessor, parser, the registry/type resolution, the C backend, module
  loading and a minimal CLI (`lexdump`, `astdump`, `typedump`, `emit`, `build`);
- it has none of the compiler's product features: no build cache, no
  `run`/`test`/`new`/`deps` commands, no diagnostic snippets;
- its front end must stay **byte-identical** to the compiler's for
  `src/swim/*.sw` (token and AST dumps), so the two cannot drift apart;
- its C backend is a separate implementation of the same multi-platform
  generator.  It does not have to match the compiler's backend byte for byte
  (the compiler adds SwimUI's layer-facing semantics), so the generated-C
  contract is the bootstrap itself: the seed compiles every source and the two
  stages reach the emitted-C fixed point.

It does **not** implement `@extern` declarations or `.link` sidecars.  Those
exist only in the self-hosted compiler (`types.sw`, `codegen.sw`, `modules.sw`,
`cli.sw`), so a user's `@extern` program — the whole `Dui`/SwimUI stack, or the
`tests/extern` project — is always built by the compiler, never by the seed.
The seed never needs to compile one: the compiler's own sources use no
`@extern`.

Because the seed is hand-written C that mirrors the compiler's pipeline, the
two have to be kept in step.  The differential harnesses in
[`tests/bootstrap/`](../tests/bootstrap) are what enforce that:

```console
$ make cseed-diff
cseed_lexer_diff.sh     PASS: 0 token diffs
cseed_parser_diff.sh    PASS: 0 AST-dump diffs
cseed_codegen_diff.sh   PASS: 0 byte diffs
```

- `cseed_lexer_diff.sh` — `cseed lexdump` vs the compiler's lexer dump over the
  corpus;
- `cseed_parser_diff.sh` — `cseed astdump` vs the compiler's parser dump;
- `cseed_codegen_diff.sh` — `cseed emit` vs stage 1 `emit`, byte for byte,
  including the multi-file projects.

The Windows harness [`tests\bootstrap\cseed_diff.ps1`](../tests/bootstrap/cseed_diff.ps1)
does the same work in one script: tokens (`cseed lexdump` vs Stage 1's
`lexer_dump`), AST dumps (`cseed astdump` vs `parser_dump`) and the seed
contract — the seed emits C for every `src/swim/*.sw`, Stage 1 and Stage 2 emit
too, and Stage 1's C equals Stage 2's (compared by SHA256).  It prints
`RESULT: PASS (lexer tokens, AST dumps, seed contract + bootstrap fixed point)`.

They need `build/cseed/cseed[.exe]` and `build/cseed-stage1/swim[.exe]`, so run
`make cseed` / `scripts\bootstrap-from-c.ps1` first.

## 4. Verifying a bootstrap

```console
$ make bootstrap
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
  ok   stage1 == stage2  lexer
  ...  (18 sources)
== Bootstrap OK: cc -> cseed -> Stage 1 -> Stage 2 fixed point (18 sources)
```

Ways to check a tree by hand:

```sh
make bootstrap                                      # the whole chain
make cseed-diff                                     # seed vs compiler
SWIM_BIN=build/cseed-stage1/swim sh tests/run_tests.sh   # suite on stage 1
build/cseed-stage1/swim version                     # it is a working compiler
build/cseed-stage2/swim emit src/swim/main.sw > /tmp/stage2.c
build/cseed-stage1/swim emit src/swim/main.sw > /tmp/stage1.c
cmp /tmp/stage1.c /tmp/stage2.c
```

On Windows the same checks are:

```powershell
powershell -File scripts\bootstrap-from-c.ps1
powershell -File tests\bootstrap\cseed_diff.ps1
powershell -File tests\run_tests.ps1 -Swim build\cseed-stage1\swim.exe
.\build\cseed-stage1\swim.exe version
.\build\cseed-stage2\swim.exe emit src\swim\main.sw > stage2.c
.\build\cseed-stage1\swim.exe emit src\swim\main.sw > stage1.c
(Get-FileHash stage1.c).Hash -eq (Get-FileHash stage2.c).Hash
```

A bootstrap is healthy when: stage 1 builds, the language suite passes against
stage 1, stage 2 builds, and the emitted C is identical for all 18 sources.

## 5. What to do when changing the language

The implementation is `src/swim/`; the seed is the C mirror of the same
pipeline.  A language change therefore lands in the compiler and in the seed
(plus the runtime and the tests where it applies):

1. **The compiler** — `src/swim/`: tokens in `token.sw`/`lexer.sw`, nodes in
   `ast.sw`, grammar in `parser.sw`, symbols in `types.sw`, rules in
   `checker.sw`, lowering in `codegen.sw`, imports/link specs in `modules.sw`,
   commands in `cli.sw`.
2. **The seed** — `cseed/src/`: the same change in `lexer.c`, `ast.c`,
   `parser.c`, `types.c`, `codegen.c`, `modules.c` or `main.c`, so it can still
   compile the compiler and emit the same C.  (The seed skips the checker; a
   new static rule needs no seed change.)
3. **The runtime**, if the lowering needs a helper — `runtime/swimrt*.c`.
4. **The tests** — a `tests/cases/<name>.sw` plus `tests/expected/<name>.out`
   for the program, or a `tests/errors/<name>.sw` plus `.err` for a
   diagnostic; `tests/projects/` for multi-file, `tests/extern/` for a binding.

Then verify:

```sh
sh tests/run_tests.sh            # or: make test
make bootstrap                   # seed -> stage 1 -> tests -> stage 2 -> fixed point
make cseed-diff                  # the seed still agrees with the compiler
```

On Windows:

```powershell
powershell -File tests\run_tests.ps1
powershell -File scripts\bootstrap-from-c.ps1
powershell -File tests\bootstrap\cseed_diff.ps1
```

Rules that keep the bootstrap working:

- **Determinism.**  Registry/map iteration must stay in declaration/insertion
  order: that order decides descriptor numbering and the `swf_*`/`swd_*` names
  in the emitted C, and both compilers must produce the same text.
- **Deterministic output.**  Float formatting, escaping and map order are the
  usual sources of drift: they decide the emitted C and the front-end dumps.
  `make cseed-diff` (tokens/AST byte-identical, fixed point for the C) catches
  it immediately.
- **No seed-only features.**  `@extern`, `.link`, the static checker, the build
  cache and the product CLI belong to `src/swim/`; the seed only has to compile
  the compiler's sources.
- **Keep the dump paths in step.**  `src/swim/*_dump.sw` and `cseed
  lexdump`/`astdump`/`typedump` are what the differential harnesses compare; a
  new token or node needs the same representation on both sides.

## 6. Layout

```
src/swim/                 the compiler (the only implementation of the language)
  main.sw                 @main entry point, command dispatch
  cli.sw                  run / build / check / emit / deps / version, link step
  modules.sw              import resolution, project loading, .link sidecars
  lexer.sw token.sw       preprocessor and tokenizer
  ast.sw parser.sw        AST nodes and the recursive-descent/Pratt parser
  types.sw                type model and registry
  checker.sw              static checking and diagnostics
  codegen.sw              AST + registry -> C source
  *_dump.sw               token/AST/registry dumps used by the differential tests
cseed/src/                the hand-written C seed compiler (~15k lines of C11)
  util.*                  arena, vectors, interned strings, hash map
  lexer.* ast.* parser.*  front end, with the canonical dumpers
  types.*                 registry and type resolution
  codegen.*               the C backend (the seed side of the generator pair)
  modules.*               import resolution / merging
  proc.*                  host platform layer (POSIX and Win32)
  main.c                  CLI: lexdump / astdump / typedump / emit / build
scripts/bootstrap-from-c.sh   cc -> cseed -> stage 1 -> stage 2 + fixed point
scripts/bootstrap-from-c.ps1  the same chain with MSVC (locates cl.exe; SHA256 fixed point)
tests/bootstrap/          cseed_*_diff.sh + cseed_diff.ps1: the seed's differential harnesses
bin/Swim                  launcher: execs build/cseed-stage1/swim
bin/Swim.cmd              Windows launcher: execs build\cseed-stage1\swim.exe
build/                    generated artifacts (git ignored): cseed, stage 1, 2,
                          the fixed-point C
```

## 7. Notes

- The chain is deliberately small: a C file (`cseed`), a Swim compiler, the C
  runtime and POSIX shell or PowerShell scripts.  Nothing in it needs an
  interpreter.
- The seed's host layer lives in `cseed/src/proc.c` (POSIX `fork`/`exec`,
  `realpath`, `mkstemp`; Win32 `CreateProcessA`, `GetFullPathNameA`, temp
  files), so the seed itself is portable C11.  See [cseed.md](cseed.md) for the
  MSVC notes; the drivers are POSIX `sh` (macOS/Linux/FreeBSD) and PowerShell
  5.1/CMD (Windows).
- `make stage1` and `make stage2` run just the two builds (no tests, no fixed
  point) and are useful while iterating on the compiler.
- The full chain, the fixed point, the seed's contract and the portability
  notes are also summarised in the [README](../README.md#bootstrap-and-self-hosting).
