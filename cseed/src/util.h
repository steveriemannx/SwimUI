/* util.h -- the C bootstrap seed's runtime: arena, vectors, strings, map.
 *
 * See docs/cseed.md ("Data-model decisions").  Everything here is pure C11 +
 * libc, no dependencies.
 *
 *   - one bump arena per compilation; nodes are never freed individually;
 *   - length-carrying byte strings (`Str`), interned in a global table;
 *   - `VEC(T)` generic dynamic arrays that grow geometrically in the arena;
 *   - an insertion-ordered string -> void* hash map (the reference compiler's
 *     dicts are insertion-ordered, and emitted C must be byte-identical, so
 *     iteration order must match).
 *
 * The lexer is byte-oriented: a `Str` holds UTF-8 bytes (and may contain NUL),
 * never a NUL-terminated assumption.  Interned strings are additionally
 * NUL-terminated so they can be handed to printf("%s") / the C library.
 */
#ifndef CSEED_UTIL_H
#define CSEED_UTIL_H

#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

/* ---------------------------------------------------------------- arena --- */

typedef struct ArenaBlock ArenaBlock;
typedef struct Arena {
    ArenaBlock* head;
} Arena;

/* Create an arena; `arena_global()` lazily creates the process-wide one used
 * by the convenience allocators below (one compilation per process). */
Arena* arena_create(void);
Arena* arena_global(void);
void* arena_alloc(Arena* a, size_t n);
char* arena_strdup(Arena* a, const char* s);
char* arena_memdup(Arena* a, const void* p, size_t n);

/* Arena-backed convenience wrappers (use the global arena). */
void* aalloc(size_t n);
char* astrdup(const char* s);

/* ----------------------------------------------------------------- strings */

typedef struct Str {
    const char* data;
    size_t len;
} Str;

Str str_make(const char* data, size_t len);
Str str_cstr(const char* cstr);

/* `STR_LIT("abc")` for string literals, `str_cstr` for runtime C strings.
 * A static inline helper rather than a C99 compound literal: this was the
 * seed's only compound literal, and docs/portability-plan.md forbids them in C
 * that MSVC has to compile. */
static inline Str str_lit(const char* data, size_t len) {
    Str s;
    s.data = data;
    s.len = len;
    return s;
}
#define STR_LIT(s) str_lit((s), sizeof(s) - 1)
Str str_dup(Str s);                       /* copy into the arena, not interned */
Str str_slice(Str s, size_t start, size_t end); /* byte slice, not interned */
Str str_intern(const char* data, size_t len);   /* interned, NUL-terminated */
Str str_intern_cstr(const char* cstr);
Str str_intern_str(Str s);
int str_eq(Str a, Str b);
int str_eq_cstr(Str a, const char* cstr);
int str_cmp(Str a, Str b);
int str_starts_with(Str s, Str prefix);
int str_starts_with_cstr(Str s, const char* prefix);
int str_contains_cstr(Str haystack, const char* needle);
int str_find_cstr(Str haystack, size_t from, const char* needle);
Str str_concat(Str a, Str b);

/* A growable byte buffer (string builder) allocated in the arena. */
typedef struct Buf {
    char* data;
    size_t len;
    size_t cap;
} Buf;

void buf_init(Buf* b);
void buf_reserve(Buf* b, size_t extra);
void buf_putc(Buf* b, unsigned char c);
void buf_write(Buf* b, const void* p, size_t n);
void buf_puts(Buf* b, const char* s);
void buf_put_str(Buf* b, Str s);
void buf_printf(Buf* b, const char* fmt, ...);
Str buf_str(Buf* b); /* NUL-terminates, returns the bytes */

/* ----------------------------------------------------------- generic vec --- */

/* `typedef VEC(Token) TokenVec;` -- an anonymous struct right in the typedef. */
#define VEC(T) struct { T* data; size_t len; size_t cap; }

/* Grow `*cap` to hold at least `need` elements, copying `len` of them. */
void* vec_grow(void* data, size_t len, size_t* cap, size_t elem);

#define vec_init(v)                                                          \
    do {                                                                     \
        (v)->data = NULL;                                                    \
        (v)->len = 0;                                                        \
        (v)->cap = 0;                                                        \
    } while (0)

#define vec_push(v, x)                                                       \
    do {                                                                     \
        if ((v)->len == (v)->cap)                                            \
            (v)->data = vec_grow((v)->data, (v)->len, &(v)->cap,             \
                                 sizeof *(v)->data);                         \
        (v)->data[(v)->len++] = (x);                                         \
    } while (0)

#define vec_pop(v) ((v)->data[--(v)->len])

typedef VEC(Str) StrVec;

/* --------------------------------------------------------------- str map --- */

/* Insertion-ordered string -> void* map.  `map_put` on an existing key keeps
 * its original position (like a reference dict).  No deletion (not needed). */
typedef struct StrMap StrMap;

StrMap* map_new(void);
void* map_get(StrMap* m, Str key);
void* map_get_cstr(StrMap* m, const char* key);
int map_has(StrMap* m, Str key);
void* map_put(StrMap* m, Str key, void* value); /* returns previous value */
size_t map_len(const StrMap* m);
Str map_key_at(const StrMap* m, size_t i);
void* map_value_at(const StrMap* m, size_t i);
void map_key_vec(const StrMap* m, Str** out, size_t* out_len);

/* ----------------------------------------------------------------- errors --- */

/* A recoverable diagnostic.  The lexer and the preprocessor raise through
 * `err_raise`, which longjmps to the handler installed with setjmp() (the
 * `lexdump` command turns it into an `E` record).  Errors are never recovered
 * from inside the lexer: like the reference implementation, the first one wins. */
typedef struct ErrCtx {
    jmp_buf jmp;
    char* message;
    int line;
    int col;
} ErrCtx;

ErrCtx* err_new(void);
void err_raise(ErrCtx* e, int line, int col, const char* fmt, ...)
#if defined(__GNUC__) || defined(__clang__)
    __attribute__((noreturn, format(printf, 4, 5)))
#endif
    ;
/* Unrecoverable seed error (docs/cseed.md: `die(line, col, "message")` to
 * stderr + exit 1).  User diagnostics raised by the lexer/preprocessor use
 * `err_raise` above instead, so `lexdump` can turn them into the canonical `E`
 * record; `die` is for invariant violations and out-of-memory. */
void die(int line, int col, const char* message)
#if defined(__GNUC__) || defined(__clang__)
    __attribute__((noreturn))
#endif
    ;

/* -------------------------------------------------------------------- misc */

void* xmalloc(size_t n);
void* xrealloc(void* p, size_t n);

#endif /* CSEED_UTIL_H */
