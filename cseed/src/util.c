/* util.c -- arena, vectors, interned strings, insertion-ordered map. */
#include "util.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__GNUC__) || defined(__clang__)
#define CS_PRINTF(a, b) __attribute__((format(printf, a, b)))
#else
#define CS_PRINTF(a, b)
#endif

/* ------------------------------------------------------------------ misc --- */

void* xmalloc(size_t n) {
    void* p = malloc(n ? n : 1);
    if (!p) die(0, 0, "out of memory");
    return p;
}

void* xrealloc(void* p, size_t n) {
    void* q = realloc(p, n ? n : 1);
    if (!q) die(0, 0, "out of memory");
    return q;
}

void die(int line, int col, const char* message) {
    if (line > 0) {
        if (col > 0) fprintf(stderr, "cseed: %d:%d: error: %s\n", line, col, message);
        else fprintf(stderr, "cseed: %d: error: %s\n", line, message);
    } else {
        fprintf(stderr, "cseed: error: %s\n", message);
    }
    exit(1);
}

/* ----------------------------------------------------------------- arena --- */

struct ArenaBlock {
    ArenaBlock* next;
    size_t used;
    size_t cap;
    unsigned char* data;
};

static size_t align16(size_t n) { return (n + 15u) & ~(size_t)15u; }

static ArenaBlock* block_new(size_t cap) {
    ArenaBlock* b = xmalloc(sizeof *b);
    b->next = NULL;
    b->used = 0;
    b->cap = cap;
    b->data = xmalloc(cap);
    memset(b->data, 0, cap);
    return b;
}

Arena* arena_create(void) {
    Arena* a = xmalloc(sizeof *a);
    a->head = NULL;
    return a;
}

Arena* arena_global(void) {
    static Arena* global_arena = NULL;
    if (!global_arena) global_arena = arena_create();
    return global_arena;
}

void* arena_alloc(Arena* a, size_t n) {
    if (n == 0) n = 1;
    size_t need = align16(n);
    ArenaBlock* b = a->head;
    if (!b || b->cap - b->used < need) {
        size_t cap = 64 * 1024;
        if (cap < need) cap = need;
        ArenaBlock* nb = block_new(cap);
        nb->next = a->head;
        a->head = nb;
        b = nb;
    }
    {
        void* p = b->data + b->used;
        b->used += need;
        return p;
    }
}

char* arena_strdup(Arena* a, const char* s) {
    size_t n = s ? strlen(s) : 0;
    char* p = arena_alloc(a, n + 1);
    if (n) memcpy(p, s, n);
    p[n] = '\0';
    return p;
}

char* arena_memdup(Arena* a, const void* p, size_t n) {
    char* q = arena_alloc(a, n + 1);
    if (n) memcpy(q, p, n);
    q[n] = '\0';
    return q;
}

void* aalloc(size_t n) { return arena_alloc(arena_global(), n); }
char* astrdup(const char* s) { return arena_strdup(arena_global(), s); }

/* --------------------------------------------------------------- strings --- */

Str str_make(const char* data, size_t len) {
    Str s;
    s.data = data;
    s.len = len;
    return s;
}

Str str_cstr(const char* cstr) { return str_make(cstr, cstr ? strlen(cstr) : 0); }

Str str_dup(Str s) {
    char* p = arena_alloc(arena_global(), s.len + 1);
    if (s.len) memcpy(p, s.data, s.len);
    p[s.len] = '\0';
    return str_make(p, s.len);
}

Str str_slice(Str s, size_t start, size_t end) {
    if (start > s.len) start = s.len;
    if (end > s.len) end = s.len;
    if (end < start) end = start;
    return str_make(s.data + start, end - start);
}

static uint64_t str_hash(const char* p, size_t n) {
    uint64_t h = 1469598103934665603ULL; /* FNV-1a 64-bit */
    size_t i;
    for (i = 0; i < n; i++) {
        h ^= (unsigned char)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

typedef struct InternSlot {
    Str s;
    int used;
} InternSlot;

static InternSlot* g_intern = NULL;
static size_t g_intern_cap = 0;
static size_t g_intern_len = 0;

static void intern_rehash(size_t newcap) {
    InternSlot* nt = xmalloc(newcap * sizeof *nt);
    size_t i;
    memset(nt, 0, newcap * sizeof *nt);
    for (i = 0; i < g_intern_cap; i++) {
        if (!g_intern[i].used) continue;
        {
            uint64_t h = str_hash(g_intern[i].s.data, g_intern[i].s.len);
            size_t j = (size_t)h & (newcap - 1);
            while (nt[j].used) j = (j + 1) & (newcap - 1);
            nt[j] = g_intern[i];
        }
    }
    free(g_intern);
    g_intern = nt;
    g_intern_cap = newcap;
}

Str str_intern(const char* data, size_t len) {
    uint64_t h;
    size_t j;
    if (g_intern_cap == 0 || (g_intern_len + 1) * 4 >= g_intern_cap * 3)
        intern_rehash(g_intern_cap ? g_intern_cap * 2 : 1024);
    h = str_hash(data, len);
    j = (size_t)h & (g_intern_cap - 1);
    while (g_intern[j].used) {
        if (g_intern[j].s.len == len &&
            (len == 0 || memcmp(g_intern[j].s.data, data, len) == 0))
            return g_intern[j].s;
        j = (j + 1) & (g_intern_cap - 1);
    }
    {
        char* copy = arena_alloc(arena_global(), len + 1);
        if (len) memcpy(copy, data, len);
        copy[len] = '\0';
        g_intern[j].s = str_make(copy, len);
        g_intern[j].used = 1;
        g_intern_len++;
        return g_intern[j].s;
    }
}

Str str_intern_cstr(const char* cstr) {
    return str_intern(cstr, cstr ? strlen(cstr) : 0);
}

Str str_intern_str(Str s) { return str_intern(s.data, s.len); }

int str_eq(Str a, Str b) {
    return a.len == b.len && (a.len == 0 || memcmp(a.data, b.data, a.len) == 0);
}

int str_eq_cstr(Str a, const char* b) {
    size_t n = b ? strlen(b) : 0;
    return a.len == n && (n == 0 || memcmp(a.data, b, n) == 0);
}

int str_cmp(Str a, Str b) {
    size_t n = a.len < b.len ? a.len : b.len;
    int c = n ? memcmp(a.data, b.data, n) : 0;
    if (c) return c;
    if (a.len < b.len) return -1;
    if (a.len > b.len) return 1;
    return 0;
}

int str_starts_with(Str s, Str prefix) {
    if (prefix.len > s.len) return 0;
    return prefix.len == 0 || memcmp(s.data, prefix.data, prefix.len) == 0;
}

int str_starts_with_cstr(Str s, const char* prefix) {
    size_t n = prefix ? strlen(prefix) : 0;
    if (n > s.len) return 0;
    return n == 0 || memcmp(s.data, prefix, n) == 0;
}

int str_find_cstr(Str haystack, size_t from, const char* needle) {
    size_t n = needle ? strlen(needle) : 0;
    size_t i;
    if (n == 0) return (int)(from <= haystack.len ? from : haystack.len);
    if (from > haystack.len) return -1;
    for (i = from; i + n <= haystack.len; i++) {
        if (memcmp(haystack.data + i, needle, n) == 0) return (int)i;
    }
    return -1;
}

int str_contains_cstr(Str haystack, const char* needle) {
    return str_find_cstr(haystack, 0, needle) >= 0;
}

Str str_concat(Str a, Str b) {
    char* p = arena_alloc(arena_global(), a.len + b.len + 1);
    if (a.len) memcpy(p, a.data, a.len);
    if (b.len) memcpy(p + a.len, b.data, b.len);
    p[a.len + b.len] = '\0';
    return str_make(p, a.len + b.len);
}

/* ------------------------------------------------------------------- buf --- */

void buf_init(Buf* b) {
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

void buf_reserve(Buf* b, size_t extra) {
    size_t want;
    char* nd;
    if (b->data && b->len + extra + 1 <= b->cap) return;
    want = b->cap ? b->cap : 64;
    while (want < b->len + extra + 1) want *= 2;
    nd = arena_alloc(arena_global(), want);
    if (b->len) memcpy(nd, b->data, b->len);
    b->data = nd;
    b->cap = want;
}

void buf_putc(Buf* b, unsigned char c) {
    buf_reserve(b, 1);
    b->data[b->len++] = (char)c;
}

void buf_write(Buf* b, const void* p, size_t n) {
    if (n == 0) return;
    buf_reserve(b, n);
    memcpy(b->data + b->len, p, n);
    b->len += n;
}

void buf_puts(Buf* b, const char* s) {
    if (s && *s) buf_write(b, s, strlen(s));
}

void buf_put_str(Buf* b, Str s) {
    if (s.len) buf_write(b, s.data, s.len);
}

void buf_printf(Buf* b, const char* fmt, ...) {
    va_list ap;
    int n;
    va_start(ap, fmt);
    n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    buf_reserve(b, (size_t)n);
    va_start(ap, fmt);
    vsnprintf(b->data + b->len, (size_t)n + 1, fmt, ap);
    va_end(ap);
    b->len += (size_t)n;
}

Str buf_str(Buf* b) {
    buf_reserve(b, 0);
    b->data[b->len] = '\0';
    return str_make(b->data, b->len);
}

/* ------------------------------------------------------------------- vec --- */

void* vec_grow(void* data, size_t len, size_t* cap, size_t elem) {
    size_t want = *cap ? *cap * 2 : 8;
    void* nd;
    if (want < len + 1) want = len + 1;
    if (elem == 0) elem = 1;
    nd = arena_alloc(arena_global(), want * elem);
    if (data && len) memcpy(nd, data, len * elem);
    *cap = want;
    return nd;
}

/* ------------------------------------------------------------------- map --- */

struct StrMap {
    Str* keys;   /* insertion order */
    void** vals; /* insertion order */
    size_t len;
    size_t cap;
    uint32_t* idx; /* open addressing: position + 1, 0 = empty */
    size_t idx_cap;
};

static void map_rehash(StrMap* m, size_t newcap) {
    uint32_t* nt = xmalloc(newcap * sizeof *nt);
    size_t i;
    memset(nt, 0, newcap * sizeof *nt);
    for (i = 0; i < m->len; i++) {
        uint64_t h = str_hash(m->keys[i].data, m->keys[i].len);
        size_t j = (size_t)h & (newcap - 1);
        while (nt[j]) j = (j + 1) & (newcap - 1);
        nt[j] = (uint32_t)(i + 1);
    }
    free(m->idx);
    m->idx = nt;
    m->idx_cap = newcap;
}

StrMap* map_new(void) {
    StrMap* m = xmalloc(sizeof *m);
    m->keys = NULL;
    m->vals = NULL;
    m->len = 0;
    m->cap = 0;
    m->idx = NULL;
    m->idx_cap = 0;
    map_rehash(m, 16);
    return m;
}

static uint32_t* map_find_slot(const StrMap* m, Str key) {
    uint64_t h;
    size_t j;
    if (m->idx_cap == 0) return NULL;
    h = str_hash(key.data, key.len);
    j = (size_t)h & (m->idx_cap - 1);
    while (m->idx[j]) {
        Str k = m->keys[m->idx[j] - 1];
        if (k.len == key.len &&
            (key.len == 0 || memcmp(k.data, key.data, key.len) == 0))
            return &m->idx[j];
        j = (j + 1) & (m->idx_cap - 1);
    }
    return &m->idx[j];
}

void* map_get(StrMap* m, Str key) {
    uint32_t* slot = map_find_slot(m, key);
    if (!slot || !*slot) return NULL;
    return m->vals[*slot - 1];
}

void* map_get_cstr(StrMap* m, const char* key) { return map_get(m, str_cstr(key)); }

int map_has(StrMap* m, Str key) {
    uint32_t* slot = map_find_slot(m, key);
    return slot && *slot;
}

void* map_put(StrMap* m, Str key, void* value) {
    uint32_t* slot = map_find_slot(m, key);
    void* old;
    if (*slot) {
        old = m->vals[*slot - 1];
        m->vals[*slot - 1] = value;
        return old;
    }
    if ((m->len + 1) * 4 >= m->idx_cap * 3) {
        map_rehash(m, m->idx_cap * 2);
        slot = map_find_slot(m, key);
    }
    if (m->len == m->cap) {
        size_t want = m->cap ? m->cap * 2 : 8;
        m->keys = xrealloc(m->keys, want * sizeof *m->keys);
        m->vals = xrealloc(m->vals, want * sizeof *m->vals);
        m->cap = want;
    }
    m->keys[m->len] = str_intern_str(key);
    m->vals[m->len] = value;
    m->len++;
    *slot = (uint32_t)m->len;
    return NULL;
}

size_t map_len(const StrMap* m) { return m->len; }

Str map_key_at(const StrMap* m, size_t i) { return m->keys[i]; }

void* map_value_at(const StrMap* m, size_t i) { return m->vals[i]; }

void map_key_vec(const StrMap* m, Str** out, size_t* out_len) {
    Str* keys = arena_alloc(arena_global(), (m->len ? m->len : 1) * sizeof *keys);
    if (m->len) memcpy(keys, m->keys, m->len * sizeof *keys);
    *out = keys;
    *out_len = m->len;
}

/* ---------------------------------------------------------------- errors --- */

ErrCtx* err_new(void) {
    ErrCtx* e = xmalloc(sizeof *e);
    memset(e, 0, sizeof *e);
    e->message = NULL;
    e->line = 0;
    e->col = 0;
    return e;
}

void CS_PRINTF(4, 5) err_raise(ErrCtx* e, int line, int col, const char* fmt, ...) {
    va_list ap;
    va_list ap2;
    int n;
    char* msg;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (n < 0) n = 0;
    msg = arena_alloc(arena_global(), (size_t)n + 1);
    vsnprintf(msg, (size_t)n + 1, fmt, ap2);
    va_end(ap2);
    e->message = msg;
    e->line = line;
    e->col = col;
    longjmp(e->jmp, 1);
}
