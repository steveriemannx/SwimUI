/* parser.h -- recursive-descent + Pratt parser for Swim.
 *
 * Port of `src/swim/parser.sw` (cross-checked with `src/swim/parser.sw`):
 * same module constants, same `_scan_operator_declarations` pre-pass, same
 * method split, so the C and the reference sources can be read side by side.
 *
 * Speculative parsing (the reference implementation's `Backtrack`/`except SwimError`) is done with
 * save/restore of the token position plus a recovery point on the error
 * context: a site that fails simply restores `pos` and reports "no match".
 * Diagnostics raise through `ErrCtx` (`err_raise`) exactly like the lexer, so
 * `cseed astdump` prints one `E <line> <col> <message>` record for an invalid
 * input.  Note that `consume_generic_close` rewrites `>>`/`>>>` into the
 * leftover operator token *in place* (like the reference implementation), so the
 * rewrite survives a failed speculative parse.
 */
#ifndef CSEED_PARSER_H
#define CSEED_PARSER_H

#include "ast.h"
#include "util.h"

typedef struct Parser Parser;

/* the reference implementation's `parse_source(src, filename)`: preprocess + tokenize + parse.  The
 * returned tree is a `Module` node (`ast_dump` it for the canonical dump). */
Node* parse_source(Str src, const char* filename, ErrCtx* err);

#endif /* CSEED_PARSER_H */
