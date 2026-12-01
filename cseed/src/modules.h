/* modules.h -- module resolution and multi-file project loading (milestone C5).
 *
 * Port of `src/swim/modules.sw` (cross-checked with the verified Swim port
 * `src/swim/modules.sw`): resolves `import Foo` / `import Foo.Bar` to
 * `<Foo>.sw` or `<Foo>/main.sw` (importing file's directory, entry directory,
 * current directory, `SWIM_PATH`), parses every module and merges the
 * declarations/statements into one program in dependency order (dependencies
 * first, entry file last).
 *
 * Deliberate simplification relative to the reference implementation (the same
 * one `src/swim/modules.sw` makes): the merged AST keeps each module's local
 * line numbers instead of shifting them.  The C backend's emitted text does not
 * depend on source line numbers, so byte-identical output and the fixed point
 * are unaffected; only diagnostics for merged projects would point at the local
 * line (the seed's diagnostics are not part of the acceptance anyway).
 */
#ifndef CSEED_MODULES_H
#define CSEED_MODULES_H

#include "ast.h"
#include "util.h"

typedef struct Project {
    Str entry;      /* resolved entry path */
    Node* module;   /* merged Module node (decls/statements/top_items) */
    StrVec paths;   /* resolved dependency order, entry last */
    StrVec sources; /* source text per file (parallel to paths) */
} Project;

/* Parse the entry file and every transitively imported module.  Raises through
 * `err` for missing files/modules, duplicate declarations, native modules, or
 * `@main` in a non-entry file. */
Project* load_project(const char* entry, ErrCtx* err);

/* Converts a dotted module name (`Foo.Bar`) to a relative path (`Foo/Bar`);
 * exported for the CLI's `deps`-style output and tests. */
Str module_rel_path(Str name);

#endif /* CSEED_MODULES_H */
