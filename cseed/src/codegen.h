/* codegen.h -- AST + registry -> C source (milestone C4).
 *
 * Mirror of `src/swim/codegen.sw` (the reference model), cross-checked with
 * the verified Swim port `src/swim/codegen.sw`.  The generated text must be
 * byte-identical to the reference backend's `generate(module, registry, filename)`
 * for the corpus; `tests/bootstrap/cseed_codegen_diff.sh` verifies that.
 *
 * Everything is arena/leak style (docs/cseed.md): the emitter builds its text
 * in arena-backed `Buf`s and `Str`s, and nothing is freed.
 *
 * Note on the signature: the reference/Swim entry points are
 *
 *     generate(module, registry, filename) -> str
 *
 * where `module` is `ast_nodes.Module`.  The seed's AST is generic, so the C
 * entry takes the `Node*` module root plus the built `Registry` and the file
 * name string that the reference implementation passes through to `generate` (it is only
 * used by `#file`).  The result is a `Str` holding the complete C translation
 * unit, ending with exactly one newline (the caller writes it verbatim; the
 * reference CLI prints `result.source` with `end=""`).
 */
#ifndef CSEED_CODEGEN_H
#define CSEED_CODEGEN_H

#include "ast.h"
#include "types.h"
#include "util.h"

/* AST + registry -> C source.  `filename` is the path the reference implementation would
 * pass (`str(path)`); only its last path component reaches the output. */
Str generate(Node* module, Registry* registry, const char* filename);

#endif /* CSEED_CODEGEN_H */
