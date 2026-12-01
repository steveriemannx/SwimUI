/* dump.h -- canonical dumps for the bootstrap differential harnesses.
 *
 * Milestone C1 only needs the token dump; the AST and registry dumps land in
 * C2/C3.  The format is shared with tests/bootstrap/cseed_lexer_diff.sh:
 *
 *   T <kind> <line> <col> <escaped-value>
 *   P <kind> <escaped-text> <line> <col>    (0+ following a string T record)
 *   E <line> <col> <escaped-message>        (lexer error; then no records)
 *
 * One record per line, single-space separated, no tabs, no trailing spaces.
 * Every string field is escaped byte-wise: printable ASCII 0x20..0x7E is
 * verbatim except backslash (written as two backslashes); every other byte is
 * `\xHH` with uppercase hex digits.  An empty field is written as `\e`, a
 * sequence the escaping rules can never produce otherwise (a literal backslash
 * is always `\\`, and `\` followed by anything but `\` or `x` never occurs), so
 * the field count stays fixed.
 */
#ifndef CSEED_DUMP_H
#define CSEED_DUMP_H

#include "lexer.h"

void dump_tokens(TokenVec* toks);
void dump_error(int line, int col, Str message);

#endif /* CSEED_DUMP_H */
