/* lexer.h -- the Swim lexer and #if preprocessor, ported from
 * src/swim/lexer.sw (and cross-checked against src/swim/lexer.sw).
 *
 * Byte-oriented: `Str` holds UTF-8 bytes, `pos` is a byte offset, and token
 * values are byte slices of the source (so non-ASCII source text is preserved
 * exactly).  `line`/`col` count code points, like the reference implementation.  Columns
 * are 1-based; the EOF token carries the position just past the last byte.
 */
#ifndef CSEED_LEXER_H
#define CSEED_LEXER_H

#include "util.h"

/* Token kinds, as the same C strings the reference lexer uses. */
#define TK_IDENT STR_LIT("ident")
#define TK_KEYWORD STR_LIT("keyword")
#define TK_NUMBER STR_LIT("number")
#define TK_STRING STR_LIT("string")
#define TK_OP STR_LIT("op")
#define TK_PUNCT STR_LIT("punct")
#define TK_EOF STR_LIT("eof")

/* One piece of a string literal.  reference stores ("text", text) tuples and
 * ("expr", source, line, col) tuples; `kind` is "text" or "expr" and
 * `line`/`col` are 0 for text parts. */
typedef struct StringPart {
    Str kind;
    Str text;
    int line;
    int col;
} StringPart;

typedef VEC(StringPart) StringPartVec;

/* reference: `Token(kind, value, line, col, parts=[])`.  `value` is empty for
 * string literals (reference uses None) and for EOF. */
typedef struct Token {
    Str kind;
    Str value;
    int line;
    int col;
    StringPartVec parts;
} Token;

typedef VEC(Token) TokenVec;

/* the reference implementation's Token.is_(kind[, value]) / is_punct / is_op / is_keyword / is_eof
 * (the same helpers src/swim/token.sw provides for the Swim port).  Token
 * values are interned, so these are cheap; C2's recursive-descent parser uses
 * them everywhere. */
static inline int token_is(Token t, Str kind) { return str_eq(t.kind, kind); }
static inline int token_is_value(Token t, Str kind, Str value) {
    return str_eq(t.kind, kind) && str_eq(t.value, value);
}
static inline int token_is_punct(Token t, const char* value) {
    return str_eq(t.kind, TK_PUNCT) && str_eq_cstr(t.value, value);
}
static inline int token_is_op(Token t, const char* value) {
    return str_eq(t.kind, TK_OP) && str_eq_cstr(t.value, value);
}
static inline int token_is_keyword(Token t, const char* value) {
    return str_eq(t.kind, TK_KEYWORD) && str_eq_cstr(t.value, value);
}
static inline int token_is_eof(Token t) { return str_eq(t.kind, TK_EOF); }

typedef struct Lexer {
    Str src;          /* the preprocessed source bytes */
    size_t pos;       /* byte offset */
    int line;         /* 1-based, code points */
    int col;          /* 1-based, code points */
    const char* filename;
    TokenVec tokens;
    ErrCtx* err;
} Lexer;

Lexer* lexer_new(Str src, const char* filename, ErrCtx* err);

/* Tokenize `lx->src` (the reference implementation's `Lexer.tokenize`).  On a lexer error this
 * longjmps through `lx->err` (see `err_raise`); the caller installs the
 * setjmp handler -- lexdump turns it into the canonical `E` record. */
TokenVec lexer_tokenize(Lexer* lx);

/* the reference implementation's module-level `tokenize(src, filename)`: preprocess, then lex. */
TokenVec tokenize(Str src, const char* filename, ErrCtx* err);

/* Raise a lexer diagnostic at an explicit position; never returns. */
void lexer_error(Lexer* lx, int line, int col, const char* msg)
#if defined(__GNUC__) || defined(__clang__)
    __attribute__((noreturn))
#endif
    ;

/* ------------------------------------------------------- preprocessor ----- */

/* Evaluate conditional compilation (#if/#elseif/#else/#endif/#error/#warning)
 * and replace #available(...)/#unavailable(...), preserving line numbers
 * exactly.  Errors longjmp through `err` with the reference implementation's line/col
 * (col 0 when the reference error carries no column). */
Str preprocess(Str src, const char* filename, ErrCtx* err);

/* Compile-time defines.  "SWIM" is always defined; extra flags (from `-D`)
 * can be installed with `cseed_set_defines`.  lexdump uses the defaults. */
void cseed_set_defines(const char* const* names, size_t count);

/* ------------------------------------------------------------ UTF-8 -------- */

/* Byte length of the code point with this lead byte (1 for invalid bytes). */
int utf8_width(unsigned char lead);
/* Decode the code point at byte offset `pos`; -1 when out of range, the raw
 * byte for invalid sequences (classification only). */
int utf8_decode(Str s, size_t pos);
/* Encode one code point; returns the byte length (0 when not encodable). */
size_t utf8_enc(int cp, char out[4]);
/* reference len(s): the number of code points, not bytes. */
int utf8_char_len(Str s);
/* reference s[start_chars:]: skip `start_chars` code points, keep bytes. */
Str utf8_slice_from_chars(Str s, size_t start_chars);

#endif /* CSEED_LEXER_H */
