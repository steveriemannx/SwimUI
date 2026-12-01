/* codegen.c -- AST + registry -> C source.  Faithful port of
 * `src/swim/codegen.sw` (the reference model), cross-checked with the
 * verified Swim port `src/swim/codegen.sw`.
 *
 * The generated C targets the Swim runtime in `runtime/swimrt.h`, a dynamic
 * object model with Swift-style atomic ARC and value semantics for value
 * types.  Function/method dispatch, coercion, operators, collection algorithms
 * and pattern helpers all live in the runtime; this file lowers the AST to
 * calls.
 *
 * Byte identity with the reference backend is the acceptance criterion
 * (`tests/bootstrap/cseed_codegen_diff.sh`), so every emitted ordering, blank
 * line, comment and indentation is preserved:
 *
 *   - the reference implementation's `%`-formatting sites became `strf(<template>, ...)` with the
 *     same directives (`%s` takes a `Str`, `%z` a C string, `%d` an int), so
 *     the rendered text is identical;
 *   - reference `id(node)` memoisation uses `Node.id` (unique per process) and
 *     `(id(node), i)` uses a separate `Node.id * 4096 + i` key space;
 *   - reference dicts became insertion-ordered `StrMap`s inserted in the same
 *     sequence (never sorted); lists became `VEC`s.
 *
 * Memory is arena/leak style: one compilation per process, nothing is freed
 * (docs/cseed.md).
 */
#include "codegen.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Version of the compiler that owns the output format (reference:
 * `swimc.__version__`, which `emit()` prints in the header comment). */
#define CSEED_SWIM_VERSION "0.2.0"

#define ARRAY_LEN(a) (sizeof(a) / sizeof((a)[0]))

/* ---------------------------------------------------------------- strings -- */

static Str cs(const char* s) { return str_cstr(s); }

/* the reference implementation's `%` string formatting for the directives this port uses: `%s` takes
 * a `Str`, `%z` a `const char*` and `%d` an `int` (the reference sites only ever
 * pass the exact decimal text `%d` would produce).  `%%` is a literal percent,
 * anything else is copied verbatim (no reference template uses it). */
static Str strf(const char* tmpl, ...) {
    Buf b;
    va_list ap;
    const char* p;
    buf_init(&b);
    va_start(ap, tmpl);
    for (p = tmpl; *p != '\0'; p++) {
        if (*p == '%' && p[1] != '\0') {
            char d = p[1];
            if (d == 's') {
                Str s = va_arg(ap, Str);
                if (s.data != NULL && s.len != 0) buf_put_str(&b, s);
                p++;
                continue;
            }
            if (d == 'z') {
                const char* s = va_arg(ap, const char*);
                if (s != NULL) buf_puts(&b, s);
                p++;
                continue;
            }
            if (d == 'd') {
                buf_printf(&b, "%d", va_arg(ap, int));
                p++;
                continue;
            }
            if (d == '%') {
                buf_putc(&b, '%');
                p++;
                continue;
            }
        }
        buf_putc(&b, (unsigned char)*p);
    }
    va_end(ap);
    return buf_str(&b);
}

/* "\n".join(strs) / ", ".join(strs) / ",".join(strs). */
static Str join_strs(StrVec* v, const char* sep) {
    Buf b;
    size_t i;
    buf_init(&b);
    for (i = 0; i < v->len; i++) {
        if (i != 0) buf_puts(&b, sep);
        buf_put_str(&b, v->data[i]);
    }
    return buf_str(&b);
}

static int str_ends_with_cstr(Str s, const char* suffix) {
    size_t n = suffix ? strlen(suffix) : 0;
    if (n > s.len) return 0;
    if (n == 0) return 1;
    return memcmp(s.data + s.len - n, suffix, n) == 0;
}

/* the reference implementation's `name.rsplit(".", 1)[-1]` (the `case_leaf` helper). */
static Str str_after_last_dot(Str name) {
    size_t i = name.len;
    while (i-- > 0) {
        if (name.data[i] == '.')
            return str_slice(name, i + 1, name.len);
    }
    return name;
}

/* `text.replace("_", "")` as used for numeric literals. */
static Str strip_underscores(Str text) {
    Buf b;
    size_t i;
    buf_init(&b);
    for (i = 0; i < text.len; i++) {
        if (text.data[i] != '_') buf_putc(&b, (unsigned char)text.data[i]);
    }
    return buf_str(&b);
}

/* `op[:-1]` for the compound assignment operators. */
static Str op_without_last(Str op) {
    if (op.len == 0) return op;
    return str_slice(op, 0, op.len - 1);
}

/* --------------------------------------------------------- map convenience -- */

static void map_put_str(StrMap* m, Str key, Str value) {
    Str* slot = aalloc(sizeof *slot);
    *slot = value;
    map_put(m, key, slot);
}

static Str* map_get_str(StrMap* m, Str key) { return map_get(m, key); }

static void map_put_int(StrMap* m, Str key, int value) {
    int* slot = aalloc(sizeof *slot);
    *slot = value;
    map_put(m, key, slot);
}

static int map_get_int(StrMap* m, Str key, int fallback) {
    int* slot = map_get(m, key);
    return slot != NULL ? *slot : fallback;
}

/* `TypeInfo.static_vars` is keyed by `(type name, member name)` in the reference implementation; the
 * seed keys one map by a composite built from these (0x01 cannot appear in an
 * identifier, so the encoding is unambiguous). */
static Str static_slot_key(Str type_name, Str member_name) {
    return strf("%s\x01%s", type_name, member_name);
}

/* ---------------------------------------------- module-level constant tables -- */

/* reference: BUILTIN_FUNCS (a set; membership only). */
static const char* const BUILTIN_FUNCS[] = {
    "print", "debugPrint", "min", "max", "abs", "sqrt", "pow", "floor",
    "ceil", "round", "zip", "readLine", "exit", "fatalError",
    "preconditionFailure", "precondition", "assert", "stride", "random",
    "swap", "type", "isKnownUniquelyReferenced", "withUnsafePointer",
    /* OS integration (runtime/swimrt_system.c) */
    "readFile", "writeFile", "fileExists", "isDirectory", "listDirectory",
    "createDirectory", "removePath", "getEnv", "setEnv",
    "commandLineArguments", "currentDirectory", "temporaryDirectory",
    "runCommand", "writeStderr", "hostOS", "hostArch",
};

static int is_builtin_func(Str name) {
    size_t i;
    for (i = 0; i < ARRAY_LEN(BUILTIN_FUNCS); i++) {
        if (str_eq_cstr(name, BUILTIN_FUNCS[i])) return 1;
    }
    return 0;
}

/* reference: C_KEYWORDS (a set; membership only). */
static const char* const C_KEYWORDS[] = {
    "auto", "break", "case", "char", "const", "continue", "default", "do",
    "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline",
    "int", "long", "register", "restrict", "return", "short", "signed",
    "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned",
    "void", "volatile", "while", "bool", "true", "false", "NULL",
};

static int is_c_keyword(Str text) {
    size_t i;
    for (i = 0; i < ARRAY_LEN(C_KEYWORDS); i++) {
        if (str_eq_cstr(text, C_KEYWORDS[i])) return 1;
    }
    return 0;
}

/* reference: KIND_TO_PRIMDESC. */
static const struct {
    const char* kind;
    const char* desc;
} KIND_TO_PRIMDESC[] = {
    {"int", "SwimType_Int"},
    {"int8", "SwimType_Int8"},
    {"int16", "SwimType_Int16"},
    {"int32", "SwimType_Int32"},
    {"int64", "SwimType_Int64"},
    {"uint", "SwimType_UInt"},
    {"uint8", "SwimType_UInt8"},
    {"uint16", "SwimType_UInt16"},
    {"uint32", "SwimType_UInt32"},
    {"uint64", "SwimType_UInt64"},
    {"float", "SwimType_Double"},
    {"float32", "SwimType_Float32"},
    {"float64", "SwimType_Double"},
    {"bool", "SwimType_Bool"},
    {"string", "SwimType_String"},
    {"char", "SwimType_Char"},
    {"void", "SwimType_Void"},
};

/* `KIND_TO_PRIMDESC.get(kind)`: NULL when the kind is not a primitive. */
static const char* prim_desc_for(Str kind) {
    size_t i;
    for (i = 0; i < ARRAY_LEN(KIND_TO_PRIMDESC); i++) {
        if (str_eq_cstr(kind, KIND_TO_PRIMDESC[i].kind))
            return KIND_TO_PRIMDESC[i].desc;
    }
    return NULL;
}

/* reference `types.PRIM_KINDS`: Swift spelling -> internal kind (used by
 * `ty_of_name`; `types.c` keeps its own copy for `resolve_type`). */
static const struct {
    const char* swift;
    const char* kind;
} PRIM_KINDS[] = {
    {"Int", "int"},         {"Int8", "int8"},       {"Int16", "int16"},
    {"Int32", "int32"},     {"Int64", "int64"},     {"UInt", "uint"},
    {"UInt8", "uint8"},     {"UInt16", "uint16"},   {"UInt32", "uint32"},
    {"UInt64", "uint64"},   {"Double", "float"},    {"Float", "float32"},
    {"Float80", "float64"}, {"Bool", "bool"},       {"String", "string"},
    {"Character", "char"},  {"Void", "void"},
};

static const char* prim_kind_for_swift(Str swift_name) {
    size_t i;
    for (i = 0; i < ARRAY_LEN(PRIM_KINDS); i++) {
        if (str_eq_cstr(swift_name, PRIM_KINDS[i].swift))
            return PRIM_KINDS[i].kind;
    }
    return NULL;
}

/* reference: INT_KINDS (membership only). */
static const char* const INT_KINDS[] = {
    "int",  "int8",  "int16",  "int32",  "int64",
    "uint", "uint8", "uint16", "uint32", "uint64",
};

static int is_int_kind(Str kind) {
    size_t i;
    for (i = 0; i < ARRAY_LEN(INT_KINDS); i++) {
        if (str_eq_cstr(kind, INT_KINDS[i])) return 1;
    }
    return 0;
}

/* ------------------------------------------------------ c_ident / c_string -- */

/* reference: `c_ident`.  reference iterates code points, so one multi-byte UTF-8
 * sequence yields one "_"; we skip continuation bytes to reproduce that (a
 * non-ASCII code point is never treated as alphanumeric, matching the verified
 * Swim port). */
static Str c_ident(Str name) {
    Buf b;
    size_t i;
    Str text;
    buf_init(&b);
    i = 0;
    while (i < name.len) {
        unsigned char c = (unsigned char)name.data[i];
        int alnum;
        if (c >= 0x80) {
            size_t j = i + 1;
            while (j < name.len) {
                unsigned char nb = (unsigned char)name.data[j];
                if (nb >= 0x80 && nb < 0xC0) {
                    j++;
                } else {
                    break;
                }
            }
            buf_putc(&b, '_');
            i = j;
            continue;
        }
        alnum = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
                (c >= 'a' && c <= 'z') || c == '_';
        buf_putc(&b, alnum ? c : '_');
        i++;
    }
    text = buf_str(&b);
    if (text.len == 0) text = cs("_");
    if (text.data[0] >= '0' && text.data[0] <= '9') text = strf("_%s", text);
    if (is_c_keyword(text)) text = strf("sw_%s", text);
    return text;
}

/* reference: `c_string`.  A byte loop reproduces the reference implementation's per-character loop
 * exactly: every byte of a non-ASCII code point is >= 0x80 and is emitted as
 * `\xHH`. */
static Str c_string(Str text) {
    static const char HEX[] = "0123456789abcdef";
    Buf b;
    size_t i;
    buf_init(&b);
    buf_putc(&b, '"');
    for (i = 0; i < text.len; i++) {
        unsigned char c = (unsigned char)text.data[i];
        if (c == '\\') {
            buf_puts(&b, "\\\\");
        } else if (c == '"') {
            buf_puts(&b, "\\\"");
        } else if (c == '\n') {
            buf_puts(&b, "\\n");
        } else if (c == '\r') {
            buf_puts(&b, "\\r");
        } else if (c == '\t') {
            buf_puts(&b, "\\t");
        } else if (c == '?') {
            /* C trigraphs rewrite "??=" and seven other "??x" pairs inside
             * string literals; \? is the portable escape that avoids them. */
            buf_puts(&b, "\\?");
        } else if (c < 32) {
            buf_puts(&b, "\\x");
            buf_putc(&b, (unsigned char)HEX[(c >> 4) & 0xF]);
            buf_putc(&b, (unsigned char)HEX[c & 0xF]);
        } else if (c < 128) {
            buf_putc(&b, c);
        } else {
            buf_puts(&b, "\\x");
            buf_putc(&b, (unsigned char)HEX[(c >> 4) & 0xF]);
            buf_putc(&b, (unsigned char)HEX[c & 0xF]);
        }
    }
    buf_putc(&b, '"');
    return buf_str(&b);
}

/* ---------------------------------------------------------------- Emitter -- */

/* reference `Emitter`: collected lines plus the current indentation depth (which
 * starts at 1 so function bodies are indented once). */
typedef struct Emitter {
    StrVec lines;
    int indent;
} Emitter;

static void em_init(Emitter* em) {
    vec_init(&em->lines);
    em->indent = 1;
}

static void em_line(Emitter* em, Str text) {
    if (text.data != NULL && text.len != 0) {
        Buf b;
        int i;
        buf_init(&b);
        for (i = 0; i < em->indent; i++) buf_puts(&b, "    ");
        buf_put_str(&b, text);
        vec_push(&em->lines, buf_str(&b));
    } else {
        vec_push(&em->lines, cs(""));
    }
}

static void em_push(Emitter* em) { em->indent += 1; }
static void em_pop(Emitter* em) { em->indent -= 1; }

static Str em_text(Emitter* em) { return join_strs(&em->lines, "\n"); }

/* ---------------------------------------------------------------- LongMap -- */
/* the reference implementation's `dict[int, int]` for node-slot memoisation.  Open addressing with
 * linear probing; keys are never 0 in practice but the empty marker is
 * INT64_MIN so any key works. */

#define LONGMAP_EMPTY ((int64_t)(-0x7fffffffffffffffLL - 1))

typedef struct LongMap {
    int64_t* keys;
    int* vals;
    size_t len;
    size_t cap; /* power of two, or 0 */
} LongMap;

static void longmap_init(LongMap* m) {
    m->keys = NULL;
    m->vals = NULL;
    m->len = 0;
    m->cap = 0;
}

static size_t longmap_hash(int64_t key) {
    uint64_t x = (uint64_t)key;
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ULL;
    x ^= x >> 33;
    return (size_t)x;
}

static void longmap_rehash(LongMap* m, size_t newcap) {
    int64_t* nk = aalloc(newcap * sizeof *nk);
    int* nv = aalloc(newcap * sizeof *nv);
    size_t i;
    for (i = 0; i < newcap; i++) nk[i] = LONGMAP_EMPTY;
    for (i = 0; i < m->len; i++) {
        size_t j = longmap_hash(m->keys[i]) & (newcap - 1);
        while (nk[j] != LONGMAP_EMPTY) j = (j + 1) & (newcap - 1);
        nk[j] = m->keys[i];
        nv[j] = m->vals[i];
    }
    m->keys = nk;
    m->vals = nv;
    m->cap = newcap;
}

/* Returns 1 and stores the value when `key` is present. */
static int longmap_get(LongMap* m, int64_t key, int* out) {
    size_t j;
    if (m->cap == 0) return 0;
    j = longmap_hash(key) & (m->cap - 1);
    while (m->keys[j] != LONGMAP_EMPTY) {
        if (m->keys[j] == key) {
            *out = m->vals[j];
            return 1;
        }
        j = (j + 1) & (m->cap - 1);
    }
    return 0;
}

static void longmap_put(LongMap* m, int64_t key, int val) {
    size_t j;
    if (m->cap == 0 || (m->len + 1) * 4 >= m->cap * 3)
        longmap_rehash(m, m->cap != 0 ? m->cap * 2 : 64);
    j = longmap_hash(key) & (m->cap - 1);
    while (m->keys[j] != LONGMAP_EMPTY) {
        if (m->keys[j] == key) {
            m->vals[j] = val;
            return;
        }
        j = (j + 1) & (m->cap - 1);
    }
    m->keys[j] = key;
    m->vals[j] = val;
    m->len++;
}

/* ---------------------------------------------------------- data classes -- */

typedef struct Ctx Ctx;
typedef struct CGen CGen;

/* reference `JobParam`. */
typedef struct JobParam {
    Str name;
    Ty* ty;
    Str label; /* data == NULL: reference None */
    int is_inout;
    int is_variadic;
    Node* default_expr; /* NULL: reference None */
} JobParam;
typedef VEC(JobParam) JobParamVec;

/* reference `VarRef` (kind: frame | global | inout | static | localfn | temp). */
typedef struct VarRef {
    const char* kind;
    int slot;
    int depth;
    Ty* ty;
    Node* decl;      /* localfn: the FuncDecl */
    Str cname;       /* temp */
    TypeInfo* type_info;
    Str decl_name;   /* static: the member name */
} VarRef;

/* reference `Job`. */
typedef struct Job {
    Str cname;
    const char* kind; /* func | method | static | init | prop_get | prop_set |
                       * sub_get | sub_set | defaults | closure | defer | op |
                       * deinit */
    JobParamVec params;
    NodeVec body;
    Ty* ret_ty;
    int has_self;
    Ty* self_ty;
    TypeInfo* type_info;
    int mutating;
    int failable;
    Str defaults_cname;
    Str label;
    Node* decl;
    Ctx* parent_ctx;
    int is_init;
    int is_static;
    int is_operator;
    Str fixity;   /* data == NULL: None (reference default) */
    Str op_symbol;
    Str owner_name;
    /* Attributes reference sets outside the dataclass. */
    Str display_name;
    int synth_init;
    int closure_has_return;
    int static_slot; /* -1: reference None */
    Str observed_field;
    NodeVec observers;
} Job;
typedef VEC(Job*) JobPtrVec;

/* reference `ctx.temps` entries: `(name, indent_depth)`. */
typedef struct TempEntry {
    Str name;
    int depth;
    int block; /* lexical block id where the temp was declared */
} TempEntry;
typedef VEC(TempEntry) TempEntryVec;

/* reference `ctx.breaks` entries: `(break_label, continue_label_or_None, label)`.
 * An empty `Str` (data == NULL) is the reference implementation's None. */
typedef struct BreakTarget {
    Str brk;
    Str cont;
    Str label;
} BreakTarget;
typedef VEC(BreakTarget) BreakTargetVec;

typedef VEC(StrMap*) ScopeVec;
typedef VEC(int) IntVec;

/* Kinds of active cleanup tracked per `Ctx` (see `cleanup_kinds`). */
#define CG_CLEANUP_SCOPE 0 /* defer scope: SWIM_SCOPE_CLEANUP */
#define CG_CLEANUP_TRY 1   /* try frame: SWIM_TRY_CLEANUP */

/* reference `Ctx`. */
struct Ctx {
    CGen* cg;
    Str cname;
    const char* kind;
    Ctx* parent;
    Ty* ret_ty;
    Ty* self_ty;
    TypeInfo* type_info;
    int is_init;
    int failable;
    int is_static;
    int has_self;
    Emitter em;
    ScopeVec scopes;
    int nslots;
    int temp;
    int label_n;
    BreakTargetVec breaks;
    LongMap node_slots;
    LongMap pair_slots;
    TempEntryVec temps;
    int block_depth;
    /* Lexical block ids: `block_parents[id]` is the enclosing block (-1 for the
     * function body).  Temps record the block they were declared in, so exit
     * cleanups never reference a temporary whose block has already closed
     * (MSVC expands SWIM_TEMP_CLEANUP to a real reference). */
    IntVec block_parents;
    IntVec block_stack;
    int block_id;
    int block_seq;
    /* MSVC has no `__attribute__((cleanup))`, so the generator tracks the open
     * defer scopes and try frames here and emits explicit cleanup calls that
     * are no-ops on GCC/Clang.  `cleanup_depths` stores `breaks.len` when the
     * entry was opened, so `break`/`continue` only unwind entries opened inside
     * the target loop.  The three vectors are kept in lockstep. */
    StrVec cleanup_names;
    IntVec cleanup_kinds;  /* CG_CLEANUP_SCOPE | CG_CLEANUP_TRY */
    IntVec cleanup_depths;
    /* Active `SWIM_ITER_TEMP` loop iterators (name + `breaks.len` when the
     * loop was opened), for explicit MSVC frees. */
    StrVec iter_names;
    IntVec iter_depths;
    int is_main;
    Str proc_name;
    int res_n; /* unique name counter for `return` result locals */
};

/* reference: `all_fields()` yields `(FieldInfo, Ty)` pairs. */
typedef struct FieldAndTy {
    FieldInfo* field;
    Ty* ty;
} FieldAndTy;
typedef VEC(FieldAndTy) FieldAndTyVec;

/* reference `static_inits` entries: `(info, name, sv)` where sv is a FieldInfo
 * (computed properties are skipped). */
typedef struct StaticInit {
    TypeInfo* info;
    Str name;
    FieldInfo* field;
} StaticInit;
typedef VEC(StaticInit) StaticInitVec;

/* reference `raw_regs` entries: `(info, case_name, raw_value)` where raw_value is
 * an int, a str or an AST literal (or one synthesized by `collect_enum_raws`). */
typedef struct RawReg {
    TypeInfo* info;
    Str case_name;
    EnumRawValue value;
} RawReg;
typedef VEC(RawReg) RawRegVec;

/* reference `init_jobs[name]` entries: `(labels, cname, failable, param_types)`. */
typedef struct InitJobEntry {
    Str labels;
    Str cname;
    int failable;
    TyVec param_tys;
} InitJobEntry;
typedef VEC(InitJobEntry) InitJobEntryVec;

/* reference: a `(name, slot)` entry produced by `pattern_condition`. */
typedef struct BindingSlot {
    Str name;
    int slot;
} BindingSlot;
typedef VEC(BindingSlot) BindingSlotVec;

/* reference: the `(cond_code, bindings)` tuple `pattern_condition` returns. */
typedef struct PatternCond {
    Str code;
    BindingSlotVec bindings;
} PatternCond;

/* reference: `(pat, name, slot)` entries collected for `do`/`catch`. */
typedef struct BindSpec {
    Node* pattern;
    Str name;
    int slot;
} BindSpec;
typedef VEC(BindSpec) BindSpecVec;

/* reference: the `(pat, (cond, bindings))` pairs `gen_switch` evaluates first. */
typedef struct EvalPattern {
    Node* pattern;
    PatternCond cond;
} EvalPattern;
typedef VEC(EvalPattern) EvalPatternVec;

/* reference: a deferred inout writeback (`make_writeback`). */
typedef struct PendingWriteback {
    Node* target;
    Str cell;
} PendingWriteback;
typedef VEC(PendingWriteback) PendingWritebackVec;

/* reference: the `on_success` / `on_fail` lambdas passed to `emit_cond_chain`.
 * C has no closures, so a callback is described by a tag plus its captured
 * parts:
 *   CA_NONE        -> None (do nothing)
 *   CA_BLOCK       -> gen_block(body)
 *   CA_BLOCK_EMIT  -> gen_block(body) then line(text)
 *   CA_EMIT        -> line(text)
 */
typedef enum { CA_NONE, CA_BLOCK, CA_BLOCK_EMIT, CA_EMIT } CondActionKind;

typedef struct CondAction {
    CondActionKind kind;
    NodeVec* body;
    Str text;
} CondAction;

/* ------------------------------------------------------------------- CGen -- */

struct CGen {
    Node* module;
    Registry* reg;
    Str filename;
    Ctx* ctx;
    JobPtrVec jobs;
    int fn_counter;
    int tmp_counter;
    int closure_counter;
    /* emitted pieces */
    StrVec prologues;
    StrVec data_defs;
    StrVec data_names;
    StrMap* type_defs;     /* swim type desc name -> definition string */
    StrMap* ty_desc_names; /* type key -> desc name */
    StrVec fn_protos;
    StrVec fn_defs;
    StrVec registrations;
    int global_count;
    StrMap* global_slots; /* name -> int */
    StrMap* static_slots; /* composite (type, name) -> int */
    StaticInitVec static_inits;
    Ctx* main_ctx;
    TypeInfo* main_type_info;
    StrMap* user_desc; /* type name -> descriptor name */
    TypeInfoVec type_infos;
    RawRegVec raw_regs;
    int registration_needed;
    StrMap* string_literals;
    NodeVec main_stmts;
    NodeVec main_stmts_decls;
    StrMap* init_jobs;  /* type name -> InitJobEntryVec* */
    StrMap* globals_ty; /* name -> Ty* */
    Str registration_code;
    Str main_code;
};

/* ================================================================ Ctx ==== */

static Ctx* ctx_new_full(CGen* g, Str cname, const char* kind, Ctx* parent,
                         Ty* ret_ty, Ty* self_ty, TypeInfo* type_info,
                         int is_init, int failable, int is_static) {
    Ctx* c = aalloc(sizeof *c);
    memset(c, 0, sizeof *c);
    c->cg = g;
    c->cname = cname;
    c->kind = kind;
    c->parent = parent;
    c->ret_ty = ret_ty != NULL ? ret_ty : VOID;
    c->self_ty = self_ty;
    c->type_info = type_info;
    c->is_init = is_init;
    c->failable = failable;
    c->is_static = is_static;
    c->is_main = strcmp(kind, "main") == 0;
    em_init(&c->em);
    vec_init(&c->scopes);
    vec_push(&c->scopes, map_new());
    vec_init(&c->breaks);
    longmap_init(&c->node_slots);
    longmap_init(&c->pair_slots);
    vec_init(&c->temps);
    vec_init(&c->block_parents);
    vec_init(&c->block_stack);
    vec_push(&c->block_parents, -1);
    vec_init(&c->cleanup_names);
    vec_init(&c->cleanup_kinds);
    vec_init(&c->cleanup_depths);
    vec_init(&c->iter_names);
    vec_init(&c->iter_depths);
    c->proc_name = cs("");
    return c;
}

static Ctx* ctx_new(CGen* g, Str cname, const char* kind) {
    return ctx_new_full(g, cname, kind, NULL, VOID, NULL, NULL, 0, 0, 0);
}

static void ctx_push_scope(Ctx* c) { vec_push(&c->scopes, map_new()); }

static void ctx_pop_scope(Ctx* c) {
    if (c->scopes.len > 0) c->scopes.len--;
}

static void ctx_bind(Ctx* c, Str name, VarRef* ref) {
    map_put(c->scopes.data[c->scopes.len - 1], name, ref);
}

static VarRef* ctx_lookup(Ctx* c, Str name) {
    size_t i = c->scopes.len;
    while (i-- > 0) {
        VarRef* ref = map_get(c->scopes.data[i], name);
        if (ref != NULL) return ref;
    }
    return NULL;
}

static int ctx_new_slot(Ctx* c) {
    int idx = c->nslots;
    c->nslots += 1;
    return idx;
}

/* `slot_for_node(node)`: keyed by the node id. */
static int ctx_slot_for_node(Ctx* c, Node* node) {
    int slot;
    if (longmap_get(&c->node_slots, (int64_t)node->id, &slot)) return slot;
    slot = ctx_new_slot(c);
    longmap_put(&c->node_slots, (int64_t)node->id, slot);
    return slot;
}

/* `slot_for_node(node, key=(id(node), i))`: a separate key space (`id * 4096 +
 * i`, so it can never collide with the plain `id` map). */
static int ctx_slot_for_node_at(Ctx* c, Node* node, int i) {
    int64_t key;
    int slot;
    if (i < 0 || i >= 4096) die(0, 0, "internal: too many tuple names");
    key = (int64_t)node->id * 4096 + i;
    if (longmap_get(&c->pair_slots, key, &slot)) return slot;
    slot = ctx_new_slot(c);
    longmap_put(&c->pair_slots, key, slot);
    return slot;
}

static Str ctx_new_temp(Ctx* c) {
    Str name;
    TempEntry entry;
    c->temp += 1;
    name = strf("t%d", c->temp);
    em_line(&c->em, strf("SWIM_TEMP(%s);", name));
    entry.name = name;
    entry.depth = c->em.indent;
    entry.block = c->block_id;
    vec_push(&c->temps, entry);
    return name;
}

static Str ctx_new_label(Ctx* c, const char* prefix) {
    c->label_n += 1;
    return strf("%z%d", prefix, c->label_n);
}

static void ctx_line(Ctx* c, Str text) { em_line(&c->em, text); }
static void cl(Ctx* c, const char* text) { em_line(&c->em, cs(text)); }
static void ctx_push(Ctx* c) {
    c->block_seq += 1;
    vec_push(&c->block_parents, c->block_id);
    vec_push(&c->block_stack, c->block_seq);
    c->block_id = c->block_seq;
    em_push(&c->em);
}

static void ctx_pop(Ctx* c) {
    em_pop(&c->em);
    if (c->block_stack.len == 0) return;
    c->block_stack.len--;
    c->block_id = c->block_stack.len > 0
                      ? c->block_stack.data[c->block_stack.len - 1]
                      : 0;
}

/* 1 when `block` is the current lexical block or one of its ancestors. */
static int cg_block_active(Ctx* c, int block) {
    int id = c->block_id;
    for (;;) {
        if (id == block) return 1;
        if (id <= 0) return 0;
        id = c->block_parents.data[id];
    }
}

/* Push an active cleanup (defer scope or try frame), tagged with the current
 * `breaks` depth. */
static void cg_push_cleanup(Ctx* c, Str name, int kind) {
    vec_push(&c->cleanup_names, name);
    vec_push(&c->cleanup_kinds, kind);
    vec_push(&c->cleanup_depths, (int)c->breaks.len);
}

static void cg_pop_cleanup(Ctx* c) {
    if (c->cleanup_names.len == 0) return;
    c->cleanup_names.len--;
    c->cleanup_kinds.len--;
    c->cleanup_depths.len--;
}

/* The innermost active defer scope, or an empty `Str` when none is open. */
static Str cg_current_defer_scope(Ctx* c) {
    size_t i = c->cleanup_names.len;
    while (i-- > 0) {
        if (c->cleanup_kinds.data[i] == CG_CLEANUP_SCOPE)
            return c->cleanup_names.data[i];
    }
    return str_make(NULL, 0);
}

/* Emit the explicit cleanup calls for every entry opened deeper than `stop`
 * break targets, innermost first.  `stop` is -1 to unwind everything (a
 * `return`) or the index of the loop/switch that `break`/`continue` leaves.
 * The macros are `((void)0)` on GCC/Clang, where the cleanup attribute already
 * runs at the same point, so their behaviour is unchanged. */
static void cg_emit_cleanups(Ctx* c, int stop) {
    size_t i = c->cleanup_names.len;
    /* Function exit: release live temporaries and iterators and the frame as
     * well (no-ops on GCC/Clang where the cleanup attributes do it). */
    if (stop < 0) {
        size_t t = c->temps.len;
        while (t-- > 0) {
            /* Only temporaries lexically in scope here: one declared in a
             * closed inner block is no longer declared (MSVC expands the
             * cleanup to a real reference). */
            if (!cg_block_active(c, c->temps.data[t].block)) continue;
            ctx_line(c, strf("SWIM_TEMP_CLEANUP(%s);",
                             c->temps.data[t].name));
        }
        size_t it = c->iter_names.len;
        while (it-- > 0)
            ctx_line(c,
                     strf("SWIM_ITER_CLEANUP(%s);", c->iter_names.data[it]));
    }
    while (i-- > 0) {
        if ((int)c->cleanup_depths.data[i] <= stop) continue;
        if (c->cleanup_kinds.data[i] == CG_CLEANUP_SCOPE)
            ctx_line(c,
                     strf("SWIM_SCOPE_CLEANUP(%s);", c->cleanup_names.data[i]));
        else
            ctx_line(c,
                     strf("SWIM_TRY_CLEANUP(%s);", c->cleanup_names.data[i]));
    }
    if (stop < 0) cl(c, "SWIM_FRAME_CLEANUP(__fr);");
}

/* Explicit iterator frees when leaving nested loops on MSVC. */
static void cg_emit_iter_cleanups(Ctx* c, int stop, int include_self) {
    size_t i = c->iter_names.len;
    while (i-- > 0) {
        int depth = (int)c->iter_depths.data[i];
        if (depth > stop || (include_self && depth == stop))
            ctx_line(c,
                     strf("SWIM_ITER_CLEANUP(%s);", c->iter_names.data[i]));
    }
}

/* A value-returning function exit: materialise the retained result into a
 * plain local first (`expr` may still read `__fr` or a temporary), then run the
 * exit cleanups and return it.  This keeps ARC balanced on MSVC, where the
 * cleanup attributes do not exist. */
static void cg_ret_value(Ctx* c, Str expr) {
    Str res;
    c->res_n += 1;
    res = strf("__res%d", c->res_n);
    ctx_line(c, strf("SwimValue %s = SwimRetainResult(%s);", res, expr));
    cg_emit_cleanups(c, -1);
    ctx_line(c, strf("return %s;", res));
}

/* A void/bool function exit with the explicit MSVC cleanups. */
static void cg_ret_plain(Ctx* c, const char* text) {
    cg_emit_cleanups(c, -1);
    cl(c, text);
}

/* reference `VarRef(...)`: arena-allocated and shared by every `bind`. */
static VarRef* varref_new(const char* kind, int slot, int depth, Ty* ty,
                          Node* decl) {
    VarRef* r = aalloc(sizeof *r);
    memset(r, 0, sizeof *r);
    r->kind = kind;
    r->slot = slot;
    r->depth = depth;
    r->ty = ty;
    r->decl = decl;
    r->cname = str_make(NULL, 0);
    r->decl_name = str_make(NULL, 0);
    return r;
}

/* ========================================================== forward decls == */

static Str cg_ty_desc(CGen* g, Ty* ty);
static void cg_emit_job(CGen* g, Job* job);
static Str cg_gen_expr(CGen* g, Node* node, Ty* expected);
static void cg_gen_expr_into(CGen* g, Node* node, Str dst, Ty* expected);
static Str cg_expr_code(CGen* g, Node* node, Ty* expected);
static void cg_gen_stmt(CGen* g, Node* stmt);
static void cg_gen_stmts(CGen* g, NodeVec* stmts, Ctx* ctx);
static void cg_gen_block(CGen* g, NodeVec* stmts, Ctx* ctx);
static Str cg_read_self(CGen* g);
static Str cg_read_var(CGen* g, VarRef* ref);
static void cg_store_var(CGen* g, VarRef* ref, Str value);
static VarRef* cg_lookup_var(CGen* g, Str name);
static VarRef* cg_lookup_global(CGen* g, Str name);
static Ty* cg_ty_of_name(CGen* g, Str name);
static Ty* cg_type_name_of_expr(CGen* g, Node* node);
static Ty* cg_self_type(CGen* g, TypeInfo* info);
static Ty* cg_resolve_ty(CGen* g, Node* node);
static Str cg_coerce_temp(CGen* g, Str value, Ty* ty);
static void cg_gen_closure_into(CGen* g, Node* node, Str dst);
static Str cg_gen_closure(CGen* g, Node* node, Ty* expected);
static int cg_max_implicit_param(CGen* g, Node* node);
static void cg_gen_call(CGen* g, Node* node, Str dst, Ty* expected);
static void cg_gen_assign(CGen* g, Node* target, Str op, Node* value_node);
static Str cg_read_lvalue(CGen* g, Node* node);
static Str cg_string_literal(CGen* g, Node* node, Ty* expected);
static Str cg_magic_literal(CGen* g, Node* node);
static void cg_gen_local_func(CGen* g, Node* decl);
static void cg_pattern_condition(CGen* g, Node* pattern, Str subj,
                                 PatternCond* out);
static Str cg_binding_expr(CGen* g, Node* pattern, Str name, Str subj);
static Str cg_catch_condition(CGen* g, Node* clause, Str err);
static Job* cg_make_closure_job(CGen* g, NodeVec* body, JobParamVec* params,
                                Ty* ret_ty, Node* node, int implicit);
static void cg_gen_case_body(CGen* g, NodeVec* cases, size_t idx);
static Str cg_vn_args(StrVec* vals);
static Str cg_call_code(CGen* g, Node* node, StrVec* labels, StrVec* vals);
static Str cg_construct_code(CGen* g, Ty* ty, Str name, Str lbl, int argc,
                             StrVec* vals);
static Str cg_find_init_cname(CGen* g, TypeInfo* info, StrVec* labels,
                              int argc, int* failable);
static int cg_is_stored_field(CGen* g, Str name);
static TypeInfo* cg_instance_member_owner(CGen* g, Str name);
static TypeInfo* cg_static_func_owner(CGen* g, Str name);
static TypeInfo* cg_static_var_owner(CGen* g, Str name);
static int cg_extension_member_owner(CGen* g, Str name);

/* ============================================================ CGen utils == */

static void cg_error(CGen* g, const char* msg, Node* node) {
    int line = node != NULL ? node->line : 0;
    int col = node != NULL ? node->col : 0;
    (void)g;
    die(line, col, msg);
}

static Str cg_new_cname(CGen* g, Str hint) {
    g->fn_counter += 1;
    return strf("swf_%s_%d", c_ident(hint), g->fn_counter);
}

static Str cg_new_data_name(CGen* g, Str hint) {
    g->fn_counter += 1;
    return strf("swd_%s_%d", c_ident(hint), g->fn_counter);
}

/* reference: `self.reg.resolve_type(node, env or {})` with a `SwimError` catch
 * that falls back to UNKNOWN.  `types.c` never raises for a well-formed type
 * node, so the fallback has no counterpart here (the seed only accepts valid
 * input; see docs/cseed.md). */
static Ty* cg_resolve_ty(CGen* g, Node* node) {
    if (node == NULL) return UNKNOWN;
    return registry_resolve_type(g->reg, node, NULL);
}

/* `self.user_desc[info.name]` (a type descriptor for a non-protocol type). */
static Str user_desc_of(CGen* g, TypeInfo* info) {
    Str* name = map_get_str(g->user_desc, info->name);
    if (name == NULL) die(0, 0, "internal: missing user type descriptor");
    return *name;
}

/* reference `Ty.named(info.name, generics)` for `self_type`. */
static Ty* cg_self_type(CGen* g, TypeInfo* info) {
    (void)g;
    if (type_info_is_generic(info)) {
        size_t n = info->generic_params.len;
        Ty** args = aalloc((n != 0 ? n : 1) * sizeof *args);
        size_t i;
        for (i = 0; i < n; i++)
            args[i] = ty_generic(info->generic_params.data[i].e[0].s);
        return ty_named(info->name, args, n);
    }
    return ty_named0(info->name);
}

/* reference `type_env(info)`: the type's own generic parameters. */
static StrMap* cg_type_env(CGen* g, TypeInfo* info) {
    (void)g;
    return type_info_generic_env(info);
}

static Ty* cg_infer_literal_ty(Node* expr) {
    if (expr == NULL) return UNKNOWN;
    switch (expr->kind) {
    case NK_INT_LIT:
        return INT;
    case NK_FLOAT_LIT:
        return FLOAT;
    case NK_BOOL_LIT:
        return BOOL;
    case NK_STRING_LIT:
        return STRING;
    default:
        return UNKNOWN;
    }
}

static int is_type_node_kind(NodeKind kind) {
    return kind == NK_NAMED_TYPE || kind == NK_ARRAY_TYPE ||
           kind == NK_DICT_TYPE || kind == NK_OPTIONAL_TYPE ||
           kind == NK_TUPLE_TYPE || kind == NK_FUNC_TYPE ||
           kind == NK_INOUT_TYPE;
}

static int is_skipped_top_kind(NodeKind kind) {
    switch (kind) {
    case NK_STRUCT_DECL:
    case NK_CLASS_DECL:
    case NK_ENUM_DECL:
    case NK_PROTOCOL_DECL:
    case NK_TYPE_ALIAS_DECL:
    case NK_OPERATOR_DECL:
    case NK_PRECEDENCE_GROUP_DECL:
    case NK_IMPORT_DECL:
    case NK_EXTENSION_DECL:
    case NK_INIT_DECL:
    case NK_DEINIT_DECL:
    case NK_VAR_DECL:
        return 1;
    default:
        return 0;
    }
}

/* ------------------------------------ type descriptors and registration -- */

static void td_set(CGen* g, Str name, Str definition) {
    map_put_str(g->type_defs, name, definition);
}

/* `self.ty_desc(ty)`; `ty == NULL` is the reference implementation's None. */
static Str cg_ty_desc(CGen* g, Ty* ty) {
    Str key;
    Str name;
    const char* prim;
    if (ty == NULL) return cs("&SwimType_Generic");
    if (str_eq_cstr(ty->kind, "unknown") || str_eq_cstr(ty->kind, "any") ||
        str_eq_cstr(ty->kind, "generic")) {
        return str_eq_cstr(ty->kind, "generic") ? cs("&SwimType_Generic")
                                               : cs("&SwimType_Any");
    }
    prim = prim_desc_for(ty->kind);
    if (prim != NULL) return strf("&%z", prim);
    if (str_eq_cstr(ty->kind, "named")) {
        TypeInfo* info = map_get(g->reg->types, ty->name);
        if (info == NULL || str_eq_cstr(info->kind, "protocol"))
            return cs("&SwimType_Any");
        return strf("&%s", user_desc_of(g, info));
    }
    key = ty_to_str(ty);
    {
        Str* existing = map_get_str(g->ty_desc_names, key);
        if (existing != NULL) return strf("&%s", *existing);
    }
    name = cg_new_data_name(g, cs("ty"));
    map_put_str(g->ty_desc_names, key, name);
    vec_push(&g->data_names, name);
    /* Positional initializers in `SwimType` field order (MSVC has no
     * designated initializers): name, kind, parent, elem, key, value,
     * field_count, fields, case_count, cases, is_error, is_protocol,
     * is_generic.  Omitted trailing members are zero. */
    if (str_eq_cstr(ty->kind, "array")) {
        Str elem = cg_ty_desc(g, ty_elem(ty));
        td_set(g, name, strf("{ %s, SWIM_KIND_ARRAY, NULL, %s }",
                             c_string(key), elem));
    } else if (str_eq_cstr(ty->kind, "set")) {
        Str elem = cg_ty_desc(g, ty_elem(ty));
        td_set(g, name, strf("{ %s, SWIM_KIND_SET, NULL, %s }",
                             c_string(key), elem));
    } else if (str_eq_cstr(ty->kind, "dict")) {
        Str kd = cg_ty_desc(g, ty_dict_key(ty));
        Str vd = cg_ty_desc(g, ty_value(ty));
        td_set(g, name, strf("{ %s, SWIM_KIND_DICT, NULL, NULL, %s, %s }",
                             c_string(key), kd, vd));
    } else if (str_eq_cstr(ty->kind, "optional")) {
        Str inner = cg_ty_desc(g, ty_inner(ty));
        td_set(g, name, strf("{ %s, SWIM_KIND_OPTIONAL, NULL, %s }",
                             c_string(key), inner));
    } else if (str_eq_cstr(ty->kind, "tuple")) {
        StrVec fdefs;
        Str arr;
        size_t i;
        vec_init(&fdefs);
        for (i = 0; i < ty->args.len; i++) {
            Str label = i < ty->labels.len ? ty->labels.data[i]
                                           : strf("%d", (int)i);
            Str item = cg_ty_desc(g, ty->args.data[i]);
            vec_push(&fdefs, strf("{ %s, %s, 0, 0, 0 }", c_string(label),
                                  item));
        }
        if (fdefs.len != 0) {
            arr = cg_new_data_name(g, cs("tupf"));
            vec_push(&g->data_defs,
                     strf("static const SwimFieldDesc %s[] = { %s };", arr,
                          join_strs(&fdefs, ", ")));
        } else {
            arr = cs("NULL");
        }
        td_set(g, name,
               strf("{ %s, SWIM_KIND_TUPLE, NULL, NULL, NULL, NULL, %d, %s }",
                    c_string(key), (int)ty->args.len, arr));
    } else if (str_eq_cstr(ty->kind, "func")) {
        td_set(g, name, strf("{ %s, SWIM_KIND_CLOSURE }", c_string(key)));
    } else if (str_eq_cstr(ty->kind, "range")) {
        Str elem = cg_ty_desc(g, ty_elem(ty));
        td_set(g, name, strf("{ %s, SWIM_KIND_RANGE, NULL, %s }",
                             c_string(key), elem));
    } else {
        return cs("&SwimType_Any");
    }
    return strf("&%s", name);
}

static Str cg_add_data(CGen* g, Str text) {
    Str name = cg_new_data_name(g, cs("d"));
    vec_push(&g->data_defs,
             strf("static const SwimType* const %s[] = { %s };", name, text));
    return name;
}

static Str cg_params_array(CGen* g, TyVec* param_tys) {
    StrVec items;
    size_t i;
    if (param_tys->len == 0) return cs("NULL");
    vec_init(&items);
    for (i = 0; i < param_tys->len; i++)
        vec_push(&items, cg_ty_desc(g, param_tys->data[i]));
    return cg_add_data(g, join_strs(&items, ", "));
}

/* ================================================================ collect == */

static TyVec cg_param_types_of(FuncInfo* fi) {
    TyVec out;
    size_t i;
    vec_init(&out);
    for (i = 0; i < fi->params.len; i++) {
        Ty* ty = i < fi->param_types.len ? fi->param_types.data[i] : UNKNOWN;
        vec_push(&out, ty);
    }
    return out;
}

static JobParamVec cg_job_params(CGen* g, FuncInfo* fi) {
    TyVec tys = cg_param_types_of(fi);
    JobParamVec out;
    size_t i;
    (void)g;
    vec_init(&out);
    for (i = 0; i < fi->params.len; i++) {
        Node* p = fi->params.data[i];
        Node* pty = node_get_node(p, "ty");
        JobParam jp;
        jp.name = node_get_str(p, "name");
        jp.ty = i < tys.len ? tys.data[i] : UNKNOWN;
        jp.label = node_get_opt_str(p, "label");
        jp.is_inout = pty != NULL && pty->kind == NK_INOUT_TYPE;
        jp.is_variadic = node_get_bool(p, "is_variadic");
        jp.default_expr = node_get_node(p, "default");
        vec_push(&out, jp);
    }
    return out;
}

/* reference `JobParam(name=..., ty=..., label=..., is_inout=..., is_variadic=...)`
 * for the subscript/closure sites (no default). */
static JobParam job_param(Str name, Ty* ty, Str label, int is_inout,
                          int is_variadic) {
    JobParam p;
    p.name = name;
    p.ty = ty;
    p.label = label;
    p.is_inout = is_inout;
    p.is_variadic = is_variadic;
    p.default_expr = NULL;
    return p;
}

/* A zeroed `Job` without a generated name (the defaults job reuses its
 * parent's name with a `_def` suffix and does not consume a counter value). */
static Job* job_alloc(const char* kind) {
    Job* job = aalloc(sizeof *job);
    memset(job, 0, sizeof *job);
    job->cname = cs("");
    job->kind = kind;
    job->ret_ty = VOID;
    job->fixity = str_make(NULL, 0);
    job->op_symbol = cs("");
    job->owner_name = cs("");
    job->display_name = cs("");
    job->static_slot = -1;
    job->observed_field = str_make(NULL, 0);
    vec_init(&job->params);
    vec_init(&job->body);
    vec_init(&job->observers);
    return job;
}

/* `Job(cname=self.new_cname(hint), kind=kind, ...)` for the paths that go
 * through `make_job`: `display_name` is `hint`. */
static Job* job_new(CGen* g, const char* kind, Str hint) {
    Job* job = job_alloc(kind);
    job->cname = cg_new_cname(g, hint);
    job->display_name = hint;
    return job;
}

/* A `Job(...)` built directly by the port (closures and local functions);
 * `display_name` stays empty like the reference dataclass. */
static Job* job_new_plain(CGen* g, const char* kind, Str hint) {
    Job* job = job_alloc(kind);
    job->cname = cg_new_cname(g, hint);
    job->display_name = cs("");
    return job;
}

/* reference `make_job`: queue the defaults job (when any parameter has a default)
 * before the job itself. */
static Job* cg_make_job(CGen* g, Job* job) {
    size_t i;
    int has_default = 0;
    for (i = 0; i < job->params.len; i++) {
        if (job->params.data[i].default_expr != NULL) {
            has_default = 1;
            break;
        }
    }
    if (has_default) {
        Job* djob = job_alloc("defaults");
        djob->cname = strf("%s_def", job->cname);
        for (i = 0; i < job->params.len; i++) {
            JobParam* p = &job->params.data[i];
            JobParam dp;
            dp.name = p->name;
            dp.ty = p->ty;
            dp.label = p->label;
            dp.is_inout = p->is_inout;
            dp.is_variadic = 0;
            dp.default_expr = p->default_expr;
            vec_push(&djob->params, dp);
        }
        djob->ret_ty = VOID;
        djob->has_self = job->has_self;
        djob->self_ty = job->self_ty;
        djob->type_info = job->type_info;
        job->defaults_cname = djob->cname;
        vec_push(&g->jobs, djob);
    }
    vec_push(&g->jobs, job);
    return job;
}

static Str cg_labels_for(JobParamVec* params) {
    StrVec labels;
    size_t i;
    vec_init(&labels);
    for (i = 0; i < params->len; i++) {
        vec_push(&labels, params->data[i].label.data != NULL
                              ? params->data[i].label
                              : cs("_"));
    }
    return join_strs(&labels, ",");
}

static TyVec cg_param_tys(JobParamVec* params) {
    TyVec out;
    size_t i;
    vec_init(&out);
    for (i = 0; i < params->len; i++) vec_push(&out, params->data[i].ty);
    return out;
}

static int cg_variadic_index(JobParamVec* params) {
    size_t i;
    for (i = 0; i < params->len; i++) {
        if (params->data[i].is_variadic) return (int)i;
    }
    return -1;
}

static Str cg_defaults_ref(Job* job) {
    return job->defaults_cname.data != NULL ? job->defaults_cname : cs("NULL");
}

/* ------------------------------ registration ----------------------------- */

static Str cg_target_desc(CGen* g, TypeInfo* info, Str* ext_key) {
    static const struct {
        const char* name;
        const char* desc;
    } BUILTINS[] = {
        {"String", "&SwimType_String"}, {"Int", "&SwimType_Int"},
        {"Double", "&SwimType_Double"}, {"Bool", "&SwimType_Bool"},
        {"Character", "&SwimType_Char"}, {"Array", "&SwimType_Array"},
        {"Dictionary", "&SwimType_Dict"}, {"Set", "&SwimType_Set"},
    };
    size_t i;
    if (info != NULL) return strf("&%s", user_desc_of(g, info));
    if (ext_key != NULL) {
        for (i = 0; i < ARRAY_LEN(BUILTINS); i++) {
            if (str_eq_cstr(*ext_key, BUILTINS[i].name))
                return cs(BUILTINS[i].desc);
        }
    }
    return cs("&SwimType_Any");
}

static void cg_register_method(CGen* g, TypeInfo* info, Job* job, Str name,
                               int is_mutating, Str* ext_key) {
    Str target = cg_target_desc(g, info, ext_key);
    Str labels = cg_labels_for(&job->params);
    TyVec tys = cg_param_tys(&job->params);
    Str arr = cg_params_array(g, &tys);
    vec_push(&g->registrations,
             strf("SwimRegisterMethod(%s, %s, %s, %s, %d, %s, %s, %d, %d, 0, "
                  "1);",
                  target, c_string(name), c_string(labels), arr,
                  (int)job->params.len, job->cname, cg_defaults_ref(job),
                  cg_variadic_index(&job->params), is_mutating ? 1 : 0));
}

static void cg_register_static(CGen* g, TypeInfo* info, Job* job, Str name,
                               Str* ext_key) {
    Str target = cg_target_desc(g, info, ext_key);
    Str labels = cg_labels_for(&job->params);
    TyVec tys = cg_param_tys(&job->params);
    Str arr = cg_params_array(g, &tys);
    vec_push(&g->registrations,
             strf("SwimRegisterMethod(%s, %s, %s, %s, %d, %s, %s, %d, 0, 1, "
                  "0);",
                  target, c_string(name), c_string(labels), arr,
                  (int)job->params.len, job->cname, cg_defaults_ref(job),
                  cg_variadic_index(&job->params)));
}

static void cg_register_global(CGen* g, Job* job) {
    Str labels = cg_labels_for(&job->params);
    TyVec tys = cg_param_tys(&job->params);
    Str arr = cg_params_array(g, &tys);
    Str gname = job->decl != NULL ? node_get_str(job->decl, "name")
                                  : job->cname;
    vec_push(&g->registrations,
             strf("SwimRegisterGlobal(%s, %s, %s, %d, %s, %s, %d);",
                  c_string(gname), c_string(labels), arr,
                  (int)job->params.len, job->cname, cg_defaults_ref(job),
                  cg_variadic_index(&job->params)));
    g->registration_needed = 1;
}

static void cg_register_init(CGen* g, TypeInfo* info, Job* job) {
    InitJobEntry entry;
    InitJobEntryVec* jobs;
    Str target;
    Str labels;
    TyVec tys;
    Str arr;
    size_t i;

    entry.labels = cg_labels_for(&job->params);
    entry.cname = job->cname;
    entry.failable = job->failable;
    vec_init(&entry.param_tys);
    for (i = 0; i < job->params.len; i++)
        vec_push(&entry.param_tys, job->params.data[i].ty);
    jobs = map_get(g->init_jobs, info->name);
    if (jobs == NULL) {
        jobs = aalloc(sizeof *jobs);
        vec_init(jobs);
        map_put(g->init_jobs, info->name, jobs);
    }
    vec_push(jobs, entry);

    target = cg_target_desc(g, info, NULL);
    labels = cg_labels_for(&job->params);
    tys = cg_param_tys(&job->params);
    arr = cg_params_array(g, &tys);
    vec_push(&g->registrations,
             strf("SwimRegisterInit(%s, %s, %s, %d, %s, %s, %d, %d);", target,
                  c_string(labels), arr, (int)job->params.len, job->cname,
                  cg_defaults_ref(job), cg_variadic_index(&job->params),
                  job->failable ? 1 : 0));
}

static void cg_register_operator(CGen* g, Job* job) {
    TyVec tys = cg_param_tys(&job->params);
    Str arr = cg_params_array(g, &tys);
    Str fixity = job->fixity.data != NULL ? job->fixity : cs("infix");
    vec_push(&g->registrations,
             strf("SwimRegisterOperator(%s, %s, %s, %d, %s);",
                  c_string(fixity), c_string(job->op_symbol), arr,
                  (int)job->params.len, job->cname));
    g->registration_needed = 1;
}

static void cg_register_prop(CGen* g, TypeInfo* info, Str name, Job* getter,
                             Job* setter, Str* ext_key) {
    Str target = cg_target_desc(g, info, ext_key);
    vec_push(&g->registrations,
             strf("SwimRegisterProp(%s, %s, %s, %s);", target,
                  c_string(name),
                  getter != NULL ? getter->cname : cs("NULL"),
                  setter != NULL ? setter->cname : cs("NULL")));
}

static void cg_register_static_prop(CGen* g, TypeInfo* info, Str name,
                                    Job* getter, Job* setter) {
    Str target = cg_target_desc(g, info, NULL);
    vec_push(&g->registrations,
             strf("SwimRegisterStaticProp(%s, %s, %s, %s);", target,
                  c_string(name),
                  getter != NULL ? getter->cname : cs("NULL"),
                  setter != NULL ? setter->cname : cs("NULL")));
}

static void cg_register_deinit(CGen* g, TypeInfo* info, Job* job) {
    Str target = cg_target_desc(g, info, NULL);
    vec_push(&g->registrations,
             strf("SwimRegisterDeinit(%s, %s);", target, job->cname));
}

static void cg_register_subscript(CGen* g, TypeInfo* info, Job* job, Str name,
                                  int is_static, Str* ext_key) {
    Str target = cg_target_desc(g, info, ext_key);
    StrVec under;
    Str labels;
    TyVec tys = cg_param_tys(&job->params);
    Str arr;
    size_t i;
    vec_init(&under);
    for (i = 0; i < job->params.len; i++) vec_push(&under, cs("_"));
    labels = join_strs(&under, ",");
    arr = cg_params_array(g, &tys);
    vec_push(&g->registrations,
             strf("SwimRegisterMethod(%s, %s, %s, %s, %d, %s, %s, %d, 0, %d, "
                  "%d);",
                  target, c_string(name), c_string(labels), arr,
                  (int)job->params.len, job->cname, cg_defaults_ref(job),
                  cg_variadic_index(&job->params), is_static ? 1 : 0,
                  is_static ? 0 : 1));
}

/* ------------------------------- members -------------------------------- */

/* reference `collect_computed(info, cp, name)` (`cp` is not static). */
static void cg_collect_computed(CGen* g, TypeInfo* info, ComputedProp* cp,
                                Str name) {
    Ty* self_ty = cg_self_type(g, info);
    NodeVec getter_body;
    NodeVec setter_body;
    Str setter_param = cs("newValue");
    int has_setter = 0;
    Job* getter;
    Job* setter = NULL;
    size_t i;
    vec_init(&getter_body);
    vec_init(&setter_body);
    for (i = 0; i < cp->accessors.len; i++) {
        Node* acc = cp->accessors.data[i];
        Str kind = node_get_str(acc, "kind");
        if (str_eq_cstr(kind, "get")) {
            getter_body = *node_get_nodes(acc, "body");
        } else if (str_eq_cstr(kind, "set")) {
            Str p = node_get_opt_str(acc, "param");
            has_setter = 1;
            setter_body = *node_get_nodes(acc, "body");
            if (p.data != NULL && p.len != 0) setter_param = p;
        }
    }
    if (cp->is_static) {
        getter = job_new(g, "prop_get", name);
        getter->body = getter_body;
        getter->ret_ty = cp->ty;
        getter->has_self = 1;
        getter->type_info = info;
        getter = cg_make_job(g, getter);
        if (has_setter) {
            setter = job_new(g, "prop_set", name);
            vec_push(&setter->params,
                     job_param(setter_param, cp->ty, str_make(NULL, 0), 0, 0));
            setter->body = setter_body;
            setter->ret_ty = VOID;
            setter->has_self = 1;
            setter->type_info = info;
            setter = cg_make_job(g, setter);
        }
        cg_register_static_prop(g, info, name, getter, setter);
        return;
    }
    getter = job_new(g, "prop_get", name);
    getter->body = getter_body;
    getter->ret_ty = cp->ty;
    getter->has_self = 1;
    getter->self_ty = self_ty;
    getter->type_info = info;
    getter = cg_make_job(g, getter);
    if (has_setter) {
        setter = job_new(g, "prop_set", name);
        vec_push(&setter->params,
                 job_param(setter_param, cp->ty, str_make(NULL, 0), 0, 0));
        setter->body = setter_body;
        setter->ret_ty = VOID;
        setter->has_self = 1;
        setter->self_ty = self_ty;
        setter->type_info = info;
        setter = cg_make_job(g, setter);
    }
    cg_register_prop(g, info, name, getter, setter, NULL);
}

/* reference `collect_static_computed(info, sv, name)`. */
static void cg_collect_static_computed(CGen* g, TypeInfo* info,
                                       ComputedProp* cp, Str name) {
    NodeVec getter_body;
    NodeVec setter_body;
    int has_setter = 0;
    Job* getter;
    Job* setter = NULL;
    size_t i;
    vec_init(&getter_body);
    vec_init(&setter_body);
    for (i = 0; i < cp->accessors.len; i++) {
        Node* acc = cp->accessors.data[i];
        Str kind = node_get_str(acc, "kind");
        if (str_eq_cstr(kind, "get")) {
            getter_body = *node_get_nodes(acc, "body");
        } else if (str_eq_cstr(kind, "set")) {
            has_setter = 1;
            setter_body = *node_get_nodes(acc, "body");
        }
    }
    getter = job_new(g, "prop_get", name);
    getter->body = getter_body;
    getter->ret_ty = cp->ty;
    getter->has_self = 1;
    getter->type_info = info;
    getter = cg_make_job(g, getter);
    if (has_setter) {
        setter = job_new(g, "prop_set", name);
        vec_push(&setter->params,
                 job_param(cs("newValue"), cp->ty, str_make(NULL, 0), 0, 0));
        setter->body = setter_body;
        setter->ret_ty = VOID;
        setter->has_self = 1;
        setter->type_info = info;
        setter = cg_make_job(g, setter);
    }
    cg_register_static_prop(g, info, name, getter, setter);
}

/* reference `collect_static_stored(info, name, decl)` for a `FieldInfo`. */
static void cg_collect_static_stored(CGen* g, TypeInfo* info, Str name,
                                     FieldInfo* decl) {
    Ty* ty = decl->ty != NULL ? decl->ty : UNKNOWN;
    Node* def = decl->default_expr;
    Job* getter;
    Job* setter = NULL;
    if (str_eq_cstr(ty->kind, "unknown") && def != NULL)
        ty = cg_infer_literal_ty(def);
    getter = job_new(g, "prop_get", name);
    getter->ret_ty = ty;
    getter->has_self = 1;
    getter->type_info = info;
    getter = cg_make_job(g, getter);
    getter->static_slot =
        map_get_int(g->static_slots, static_slot_key(info->name, name), -1);
    if (!decl->is_let) {
        setter = job_new(g, "prop_set", name);
        vec_push(&setter->params,
                 job_param(cs("newValue"), ty, str_make(NULL, 0), 0, 0));
        setter->ret_ty = VOID;
        setter->has_self = 1;
        setter->type_info = info;
        setter = cg_make_job(g, setter);
        setter->static_slot =
            map_get_int(g->static_slots, static_slot_key(info->name, name),
                        -1);
    }
    cg_register_static_prop(g, info, name, getter, setter);
}

/* reference `collect_observed(info, f, env)`. */
static void cg_collect_observed(CGen* g, TypeInfo* info, FieldInfo* f) {
    Ty* ty = f->ty != NULL ? f->ty : UNKNOWN;
    Ty* self_ty = cg_self_type(g, info);
    Job* getter;
    Job* setter;
    if (str_eq_cstr(ty->kind, "unknown") && f->default_expr != NULL)
        ty = cg_infer_literal_ty(f->default_expr);
    getter = job_new(g, "prop_get", f->name);
    getter->ret_ty = ty;
    getter->has_self = 1;
    getter->self_ty = self_ty;
    getter->type_info = info;
    getter = cg_make_job(g, getter);
    getter->observed_field = f->name;
    setter = job_new(g, "prop_set", f->name);
    vec_push(&setter->params,
             job_param(cs("newValue"), ty, str_make(NULL, 0), 0, 0));
    setter->ret_ty = VOID;
    setter->has_self = 1;
    setter->self_ty = self_ty;
    setter->type_info = info;
    setter = cg_make_job(g, setter);
    setter->observed_field = f->name;
    setter->observers = f->observers;
    cg_register_prop(g, info, f->name, getter, setter, NULL);
}

/* reference `collect_subscript(info, si, env, self_ty, ext_key)`. */
static void cg_collect_subscript(CGen* g, TypeInfo* info, SubscriptInfo* si,
                                 Ty* self_ty, Str* ext_key) {
    JobParamVec params;
    NodeVec getter_body;
    NodeVec setter_body;
    int has_setter = 0;
    Job* getter;
    size_t i;
    vec_init(&params);
    vec_init(&getter_body);
    vec_init(&setter_body);
    for (i = 0; i < si->params.len; i++) {
        Node* p = si->params.data[i];
        Node* pty = node_get_node(p, "ty");
        vec_push(&params,
                 job_param(node_get_str(p, "name"),
                           i < si->param_types.len ? si->param_types.data[i]
                                                   : UNKNOWN,
                           node_get_opt_str(p, "label"),
                           pty != NULL && pty->kind == NK_INOUT_TYPE,
                           node_get_bool(p, "is_variadic")));
    }
    for (i = 0; i < si->accessors.len; i++) {
        Node* acc = si->accessors.data[i];
        Str kind = node_get_str(acc, "kind");
        if (str_eq_cstr(kind, "get")) {
            getter_body = *node_get_nodes(acc, "body");
        } else if (str_eq_cstr(kind, "set")) {
            has_setter = 1;
            setter_body = *node_get_nodes(acc, "body");
        }
    }
    getter = job_new(g, "sub_get", cs("sub"));
    getter->params = params;
    getter->body = getter_body;
    getter->ret_ty = si->ret;
    getter->has_self = !si->is_static;
    getter->self_ty = self_ty;
    getter->type_info = info;
    getter = cg_make_job(g, getter);
    cg_register_subscript(g, info, getter, cs("__sub_get"), si->is_static,
                          ext_key);
    if (has_setter) {
        Job* setter = job_new(g, "sub_set", cs("sub"));
        setter->params = params;
        vec_push(&setter->params,
                 job_param(cs("newValue"), si->ret, str_make(NULL, 0), 0, 0));
        setter->body = setter_body;
        setter->ret_ty = VOID;
        setter->has_self = !si->is_static;
        setter->self_ty = self_ty;
        setter->type_info = info;
        setter = cg_make_job(g, setter);
        cg_register_subscript(g, info, setter, cs("__sub_set"),
                              si->is_static, ext_key);
    }
}

/* reference `collect_enum_raws(info, env)`. */
static void cg_collect_enum_raws(CGen* g, TypeInfo* info) {
    int64_t running = 0;
    Str raw_kind = info->raw_type != NULL ? info->raw_type->kind
                                          : str_make(NULL, 0);
    size_t i;
    for (i = 0; i < info->enum_cases.len; i++) {
        EnumCaseInfo* ec = info->enum_cases.data[i];
        RawReg rr;
        if (ec->has_assoc) continue;
        rr.info = info;
        rr.case_name = ec->name;
        if (ec->raw_value.kind != ENUM_RAW_NONE) {
            rr.value = ec->raw_value;
            vec_push(&g->raw_regs, rr);
            if (is_int_kind(raw_kind) && ec->raw_value.kind == ENUM_RAW_EXPR &&
                ec->raw_value.expr != NULL &&
                ec->raw_value.expr->kind == NK_INT_LIT) {
                Str text =
                    strip_underscores(node_get_str(ec->raw_value.expr, "text"));
                char* buf = aalloc(text.len + 1);
                char* end = NULL;
                long long parsed = 0;
                if (text.len != 0) memcpy(buf, text.data, text.len);
                buf[text.len] = '\0';
                parsed = strtoll(buf, &end, 10);
                if (end != NULL && end != buf && *end == '\0')
                    running = (int64_t)parsed;
            }
            running += 1;
        } else if (is_int_kind(raw_kind)) {
            Node* lit = node_new(NK_INT_LIT, 0, 0);
            node_set_str(lit, "text", strf("%d", (int)running));
            rr.value.kind = ENUM_RAW_EXPR;
            rr.value.expr = lit;
            rr.value.int_value = 0;
            rr.value.string_value = str_make(NULL, 0);
            vec_push(&g->raw_regs, rr);
            running += 1;
        } else if (str_eq_cstr(raw_kind, "string")) {
            Node* lit = node_new(NK_STRING_LIT, 0, 0);
            node_add_tuple(lit, "parts", tuple_ss(cs("text"), ec->name));
            rr.value.kind = ENUM_RAW_EXPR;
            rr.value.expr = lit;
            rr.value.int_value = 0;
            rr.value.string_value = str_make(NULL, 0);
            vec_push(&g->raw_regs, rr);
        }
    }
}

static void cg_collect_inits(CGen* g, TypeInfo* info, StrMap* env) {
    Ty* self_ty = cg_self_type(g, info);
    size_t i;
    if (info->inits.len != 0) {
        for (i = 0; i < info->inits.len; i++) {
            FuncInfo* fi = info->inits.data[i];
            JobParamVec params = cg_job_params(g, fi);
            Job* job = job_new(g, "init", cs("init"));
            job->params = params;
            job->body = fi->body;
            job->ret_ty = fi->failable ? BOOL : VOID;
            job->has_self = 1;
            job->self_ty = self_ty;
            job->type_info = info;
            job->failable = fi->failable;
            job->decl = fi->decl;
            job->is_init = 1;
            job = cg_make_job(g, job);
            cg_register_init(g, info, job);
        }
        return;
    }
    /* synthesized memberwise initializer for structs, default for classes */
    {
        JobParamVec params;
        Job* job;
        vec_init(&params);
        if (str_eq_cstr(info->kind, "struct")) {
            size_t k;
            for (k = 0; k < info->fields.len; k++) {
                FieldInfo* f = info->fields.data[k];
                if (f->is_static) continue;
                vec_push(&params,
                         job_param(f->name, substitute(f->ty, env), f->name,
                                   0, 0));
                params.data[params.len - 1].default_expr = f->default_expr;
            }
        }
        job = job_new(g, "init", cs("new"));
        job->params = params;
        job->ret_ty = VOID;
        job->has_self = 1;
        job->self_ty = self_ty;
        job->type_info = info;
        job->is_init = 1;
        job = cg_make_job(g, job);
        job->synth_init = 1;
        cg_register_init(g, info, job);
    }
}

static void cg_collect_type(CGen* g, TypeInfo* info) {
    Ty* self_ty = cg_self_type(g, info);
    StrMap* env = cg_type_env(g, info);
    size_t i;
    size_t j;

    /* instance methods */
    for (i = 0; i < map_len(info->methods); i++) {
        Str name = map_key_at(info->methods, i);
        FuncVec* fis = map_value_at(info->methods, i);
        for (j = 0; j < fis->len; j++) {
            FuncInfo* fi = fis->data[j];
            JobParamVec params = cg_job_params(g, fi);
            Job* job = job_new(g, "method", name);
            job->params = params;
            job->body = fi->body;
            job->ret_ty = fi->ret;
            job->has_self = 1;
            job->self_ty = self_ty;
            job->type_info = info;
            job->mutating = fi->is_mutating;
            job->decl = fi->decl;
            job = cg_make_job(g, job);
            job->owner_name = info->name;
            cg_register_method(g, info, job, name, fi->is_mutating, NULL);
        }
    }
    /* static methods */
    for (i = 0; i < map_len(info->static_funcs); i++) {
        Str name = map_key_at(info->static_funcs, i);
        FuncVec* fis = map_value_at(info->static_funcs, i);
        for (j = 0; j < fis->len; j++) {
            FuncInfo* fi = fis->data[j];
            JobParamVec params = cg_job_params(g, fi);
            Job* job = job_new(g, "static", name);
            job->params = params;
            job->body = fi->body;
            job->ret_ty = fi->ret;
            job->type_info = info;
            job->decl = fi->decl;
            job->is_static = 1;
            job->is_operator = fi->is_operator;
            job->fixity = fi->operator_fixity;
            job->op_symbol = fi->name;
            job = cg_make_job(g, job);
            job->owner_name = info->name;
            if (fi->is_operator) {
                cg_register_operator(g, job);
            } else {
                cg_register_static(g, info, job, name, NULL);
            }
        }
    }
    /* initializers */
    if (!str_eq_cstr(info->kind, "enum")) cg_collect_inits(g, info, env);
    /* computed properties */
    for (i = 0; i < map_len(info->computed); i++) {
        Str name = map_key_at(info->computed, i);
        cg_collect_computed(g, info, map_value_at(info->computed, i), name);
    }
    /* static computed / stored variables */
    for (i = 0; i < map_len(info->static_vars); i++) {
        Str name = map_key_at(info->static_vars, i);
        StaticVarInfo* sv = map_value_at(info->static_vars, i);
        if (sv->is_computed) {
            cg_collect_static_computed(g, info, sv->computed, name);
        } else {
            cg_collect_static_stored(g, info, name, sv->field);
        }
    }
    /* observed stored properties */
    for (i = 0; i < info->fields.len; i++) {
        FieldInfo* f = info->fields.data[i];
        if (f->observers.len != 0) cg_collect_observed(g, info, f);
    }
    /* subscripts */
    for (i = 0; i < info->subscripts.len; i++)
        cg_collect_subscript(g, info, info->subscripts.data[i], self_ty, NULL);
    /* deinitializers (classes only, inherited ones run from the runtime) */
    if (info->deinit != NULL) {
        Job* job = job_new(g, "deinit", cs("deinit"));
        job->body = *node_get_nodes(info->deinit, "body");
        job->ret_ty = VOID;
        job->has_self = 1;
        job->self_ty = self_ty;
        job->type_info = info;
        job->decl = info->deinit;
        job = cg_make_job(g, job);
        cg_register_deinit(g, info, job);
    }
    /* enum raw values */
    if (str_eq_cstr(info->kind, "enum")) cg_collect_enum_raws(g, info);
}

static void cg_collect_free_func(CGen* g, Node* decl) {
    FuncInfo* fi = NULL;
    Str name = node_get_str(decl, "name");
    FuncVec* cands = map_get(g->reg->global_funcs, name);
    size_t i;
    JobParamVec params;
    Job* job;
    if (cands != NULL) {
        for (i = 0; i < cands->len; i++) {
            if (cands->data[i]->decl == decl) {
                fi = cands->data[i];
                break;
            }
        }
    }
    if (fi == NULL) return;
    params = cg_job_params(g, fi);
    job = job_new(g, "func", name);
    job->params = params;
    job->body = fi->body;
    job->ret_ty = fi->ret;
    job->decl = decl;
    job->is_operator = fi->is_operator;
    job->fixity = fi->operator_fixity;
    job->op_symbol = fi->name;
    job = cg_make_job(g, job);
    if (fi->is_operator) {
        cg_register_operator(g, job);
    } else {
        cg_register_global(g, job);
    }
}

static Ty* cg_extension_self_ty(CGen* g, Str key) {
    TypeInfo* info = map_get(g->reg->types, key);
    static const struct {
        const char* name;
        int kind; /* 0 primitive, 1 array, 2 dict, 3 set */
    } BUILTINS[] = {
        {"String", 0},    {"Int", 0},   {"Double", 0}, {"Bool", 0},
        {"Character", 0}, {"Array", 1}, {"Dictionary", 2}, {"Set", 3},
    };
    size_t i;
    if (info != NULL) return cg_self_type(g, info);
    for (i = 0; i < ARRAY_LEN(BUILTINS); i++) {
        if (!str_eq_cstr(key, BUILTINS[i].name)) continue;
        switch (BUILTINS[i].kind) {
        case 1:
            return ty_array(ty_generic(cs("T")));
        case 2:
            return ty_dict(ty_generic(cs("K")), ty_generic(cs("V")));
        case 3:
            return ty_set(ty_generic(cs("T")));
        default:
            break;
        }
        if (str_eq_cstr(key, "String")) return STRING;
        if (str_eq_cstr(key, "Int")) return INT;
        if (str_eq_cstr(key, "Double")) return FLOAT;
        if (str_eq_cstr(key, "Bool")) return BOOL;
        if (str_eq_cstr(key, "Character")) return CHAR;
    }
    return UNKNOWN;
}

static void cg_collect_extension_members(CGen* g, ExtensionInfo* ext,
                                         TypeInfo* info, Str key) {
    Ty* self_ty = info == NULL ? cg_extension_self_ty(g, key)
                               : cg_self_type(g, info);
    size_t i;
    size_t j;
    for (i = 0; i < map_len(ext->methods); i++) {
        Str name = map_key_at(ext->methods, i);
        FuncVec* fis = map_value_at(ext->methods, i);
        for (j = 0; j < fis->len; j++) {
            FuncInfo* fi = fis->data[j];
            JobParamVec params = cg_job_params(g, fi);
            Job* job = job_new(g, "method", name);
            job->params = params;
            job->body = fi->body;
            job->ret_ty = fi->ret;
            job->has_self = 1;
            job->self_ty = self_ty;
            job->type_info = info;
            job->mutating = fi->is_mutating;
            job->decl = fi->decl;
            job = cg_make_job(g, job);
            cg_register_method(g, info, job, name, fi->is_mutating, &key);
        }
    }
    for (i = 0; i < map_len(ext->static_funcs); i++) {
        Str name = map_key_at(ext->static_funcs, i);
        FuncVec* fis = map_value_at(ext->static_funcs, i);
        for (j = 0; j < fis->len; j++) {
            FuncInfo* fi = fis->data[j];
            JobParamVec params = cg_job_params(g, fi);
            Job* job = job_new(g, "static", name);
            job->params = params;
            job->body = fi->body;
            job->ret_ty = fi->ret;
            job->type_info = info;
            job->is_static = 1;
            job->is_operator = fi->is_operator;
            job->fixity = fi->operator_fixity;
            job->op_symbol = fi->name;
            job = cg_make_job(g, job);
            if (fi->is_operator) {
                cg_register_operator(g, job);
            } else {
                cg_register_static(g, info, job, name, &key);
            }
        }
    }
    for (i = 0; i < map_len(ext->computed); i++) {
        Str name = map_key_at(ext->computed, i);
        ComputedProp* cp = map_value_at(ext->computed, i);
        NodeVec getter_body;
        Job* getter;
        size_t k;
        vec_init(&getter_body);
        for (k = 0; k < cp->accessors.len; k++) {
            Node* acc = cp->accessors.data[k];
            if (str_eq_cstr(node_get_str(acc, "kind"), "get"))
                getter_body = *node_get_nodes(acc, "body");
        }
        getter = job_new(g, "prop_get", name);
        getter->body = getter_body;
        getter->ret_ty = cp->ty;
        getter->has_self = 1;
        getter->self_ty = self_ty;
        getter->type_info = info;
        getter = cg_make_job(g, getter);
        cg_register_prop(g, info, name, getter, NULL, &key);
    }
    for (i = 0; i < ext->subscripts.len; i++)
        cg_collect_subscript(g, info, ext->subscripts.data[i], self_ty, &key);
    for (i = 0; i < ext->inits.len; i++) {
        FuncInfo* fi = ext->inits.data[i];
        JobParamVec params = cg_job_params(g, fi);
        Job* job = job_new(g, "init", cs("init"));
        job->params = params;
        job->body = fi->body;
        job->ret_ty = fi->failable ? BOOL : VOID;
        job->has_self = 1;
        job->self_ty = self_ty;
        job->type_info = info;
        job->failable = fi->failable;
        job->decl = fi->decl;
        job->is_init = 1;
        job = cg_make_job(g, job);
        cg_register_init(g, info, job);
    }
}

static void cg_collect_extension(CGen* g, Str key, ExtensionInfo* ext) {
    TypeInfo* info = map_get(g->reg->types, key);
    size_t i;
    if (info != NULL && str_eq_cstr(info->kind, "protocol")) {
        for (i = 0; i < map_len(g->reg->types); i++) {
            TypeInfo* target = map_value_at(g->reg->types, i);
            StrVec conformances;
            int found = 0;
            size_t k;
            if (str_eq_cstr(target->kind, "protocol")) continue;
            conformances = type_info_all_conformances(target);
            for (k = 0; k < conformances.len; k++) {
                if (str_eq(conformances.data[k], key)) {
                    found = 1;
                    break;
                }
            }
            if (found) cg_collect_extension_members(g, ext, target, key);
        }
        return;
    }
    cg_collect_extension_members(g, ext, info, key);
}

static void cg_collect(CGen* g) {
    StrMap* types = g->reg->types;
    size_t i;
    /* 1. user type descriptors */
    for (i = 0; i < map_len(types); i++) {
        TypeInfo* info = map_value_at(types, i);
        Str cname;
        if (str_eq_cstr(info->kind, "protocol")) continue;
        cname = strf("T_%s", c_ident(info->name));
        map_put_str(g->user_desc, info->name, cname);
        vec_push(&g->data_names, cname);
        vec_push(&g->type_infos, info);
    }
    /* 2. global slots: top-level vars, then static vars */
    {
        NodeVec* decls = node_get_nodes(g->module, "decls");
        for (i = 0; i < decls->len; i++) {
            Node* decl = decls->data[i];
            Str name;
            if (decl->kind != NK_VAR_DECL) continue;
            name = node_get_str(decl, "name");
            if (map_has(g->global_slots, name)) continue;
            map_put_int(g->global_slots, name, g->global_count);
            g->global_count += 1;
        }
    }
    for (i = 0; i < map_len(types); i++) {
        TypeInfo* info = map_value_at(types, i);
        size_t j;
        if (str_eq_cstr(info->kind, "protocol")) continue;
        for (j = 0; j < map_len(info->static_vars); j++) {
            Str name = map_key_at(info->static_vars, j);
            Str key = static_slot_key(info->name, name);
            if (map_has(g->static_slots, key)) continue;
            map_put_int(g->static_slots, key, g->global_count);
            g->global_count += 1;
        }
    }
    /* 3. type metadata + member jobs */
    for (i = 0; i < g->type_infos.len; i++)
        cg_collect_type(g, g->type_infos.data[i]);
    /* 4. extensions */
    for (i = 0; i < map_len(g->reg->extensions); i++) {
        Str key = map_key_at(g->reg->extensions, i);
        ExtensionInfo* ext = map_value_at(g->reg->extensions, i);
        cg_collect_extension(g, key, ext);
    }
    /* 5. top-level items */
    {
        NodeVec* items = node_get_nodes(g->module, "top_items");
        for (i = 0; i < items->len; i++) {
            Node* item = items->data[i];
            if (item->kind == NK_VAR_DECL) {
                vec_push(&g->main_stmts_decls, item);
            } else if (item->kind == NK_FUNC_DECL) {
                cg_collect_free_func(g, item);
            } else if (is_skipped_top_kind(item->kind)) {
                continue;
            } else {
                vec_push(&g->main_stmts, item);
            }
        }
    }
    /* 6. static var initialisation */
    for (i = 0; i < map_len(types); i++) {
        TypeInfo* info = map_value_at(types, i);
        size_t j;
        if (str_eq_cstr(info->kind, "protocol")) continue;
        for (j = 0; j < map_len(info->static_vars); j++) {
            StaticVarInfo* sv = map_value_at(info->static_vars, j);
            StaticInit si;
            if (sv->is_computed) continue;
            si.info = info;
            si.name = map_key_at(info->static_vars, j);
            si.field = sv->field;
            vec_push(&g->static_inits, si);
        }
    }
    if (g->reg->main_type.data != NULL)
        g->main_type_info = map_get(types, g->reg->main_type);
}

/* =============================================================== emission == */

/* reference `all_fields(info)`: flattened stored fields (base class fields
 * first). */
static FieldAndTyVec cg_all_fields(CGen* g, TypeInfo* info) {
    TypeInfoVec chain;
    FieldAndTyVec out;
    size_t i;
    size_t j;
    (void)g;
    vec_init(&chain);
    vec_init(&out);
    {
        TypeInfo* cur = info;
        while (cur != NULL) {
            vec_push(&chain, cur);
            cur = cur->superclass;
        }
    }
    for (i = chain.len; i-- > 0;) {
        TypeInfo* t = chain.data[i];
        StrMap* env = t->generic_params.len != 0 ? type_info_generic_env(t)
                                                 : NULL;
        for (j = 0; j < t->fields.len; j++) {
            FieldInfo* f = t->fields.data[j];
            FieldAndTy ft;
            if (f->is_static) continue;
            ft.field = f;
            ft.ty = env != NULL ? substitute(f->ty, env)
                                : (f->ty != NULL ? f->ty : UNKNOWN);
            if (str_eq_cstr(ft.ty->kind, "unknown") && f->default_expr != NULL)
                ft.ty = cg_infer_literal_ty(f->default_expr);
            vec_push(&out, ft);
        }
    }
    return out;
}

static void cg_emit_user_types(CGen* g) {
    size_t i;
    for (i = 0; i < g->type_infos.len; i++) {
        TypeInfo* info = g->type_infos.data[i];
        Str cname = user_desc_of(g, info);
        FieldAndTyVec fields = cg_all_fields(g, info);
        StrVec field_defs;
        Str fields_ref;
        Str cases_ref;
        Str parent;
        Str kind;
        size_t j;

        vec_init(&field_defs);
        for (j = 0; j < fields.len; j++) {
            FieldInfo* f = fields.data[j].field;
            Ty* fty = fields.data[j].ty;
            /* `SwimFieldDesc`: name, type, weak, unowned, optional. */
            vec_push(&field_defs,
                     strf("{ %s, %s, %d, %d, %d }", c_string(f->name),
                          cg_ty_desc(g, fty), f->weak ? 1 : 0,
                          f->unowned ? 1 : 0,
                          (f->weak || f->unowned) && ty_is_optional(fty) ? 1
                                                                        : 0));
        }
        if (field_defs.len != 0) {
            Str arr_name = cg_new_data_name(g, cs("fields"));
            vec_push(&g->data_defs,
                     strf("static const SwimFieldDesc %s[] = { %s };",
                          arr_name, join_strs(&field_defs, ", ")));
            fields_ref = arr_name;
        } else {
            fields_ref = cs("NULL");
        }
        cases_ref = cs("NULL");
        if (str_eq_cstr(info->kind, "enum")) {
            StrVec case_defs;
            vec_init(&case_defs);
            for (j = 0; j < info->enum_cases.len; j++) {
                EnumCaseInfo* ec = info->enum_cases.data[j];
                StrVec payload_defs;
                Str payload_ref = cs("NULL");
                size_t k;
                vec_init(&payload_defs);
                for (k = 0; k < ec->assoc.len; k++) {
                    vec_push(&payload_defs,
                             strf("{ %s, %s, 0, 0, 0 }",
                                  c_string(ec->assoc.data[k].name),
                                  cg_ty_desc(g, ec->assoc.data[k].ty)));
                }
                if (payload_defs.len != 0) {
                    Str pname = cg_new_data_name(g, cs("payload"));
                    vec_push(&g->data_defs,
                             strf("static const SwimFieldDesc %s[] = { %s };",
                                  pname, join_strs(&payload_defs, ", ")));
                    payload_ref = pname;
                }
                vec_push(&case_defs,
                         strf("{ %s, %d, %s }", c_string(ec->name),
                              (int)ec->assoc.len, payload_ref));
            }
            if (case_defs.len != 0) {
                Str carr = cg_new_data_name(g, cs("cases"));
                vec_push(&g->data_defs,
                         strf("static const SwimCaseDesc %s[] = { %s };",
                              carr, join_strs(&case_defs, ", ")));
                cases_ref = carr;
            }
        }
        parent = cs("NULL");
        if (str_eq_cstr(info->kind, "class") && info->superclass != NULL)
            parent = strf("&%s", user_desc_of(g, info->superclass));
        if (str_eq_cstr(info->kind, "struct")) {
            kind = cs("SWIM_KIND_STRUCT");
        } else if (str_eq_cstr(info->kind, "class")) {
            kind = cs("SWIM_KIND_CLASS");
        } else {
            kind = cs("SWIM_KIND_ENUM");
        }
        td_set(g, cname,
               strf("{ %s, %s, %s, NULL, NULL, NULL, %d, %s, %d, %s, %d, 0, "
                    "%d }",
                    c_string(info->name), kind, parent, (int)fields.len,
                    fields_ref,
                    str_eq_cstr(info->kind, "enum")
                        ? (int)info->enum_cases.len
                        : 0,
                    cases_ref, info->is_error ? 1 : 0,
                    type_info_is_generic(info) ? 1 : 0));
    }
}

static Str cg_raw_value_code(EnumRawValue* rv) {
    if (rv->kind == ENUM_RAW_INT) {
        char tmp[32];
        snprintf(tmp, sizeof tmp, "%lld", (long long)rv->int_value);
        return strf("SwimInt(%z)", tmp);
    }
    if (rv->kind == ENUM_RAW_STRING)
        return strf("SwimCStr(%s)", c_string(rv->string_value));
    if (rv->kind == ENUM_RAW_EXPR && rv->expr != NULL) {
        Node* e = rv->expr;
        if (e->kind == NK_INT_LIT)
            return strf("SwimInt(%s)",
                        strip_underscores(node_get_str(e, "text")));
        if (e->kind == NK_STRING_LIT) {
            TupleVec* parts = node_get_tuples(e, "parts");
            StrVec texts;
            size_t i;
            vec_init(&texts);
            for (i = 0; i < parts->len; i++) {
                if (str_eq_cstr(parts->data[i].e[0].s, "text"))
                    vec_push(&texts, parts->data[i].e[1].s);
            }
            return strf("SwimCStr(%s)", c_string(join_strs(&texts, "")));
        }
        if (e->kind == NK_BOOL_LIT)
            return strf("SwimBool(%z)",
                        node_get_bool(e, "value") ? "1" : "0");
    }
    return cs("SwimNone()");
}

static void cg_emit_registration_function(CGen* g) {
    StrVec regs;
    Buf body;
    size_t i;
    vec_init(&regs);
    /* reference inserts every `SwimRegisterType` at the front, which reverses the
     * collected type order. */
    for (i = g->type_infos.len; i-- > 0;) {
        TypeInfo* info = g->type_infos.data[i];
        vec_push(&regs, strf("SwimRegisterType(&%s);", user_desc_of(g, info)));
    }
    for (i = 0; i < g->registrations.len; i++)
        vec_push(&regs, g->registrations.data[i]);
    for (i = 0; i < g->raw_regs.len; i++) {
        RawReg* rr = &g->raw_regs.data[i];
        vec_push(&regs, strf("SwimRegisterEnumRaw(&%s, %s, %s);",
                             user_desc_of(g, rr->info),
                             c_string(rr->case_name),
                             cg_raw_value_code(&rr->value)));
    }
    buf_init(&body);
    for (i = 0; i < regs.len; i++) {
        if (i != 0) buf_putc(&body, '\n');
        buf_puts(&body, "    ");
        buf_put_str(&body, regs.data[i]);
    }
    g->registration_code =
        strf("static void __swim_register(void) {\n%s\n}", buf_str(&body));
}

/* --------------------------------------------------------------- main --- */

static void cg_emit_top_var(CGen* g, Node* decl) {
    Ctx* ctx = g->ctx;
    Str name = node_get_str(decl, "name");
    int idx = map_get_int(g->global_slots, name, -1);
    Node* ty_node = node_get_node(decl, "ty");
    Ty* ty = ty_node != NULL ? cg_resolve_ty(g, ty_node) : UNKNOWN;
    Node* init = node_get_node(decl, "init");
    if (init != NULL) {
        Str value = cg_gen_expr(g, init, NULL);
        if (!str_eq_cstr(ty->kind, "unknown"))
            value = cg_coerce_temp(g, value, ty);
        ctx_line(ctx, strf("SwimGlobalSet(%d, %s);", idx, value));
    } else if (ty_node != NULL) {
        if (ty_is_optional(ty)) {
            ctx_line(ctx, strf("SwimGlobalSet(%d, SwimNone());", idx));
        } else {
            ctx_line(ctx, strf("SwimGlobalSet(%d, SwimVoid());", idx));
        }
    }
    map_put(g->globals_ty, name, ty);
}

static void cg_emit_main(CGen* g) {
    Ctx* ctx = ctx_new(g, cs("main"), "main");
    size_t i;
    g->ctx = ctx;
    cl(ctx, "SWIM_FRAME_TEMP(__fr);");
    cl(ctx, "__fr = SwimFrameNew(NULL, 8);");
    cl(ctx, "SwimProgramStart(argc, argv);");
    ctx_line(ctx, strf("SwimGlobalsInit(%d);", g->global_count));
    cl(ctx, "__swim_register();");
    /* static variable initialization (before top-level statements).  reference
     * also tests `isinstance(sv, A.VarDecl)` here, which is never true for a
     * `TypeInfo.static_vars` entry; only the stored `FieldInfo` branch runs. */
    for (i = 0; i < g->static_inits.len; i++) {
        StaticInit* si = &g->static_inits.data[i];
        int idx = map_get_int(g->static_slots,
                              static_slot_key(si->info->name, si->name), -1);
        FieldInfo* field = si->field;
        Node* init = field->default_expr;
        Ty* ty = field->ty != NULL ? field->ty : UNKNOWN;
        cl(ctx, "{");
        ctx_push(ctx);
        if (str_eq_cstr(ty->kind, "unknown") && init != NULL)
            ty = cg_infer_literal_ty(init);
        if (init != NULL) {
            Str value = cg_gen_expr(g, init, NULL);
            value = cg_coerce_temp(g, value, ty);
            ctx_line(ctx, strf("SwimGlobalSet(%d, %s);", idx, value));
        }
        ctx_pop(ctx);
        cl(ctx, "}");
    }
    /* top-level items in source order */
    {
        NodeVec* items = node_get_nodes(g->module, "top_items");
        for (i = 0; i < items->len; i++) {
            Node* item = items->data[i];
            if (item->kind == NK_VAR_DECL) {
                size_t mark = ctx->temps.len;
                int base = ctx->em.indent;
                size_t k;
                cg_emit_top_var(g, item);
                for (k = mark; k < ctx->temps.len; k++) {
                    if (ctx->temps.data[k].depth == base)
                        ctx_line(ctx, strf("SwimReleasePtr(&%s);",
                                           ctx->temps.data[k].name));
                }
                ctx->temps.len = mark;
            } else if (item->kind == NK_FUNC_DECL) {
                continue;
            } else if (is_skipped_top_kind(item->kind)) {
                continue;
            } else {
                cg_gen_stmt(g, item);
            }
        }
    }
    if (g->main_type_info != NULL) {
        ctx_line(ctx,
                 strf("SwimCallStatic(&%s, \"main\", \"\", 0, NULL);",
                      user_desc_of(g, g->main_type_info)));
    }
    /* Top-level `defer` scopes in `main` are opened outside any block; run them
     * explicitly for MSVC (the GCC/Clang cleanup attribute matches). */
    cg_emit_cleanups(ctx, -1);
    cl(ctx, "return 0;");
    g->main_code = strf("int main(int argc, char** argv) {\n%s\n}",
                        em_text(&ctx->em));
}

/* ---------------------------------------------------------- functions --- */

static void cg_emit_functions(CGen* g) {
    size_t i = 0;
    while (i < g->jobs.len) {
        Job* job = g->jobs.data[i];
        i += 1;
        cg_emit_job(g, job);
    }
}

static void cg_append_fn(CGen* g, Job* job, Ctx* ctx) {
    Str text = strf("static SwimValue %s(SwimFrame* up, int argc, SwimValue* "
                    "argv) {\n%s\n}",
                    job->cname, em_text(&ctx->em));
    vec_push(&g->fn_protos,
             strf("static SwimValue %s(SwimFrame* up, int argc, SwimValue* "
                  "argv);",
                  job->cname));
    vec_push(&g->fn_defs, text);
}

static void cg_emit_defaults(CGen* g, Job* job) {
    Ctx* ctx = ctx_new_full(g, job->cname, "defaults", NULL, VOID, NULL,
                            job->type_info, 0, 0, 0);
    size_t i;
    Str text;
    g->ctx = ctx;
    cl(ctx, "SWIM_FRAME_TEMP(__fr);");
    cl(ctx, "__fr = SwimFrameNew(up, 8);");
    for (i = 0; i < job->params.len; i++) {
        JobParam* p = &job->params.data[i];
        ctx_bind(ctx, p->name, varref_new("frame", (int)i, 0, p->ty, NULL));
        ctx_line(ctx, strf("if (provided[%d] >= 0) {", (int)i));
        ctx_push(ctx);
        ctx_line(ctx, strf("SwimFrameSet(__fr, %d, argv[provided[%d]]);",
                           (int)i, (int)i));
        ctx_pop(ctx);
        cl(ctx, "} else {");
        ctx_push(ctx);
        if (p->default_expr != NULL) {
            Str val = cg_gen_expr(g, p->default_expr, NULL);
            val = cg_coerce_temp(g, val, p->ty);
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, %s);", (int)i, val));
        } else {
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, SwimNone());", (int)i));
        }
        ctx_pop(ctx);
        cl(ctx, "}");
        ctx_line(ctx,
                 strf("out[%d] = SwimRetainResult(SwimFrameGet(__fr, %d));",
                      (int)i, (int)i));
    }
    cg_emit_cleanups(ctx, -1);
    text = strf("static void %s(SwimFrame* up, int argc, SwimValue* argv, "
                "const int* provided, SwimValue* out) {\n%s\n}",
                job->cname, em_text(&ctx->em));
    vec_push(&g->fn_protos,
             strf("static void %s(SwimFrame* up, int argc, SwimValue* argv, "
                  "const int* provided, SwimValue* out);",
                  job->cname));
    vec_push(&g->fn_defs, text);
}

static void cg_gen_synth_init(CGen* g, Job* job, Ctx* ctx) {
    TypeInfo* info = job->type_info;
    FieldAndTyVec fields = cg_all_fields(g, info);
    int memberwise = str_eq_cstr(info->kind, "struct") && info->inits.len == 0;
    size_t i;
    for (i = 0; i < fields.len; i++) {
        FieldInfo* f = fields.data[i].field;
        Ty* fty = fields.data[i].ty;
        Str value = str_make(NULL, 0);
        int has_value = 0;
        if (memberwise) {
            size_t k;
            for (k = 0; k < job->params.len; k++) {
                if (str_eq(job->params.data[k].name, f->name)) {
                    VarRef* ref = ctx_lookup(ctx, job->params.data[k].name);
                    if (ref != NULL) {
                        value = cg_read_var(g, ref);
                        has_value = 1;
                    }
                    break;
                }
            }
        }
        if (!has_value) {
            if (f->default_expr == NULL) continue;
            value = cg_gen_expr(g, f->default_expr, NULL);
        }
        value = cg_coerce_temp(g, value, fty);
        ctx_line(ctx, strf("SwimInitField(%s, %s, %s);", cg_read_self(g),
                           c_string(f->name), value));
    }
    cg_ret_plain(ctx, "return SwimVoid();");
}

static void cg_gen_observed_setter(CGen* g, Job* job, Ctx* ctx) {
    Str fname = job->observed_field;
    Ty* fty = job->params.len != 0 ? job->params.data[0].ty : UNKNOWN;
    int old_slot = ctx_new_slot(ctx);
    Str new_ref_cname;
    size_t i;
    if (old_slot == 1) old_slot = ctx_new_slot(ctx);
    ctx_line(ctx, strf("SwimFrameSet(__fr, %d, SwimGetFieldRaw(%s, %s));",
                       old_slot, cg_read_self(g), c_string(fname)));
    ctx_bind(ctx, cs("oldValue"), varref_new("frame", old_slot, 0, fty, NULL));
    {
        int slot = 1;
        if (slot >= ctx->nslots) ctx->nslots = slot + 1;
        ctx_bind(ctx, cs("newValue"), varref_new("frame", slot, 0, fty, NULL));
        if (job->params.len != 0)
            ctx_bind(ctx, job->params.data[0].name,
                     varref_new("frame", slot, 0, fty, NULL));
    }
    for (i = 0; i < job->observers.len; i++) {
        Node* acc = job->observers.data[i];
        Str kind = node_get_str(acc, "kind");
        Str param = node_get_opt_str(acc, "param");
        if (str_eq_cstr(kind, "willSet")) {
            if (param.data != NULL && param.len != 0)
                ctx_bind(ctx, param, varref_new("frame", 1, 0, fty, NULL));
            cg_gen_stmts(g, node_get_nodes(acc, "body"), ctx);
        }
    }
    {
        VarRef* new_ref = ctx_lookup(ctx, cs("newValue"));
        new_ref_cname = new_ref != NULL ? cg_read_var(g, new_ref) : cs("NULL");
    }
    ctx_line(ctx, strf("SwimInitField(%s, %s, %s);", cg_read_self(g),
                       c_string(fname), new_ref_cname));
    for (i = 0; i < job->observers.len; i++) {
        Node* acc = job->observers.data[i];
        Str kind = node_get_str(acc, "kind");
        Str param = node_get_opt_str(acc, "param");
        if (str_eq_cstr(kind, "didSet")) {
            if (param.data != NULL && param.len != 0)
                ctx_bind(ctx, param, varref_new("frame", old_slot, 0, fty,
                                                NULL));
            cg_gen_stmts(g, node_get_nodes(acc, "body"), ctx);
        }
    }
    cg_ret_plain(ctx, "return SwimVoid();");
}

static void cg_emit_job(CGen* g, Job* job);

static void cg_emit_job_body(CGen* g, Job* job, Ctx* ctx) {
    NodeVec* body;
    int implicit;
    size_t i;
    if (job->is_init) {
        FieldAndTyVec fields = cg_all_fields(g, job->type_info);
        for (i = 0; i < fields.len; i++) {
            FieldInfo* f = fields.data[i].field;
            Ty* fty = fields.data[i].ty;
            Str val;
            if (f->default_expr == NULL) continue;
            val = cg_gen_expr(g, f->default_expr, NULL);
            val = cg_coerce_temp(g, val, fty);
            ctx_line(ctx, strf("SwimInitField(%s, %s, %s);", cg_read_self(g),
                               c_string(f->name), val));
        }
    }
    body = &job->body;
    implicit = job->ret_ty != NULL && !ty_is_void(job->ret_ty) &&
               body->len == 1 && body->data[0]->kind == NK_EXPR_STMT &&
               node_get_node(body->data[0], "expr")->kind != NK_ASSIGN_EXPR &&
               !job->closure_has_return;
    if (implicit) {
        Str value =
            cg_gen_expr(g, node_get_node(body->data[0], "expr"), NULL);
        value = cg_coerce_temp(g, value, job->ret_ty);
        cg_ret_value(ctx, value);
    } else {
        cg_gen_stmts(g, body, ctx);
        if (job->is_init && job->failable) {
            cg_ret_plain(ctx, "return SwimBool(true);");
        } else {
            cg_ret_plain(ctx, "return SwimVoid();");
        }
    }
}

static void cg_emit_job(CGen* g, Job* job) {
    Ctx* ctx;
    size_t i;
    int offset = 0;
    if (strcmp(job->kind, "defaults") == 0) {
        cg_emit_defaults(g, job);
        return;
    }
    ctx = ctx_new_full(g, job->cname, job->kind, job->parent_ctx, job->ret_ty,
                       job->self_ty, job->type_info, job->is_init,
                       job->failable, job->is_static);
    ctx->proc_name =
        job->display_name.data != NULL && job->display_name.len != 0
            ? job->display_name
            : cs("main");
    if (strcmp(job->kind, "closure") == 0 && job->parent_ctx != NULL) {
        ctx->proc_name = job->parent_ctx->proc_name.data != NULL &&
                                 job->parent_ctx->proc_name.len != 0
                             ? job->parent_ctx->proc_name
                             : cs("main");
        ctx->type_info = job->parent_ctx->type_info;
        ctx->has_self = job->parent_ctx->has_self;
        ctx->self_ty = job->parent_ctx->self_ty;
    }
    g->ctx = ctx;
    if (job->has_self) {
        ctx->has_self = 1;
        ctx_bind(ctx, cs("self"),
                 varref_new("frame", 0, 0,
                            job->self_ty != NULL ? job->self_ty : ANY, NULL));
        ctx->nslots = 1;
        offset = 1;
    }
    for (i = 0; i < job->params.len; i++) {
        JobParam* p = &job->params.data[i];
        int slot = ctx_new_slot(ctx);
        VarRef* ref = varref_new("frame", slot, 0, p->ty, NULL);
        if (p->is_inout) ref->kind = "inout";
        ctx_bind(ctx, p->name, ref);
    }
    /* write prologue */
    cl(ctx, "SWIM_FRAME_TEMP(__fr);");
    cl(ctx, "__fr = SwimFrameNew(up, 8);");
    if (job->has_self) cl(ctx, "SwimFrameSetRef(__fr, 0, argv[0]);");
    for (i = 0; i < job->params.len; i++) {
        JobParam* p = &job->params.data[i];
        int idx = (int)i + offset;
        if (p->is_inout) {
            ctx_line(ctx, strf("SwimFrameSetRef(__fr, %d, argv[%d]);",
                               offset + (int)i, idx));
        } else {
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, argv[%d]);",
                               offset + (int)i, idx));
        }
    }
    /* special bodies */
    if (job->static_slot >= 0) {
        if (strcmp(job->kind, "prop_get") == 0) {
            cg_ret_value(ctx, strf("SwimGlobalGet(%d)", job->static_slot));
        } else {
            VarRef* ref = ctx_lookup(ctx, cs("newValue"));
            Str value = ref != NULL ? cg_read_var(g, ref) : cs("NULL");
            ctx_line(ctx,
                     strf("SwimGlobalSet(%d, %s);", job->static_slot, value));
            cg_ret_plain(ctx, "return SwimVoid();");
        }
        cg_append_fn(g, job, ctx);
        return;
    }
    if (strcmp(job->kind, "prop_get") == 0 &&
        job->observed_field.data != NULL && job->observed_field.len != 0) {
        cg_ret_value(ctx, strf("SwimGetFieldRaw(%s, %s)", cg_read_self(g),
                               c_string(job->observed_field)));
    } else if (strcmp(job->kind, "prop_set") == 0 &&
               job->observed_field.data != NULL &&
               job->observed_field.len != 0) {
        cg_gen_observed_setter(g, job, ctx);
    } else if (strcmp(job->kind, "init") == 0 && job->synth_init) {
        cg_gen_synth_init(g, job, ctx);
    } else {
        cg_emit_job_body(g, job, ctx);
    }
    cg_append_fn(g, job, ctx);
}

/* ============================================================= statements == */

static void cg_run_action(CGen* g, CondAction* a) {
    if (a == NULL || a->kind == CA_NONE) return;
    if (a->kind == CA_BLOCK || a->kind == CA_BLOCK_EMIT) {
        cg_gen_block(g, a->body, g->ctx);
        if (a->kind == CA_BLOCK_EMIT) ctx_line(g->ctx, a->text);
        return;
    }
    ctx_line(g->ctx, a->text);
}

static void cg_emit_cond_chain(CGen* g, NodeVec* conds, size_t idx,
                               CondAction* success, CondAction* fail) {
    Ctx* ctx = g->ctx;
    Node* cond;
    if (idx >= conds->len) {
        cg_run_action(g, success);
        return;
    }
    cond = conds->data[idx];
    if (cond->kind == NK_COND_EXPR) {
        Str val = cg_gen_expr(g, node_get_node(cond, "expr"), NULL);
        ctx_line(ctx, strf("if (SwimTruthy(%s)) {", val));
        ctx_push(ctx);
        cg_emit_cond_chain(g, conds, idx + 1, success, fail);
        ctx_pop(ctx);
        cl(ctx, "} else {");
        ctx_push(ctx);
        cg_run_action(g, fail);
        ctx_pop(ctx);
        cl(ctx, "}");
        return;
    }
    if (cond->kind == NK_COND_BINDING) {
        Str val = cg_gen_expr(g, node_get_node(cond, "expr"), NULL);
        Str name = node_get_str(cond, "name");
        int slot;
        ctx_line(ctx, strf("if (SwimIsSome(%s)) {", val));
        ctx_push(ctx);
        ctx_push_scope(ctx);
        slot = ctx_slot_for_node(ctx, cond);
        if (!str_eq_cstr(name, "_"))
            ctx_bind(ctx, name, varref_new("frame", slot, 0, UNKNOWN, cond));
        ctx_line(ctx, strf("SwimFrameSet(__fr, %d, SwimOptionalGet(%s));", slot,
                           val));
        cg_emit_cond_chain(g, conds, idx + 1, success, fail);
        ctx_pop_scope(ctx);
        ctx_pop(ctx);
        cl(ctx, "} else {");
        ctx_push(ctx);
        cg_run_action(g, fail);
        ctx_pop(ctx);
        cl(ctx, "}");
        return;
    }
    if (cond->kind == NK_CASE_COND) {
        /* cg_emit_case_condition */
        Str subj = cg_gen_expr(g, node_get_node(cond, "expr"), NULL);
        Node* pattern = node_get_node(cond, "pattern");
        PatternCond pc;
        size_t i;
        cg_pattern_condition(g, pattern, subj, &pc);
        ctx_push_scope(ctx);
        for (i = 0; i < pc.bindings.len; i++)
            ctx_bind(ctx, pc.bindings.data[i].name,
                     varref_new("frame", pc.bindings.data[i].slot, 0, UNKNOWN,
                                NULL));
        ctx_line(ctx, strf("if (%s) {", pc.code));
        ctx_push(ctx);
        for (i = 0; i < pc.bindings.len; i++) {
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, %s);",
                               pc.bindings.data[i].slot,
                               cg_binding_expr(g, pattern,
                                               pc.bindings.data[i].name, subj)));
        }
        cg_emit_cond_chain(g, conds, idx + 1, success, fail);
        ctx_pop(ctx);
        cl(ctx, "} else {");
        ctx_push(ctx);
        cg_run_action(g, fail);
        ctx_pop(ctx);
        cl(ctx, "}");
        ctx_pop_scope(ctx);
        return;
    }
    cg_error(g, "unsupported condition", cond);
}

static void cg_gen_if(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    NodeVec* conditions = node_get_nodes(stmt, "conditions");
    NodeVec* then_body = node_get_nodes(stmt, "then_body");
    NodeVec* else_body = node_get_nodes(stmt, "else_body");
    CondAction ok;
    CondAction no;
    ok.kind = CA_BLOCK;
    ok.body = then_body;
    ok.text = cs("");
    if (else_body->len != 0) {
        no.kind = CA_BLOCK;
        no.body = else_body;
    } else {
        no.kind = CA_NONE;
        no.body = NULL;
    }
    no.text = cs("");
    (void)ctx;
    cg_emit_cond_chain(g, conditions, 0, &ok, &no);
}

static void cg_gen_guard(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    NodeVec* conditions = node_get_nodes(stmt, "conditions");
    NodeVec* else_body = node_get_nodes(stmt, "else_body");
    size_t i;
    for (i = 0; i < conditions->len; i++) {
        Node* cond = conditions->data[i];
        if (cond->kind == NK_COND_EXPR) {
            Str val = cg_gen_expr(g, node_get_node(cond, "expr"), NULL);
            ctx_line(ctx, strf("if (!SwimTruthy(%s)) {", val));
            ctx_push(ctx);
            cg_gen_block(g, else_body, ctx);
            ctx_pop(ctx);
            cl(ctx, "}");
        } else if (cond->kind == NK_COND_BINDING) {
            Str val = cg_gen_expr(g, node_get_node(cond, "expr"), NULL);
            Str name = node_get_str(cond, "name");
            int slot;
            ctx_line(ctx, strf("if (!SwimIsSome(%s)) {", val));
            ctx_push(ctx);
            cg_gen_block(g, else_body, ctx);
            ctx_pop(ctx);
            cl(ctx, "}");
            slot = ctx_slot_for_node(ctx, cond);
            ctx_line(ctx,
                     strf("SwimFrameSet(__fr, %d, SwimOptionalGet(%s));", slot,
                          val));
            if (!str_eq_cstr(name, "_"))
                ctx_bind(ctx, name,
                         varref_new("frame", slot, 0, UNKNOWN, NULL));
        } else if (cond->kind == NK_CASE_COND) {
            Str subj = cg_gen_expr(g, node_get_node(cond, "expr"), NULL);
            Node* pattern = node_get_node(cond, "pattern");
            PatternCond pc;
            size_t k;
            cg_pattern_condition(g, pattern, subj, &pc);
            ctx_line(ctx, strf("if (!(%s)) {", pc.code));
            ctx_push(ctx);
            cg_gen_block(g, else_body, ctx);
            ctx_pop(ctx);
            cl(ctx, "}");
            for (k = 0; k < pc.bindings.len; k++) {
                ctx_line(ctx, strf("SwimFrameSet(__fr, %d, %s);",
                                   pc.bindings.data[k].slot,
                                   cg_binding_expr(g, pattern,
                                                   pc.bindings.data[k].name,
                                                   subj)));
                ctx_bind(ctx, pc.bindings.data[k].name,
                         varref_new("frame", pc.bindings.data[k].slot, 0,
                                    UNKNOWN, NULL));
            }
        } else {
            cg_error(g, "unsupported guard condition", cond);
        }
    }
}

static void cg_gen_while(CGen* g, Node* stmt, Str label) {
    Ctx* ctx = g->ctx;
    Str brk = ctx_new_label(ctx, "__brk");
    Str cont = ctx_new_label(ctx, "__cont");
    BreakTarget bt;
    CondAction ok;
    CondAction no;
    bt.brk = brk;
    bt.cont = cont;
    bt.label = label;
    vec_push(&ctx->breaks, bt);
    cl(ctx, "for (;;) {");
    ctx_push(ctx);
    ok.kind = CA_BLOCK_EMIT;
    ok.body = node_get_nodes(stmt, "body");
    ok.text = strf("%s: ;", cont);
    no.kind = CA_EMIT;
    no.body = NULL;
    no.text = cs("break;");
    cg_emit_cond_chain(g, node_get_nodes(stmt, "conditions"), 0, &ok, &no);
    ctx_pop(ctx);
    cl(ctx, "}");
    ctx_line(ctx, strf("%s: ;", brk));
    ctx->breaks.len--;
}

static void cg_gen_repeat(CGen* g, Node* stmt, Str label) {
    Ctx* ctx = g->ctx;
    Str brk = ctx_new_label(ctx, "__brk");
    Str cont = ctx_new_label(ctx, "__cont");
    BreakTarget bt;
    Str cond;
    bt.brk = brk;
    bt.cont = cont;
    bt.label = label;
    vec_push(&ctx->breaks, bt);
    cl(ctx, "for (;;) {");
    ctx_push(ctx);
    cg_gen_block(g, node_get_nodes(stmt, "body"), ctx);
    ctx_line(ctx, strf("%s: ;", cont));
    cond = cg_gen_expr(g, node_get_node(stmt, "condition"), NULL);
    ctx_line(ctx, strf("if (!SwimTruthy(%s)) break;", cond));
    ctx_pop(ctx);
    cl(ctx, "}");
    ctx_line(ctx, strf("%s: ;", brk));
    ctx->breaks.len--;
}

static void cg_gen_for(CGen* g, Node* stmt, Str label) {
    Ctx* ctx = g->ctx;
    Str brk = ctx_new_label(ctx, "__brk");
    Str cont = ctx_new_label(ctx, "__cont");
    Str seq;
    Str it;
    Str elem;
    StrVec* names;
    IntVec slots;
    BreakTarget bt;
    size_t i;
    cl(ctx, "{");
    ctx_push(ctx);
    ctx_push_scope(ctx);
    seq = cg_gen_expr(g, node_get_node(stmt, "iterable"), NULL);
    it = ctx_new_label(ctx, "__it");
    ctx_line(ctx, strf("SWIM_ITER_TEMP(%s);", it));
    ctx_line(ctx, strf("%s = SwimIterate(%s);", it, seq));
    vec_push(&ctx->iter_names, it);
    vec_push(&ctx->iter_depths, (int)ctx->breaks.len);
    elem = ctx_new_temp(ctx);
    ctx_line(ctx, strf("while (SwimIterNext(%s, &%s)) {", it, elem));
    ctx_push(ctx);
    bt.brk = brk;
    bt.cont = cont;
    bt.label = label;
    vec_push(&ctx->breaks, bt);
    names = node_get_strs(stmt, "names");
    vec_init(&slots);
    for (i = 0; i < names->len; i++) {
        int slot = ctx_slot_for_node_at(ctx, stmt, (int)i);
        vec_push(&slots, slot);
        if (!str_eq_cstr(names->data[i], "_"))
            ctx_bind(ctx, names->data[i],
                     varref_new("frame", slot, 0, UNKNOWN, NULL));
    }
    if (names->len == 1) {
        ctx_line(ctx, strf("SwimFrameSet(__fr, %d, %s);", slots.data[0], elem));
    } else {
        for (i = 0; i < slots.len; i++) {
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, SwimTupleGet(%s, %d));",
                               slots.data[i], elem, (int)i));
        }
    }
    if (node_get_node(stmt, "pattern") != NULL) {
        Node* pattern = node_get_node(stmt, "pattern");
        PatternCond pc;
        cg_pattern_condition(g, pattern, elem, &pc);
        for (i = 0; i < pc.bindings.len; i++)
            ctx_bind(ctx, pc.bindings.data[i].name,
                     varref_new("frame", pc.bindings.data[i].slot, 0, UNKNOWN,
                                NULL));
        ctx_line(ctx, strf("if (%s) {", pc.code));
        ctx_push(ctx);
        for (i = 0; i < pc.bindings.len; i++) {
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, %s);",
                               pc.bindings.data[i].slot,
                               cg_binding_expr(g, pattern,
                                               pc.bindings.data[i].name,
                                               elem)));
        }
        if (node_get_node(stmt, "where_cond") != NULL) {
            Str cond = cg_gen_expr(g, node_get_node(stmt, "where_cond"), NULL);
            ctx_line(ctx, strf("if (SwimTruthy(%s)) {", cond));
            ctx_push(ctx);
            cg_gen_block(g, node_get_nodes(stmt, "body"), ctx);
            ctx_pop(ctx);
            cl(ctx, "}");
        } else {
            cg_gen_block(g, node_get_nodes(stmt, "body"), ctx);
        }
        ctx_pop(ctx);
        cl(ctx, "}");
    } else if (node_get_node(stmt, "where_cond") != NULL) {
        Str cond = cg_gen_expr(g, node_get_node(stmt, "where_cond"), NULL);
        ctx_line(ctx, strf("if (SwimTruthy(%s)) {", cond));
        ctx_push(ctx);
        cg_gen_block(g, node_get_nodes(stmt, "body"), ctx);
        ctx_pop(ctx);
        cl(ctx, "}");
    } else {
        cg_gen_block(g, node_get_nodes(stmt, "body"), ctx);
    }
    ctx_line(ctx, strf("%s: ;", cont));
    ctx_pop(ctx);
    cl(ctx, "}");
    ctx->breaks.len--;
    ctx_pop_scope(ctx);
    ctx_pop(ctx);
    ctx_line(ctx, strf("%s: ;", brk));
    ctx_line(ctx, strf("SWIM_ITER_CLEANUP(%s);", it));
    if (ctx->iter_names.len > 0) {
        ctx->iter_names.len--;
        ctx->iter_depths.len--;
    }
    cl(ctx, "}");
}

static void cg_gen_return(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    Node* expr = node_get_node(stmt, "expr");
    Str value;
    Ty* ret;
    if (ctx->failable && expr != NULL && expr->kind == NK_NIL_LIT) {
        cg_ret_plain(ctx, "return SwimBool(false);");
        return;
    }
    if (ctx->failable && expr == NULL) {
        cg_ret_plain(ctx, "return SwimBool(true);");
        return;
    }
    if (expr == NULL) {
        cg_ret_plain(ctx, "return SwimVoid();");
        return;
    }
    value = cg_gen_expr(g, expr, ctx->ret_ty);
    ret = ctx->ret_ty;
    if (ret != NULL && !ty_is_void(ret) && !ctx->failable)
        value = cg_coerce_temp(g, value, ret);
    cg_ret_value(ctx, value);
}

static void cg_gen_break(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    Str label = node_get_opt_str(stmt, "label");
    size_t i = ctx->breaks.len;
    while (i-- > 0) {
        BreakTarget* bt = &ctx->breaks.data[i];
        if (label.data == NULL || str_eq(bt->label, label)) {
            cg_emit_iter_cleanups(ctx, (int)i, 1);
            cg_emit_cleanups(ctx, (int)i);
            ctx_line(ctx, strf("goto %s;", bt->brk));
            return;
        }
    }
    cg_error(g, "'break' outside of a loop or switch", stmt);
}

static void cg_gen_continue(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    Str label = node_get_opt_str(stmt, "label");
    size_t i = ctx->breaks.len;
    while (i-- > 0) {
        BreakTarget* bt = &ctx->breaks.data[i];
        if (bt->cont.data == NULL) continue;
        if (label.data == NULL || str_eq(bt->label, label)) {
            cg_emit_iter_cleanups(ctx, (int)i, 0);
            cg_emit_cleanups(ctx, (int)i);
            ctx_line(ctx, strf("goto %s;", bt->cont));
            return;
        }
    }
    cg_error(g, "'continue' outside of a loop", stmt);
}

static void cg_gen_switch(CGen* g, Node* stmt, Str label) {
    Ctx* ctx = g->ctx;
    Str brk = ctx_new_label(ctx, "__swbrk");
    Str subj;
    Str matched;
    NodeVec* cases = node_get_nodes(stmt, "cases");
    BreakTarget bt;
    size_t idx;
    cl(ctx, "{");
    ctx_push(ctx);
    subj = cg_gen_expr(g, node_get_node(stmt, "subject"), NULL);
    matched = ctx_new_label(ctx, "__matched");
    ctx_line(ctx, strf("int %s = 0;", matched));
    bt.brk = brk;
    bt.cont = str_make(NULL, 0);
    bt.label = label;
    vec_push(&ctx->breaks, bt);
    for (idx = 0; idx < cases->len; idx++) {
        Node* c = cases->data[idx];
        if (node_get_bool(c, "is_default")) {
            ctx_line(ctx, strf("if (!%s) {", matched));
            ctx_push(ctx);
            cg_gen_case_body(g, cases, idx);
            ctx_pop(ctx);
            cl(ctx, "}");
            continue;
        }
        ctx_line(ctx, strf("if (!%s) {", matched));
        ctx_push(ctx);
        ctx_push_scope(ctx);
        {
            NodeVec* patterns = node_get_nodes(c, "patterns");
            EvalPatternVec evaluated;
            size_t i;
            int first = 1;
            vec_init(&evaluated);
            for (i = 0; i < patterns->len; i++) {
                EvalPattern ep;
                ep.pattern = patterns->data[i];
                cg_pattern_condition(g, ep.pattern, subj, &ep.cond);
                vec_push(&evaluated, ep);
            }
            for (i = 0; i < evaluated.len; i++) {
                size_t k;
                for (k = 0; k < evaluated.data[i].cond.bindings.len; k++) {
                    Str name = evaluated.data[i].cond.bindings.data[k].name;
                    if (ctx_lookup(ctx, name) == NULL)
                        ctx_bind(ctx, name,
                                 varref_new("frame",
                                            evaluated.data[i]
                                                .cond.bindings.data[k]
                                                .slot,
                                            0, UNKNOWN, NULL));
                }
            }
            for (i = 0; i < evaluated.len; i++) {
                size_t k;
                ctx_line(ctx, strf("%z (!%s && (%s)) {",
                                   first ? "if" : "else if", matched,
                                   evaluated.data[i].cond.code));
                first = 0;
                ctx_push(ctx);
                for (k = 0; k < evaluated.data[i].cond.bindings.len; k++) {
                    ctx_line(ctx,
                             strf("SwimFrameSet(__fr, %d, %s);",
                                  evaluated.data[i].cond.bindings.data[k].slot,
                                  cg_binding_expr(
                                      g, evaluated.data[i].pattern,
                                      evaluated.data[i]
                                          .cond.bindings.data[k]
                                          .name,
                                      subj)));
                }
                ctx_line(ctx, strf("%s = 1;", matched));
                ctx_pop(ctx);
                cl(ctx, "}");
            }
            if (node_get_node(c, "where_cond") != NULL) {
                Str where;
                ctx_line(ctx, strf("if (%s) {", matched));
                ctx_push(ctx);
                where = cg_gen_expr(g, node_get_node(c, "where_cond"), NULL);
                ctx_line(ctx,
                         strf("if (!SwimTruthy(%s)) %s = 0;", where, matched));
                ctx_pop(ctx);
                cl(ctx, "}");
            }
            ctx_line(ctx, strf("if (%s) {", matched));
            ctx_push(ctx);
            cg_gen_case_body(g, cases, idx);
            ctx_pop(ctx);
            cl(ctx, "}");
        }
        ctx_pop_scope(ctx);
        ctx_pop(ctx);
        cl(ctx, "}");
    }
    ctx_line(ctx, strf("%s: ;", brk));
    ctx->breaks.len--;
    ctx_pop(ctx);
    cl(ctx, "}");
}

static void cg_gen_case_body(CGen* g, NodeVec* cases, size_t idx) {
    Node* c;
    NodeVec body;
    int fallthrough = 0;
    if (idx >= cases->len) return;
    c = cases->data[idx];
    body = *node_get_nodes(c, "body");
    if (body.len != 0 &&
        body.data[body.len - 1]->kind == NK_FALLTHROUGH_STMT) {
        body.len -= 1;
        fallthrough = 1;
    }
    cg_gen_stmts(g, &body, g->ctx);
    if (fallthrough) cg_gen_case_body(g, cases, idx + 1);
}

static void cg_gen_do(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    Str tf = ctx_new_label(ctx, "__tf");
    NodeVec* catches = node_get_nodes(stmt, "catches");
    Str err;
    int emitted = 0;
    int has_default = 0;
    size_t i;
    cl(ctx, "{");
    ctx_push(ctx);
    ctx_line(ctx, strf("SWIM_TRYFRAME(%s);", tf));
    ctx_line(ctx, strf("SwimTryBegin(&%s);", tf));
    cg_push_cleanup(ctx, tf, CG_CLEANUP_TRY);
    ctx_line(ctx, strf("if (setjmp(%s.buf) == 0) {", tf));
    ctx_push(ctx);
    cg_gen_block(g, node_get_nodes(stmt, "body"), ctx);
    ctx_line(ctx, strf("SwimTryEnd(&%s);", tf));
    ctx_pop(ctx);
    cl(ctx, "} else {");
    ctx_push(ctx);
    err = ctx_new_temp(ctx);
    ctx_line(ctx, strf("%s = %s.error;", err, tf));
    for (i = 0; i < catches->len; i++) {
        Node* clause = catches->data[i];
        Str cond = cg_catch_condition(g, clause, err);
        BindSpecVec bind_specs;
        NodeVec* patterns = node_get_nodes(clause, "patterns");
        size_t k;
        Str clause_name = node_get_opt_str(clause, "name");
        vec_init(&bind_specs);
        for (k = 0; k < patterns->len; k++) {
            Node* pat = patterns->data[k];
            if (pat->kind == NK_ENUM_CASE_PATTERN) {
                PatternCond pc;
                size_t b;
                cg_pattern_condition(g, pat, err, &pc);
                for (b = 0; b < pc.bindings.len; b++) {
                    BindSpec bs;
                    bs.pattern = pat;
                    bs.name = pc.bindings.data[b].name;
                    bs.slot = pc.bindings.data[b].slot;
                    vec_push(&bind_specs, bs);
                }
            }
        }
        if (cond.data == NULL) {
            has_default = 1;
            if (emitted) {
                cl(ctx, "else {");
            } else {
                cl(ctx, "if (1) {");
            }
        } else {
            ctx_line(ctx, strf("%z (%s) {", emitted ? "else if" : "if", cond));
        }
        ctx_push(ctx);
        ctx_push_scope(ctx);
        if (clause_name.data != NULL && clause_name.len != 0) {
            int slot = ctx_slot_for_node(ctx, clause);
            ctx_bind(ctx, clause_name,
                     varref_new("frame", slot, 0, UNKNOWN, NULL));
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, %s);", slot, err));
        }
        for (k = 0; k < bind_specs.len; k++) {
            BindSpec* bs = &bind_specs.data[k];
            ctx_bind(ctx, bs->name,
                     varref_new("frame", bs->slot, 0, UNKNOWN, NULL));
            ctx_line(ctx, strf("SwimFrameSet(__fr, %d, %s);", bs->slot,
                               cg_binding_expr(g, bs->pattern, bs->name, err)));
        }
        cg_gen_block(g, node_get_nodes(clause, "body"), ctx);
        ctx_pop_scope(ctx);
        ctx_pop(ctx);
        cl(ctx, "}");
        emitted = 1;
        if (cond.data == NULL) break;
    }
    if (!has_default) {
        /* Only rethrow when no catch clause matched; a matched clause has
         * already handled the error and must fall through to the end. */
        if (emitted) {
            ctx_line(ctx, strf("else { SwimThrow(%s); }", err));
        } else {
            ctx_line(ctx, strf("SwimThrow(%s);", err));
        }
    }
    ctx_pop(ctx);
    cl(ctx, "}");
    ctx_pop(ctx);
    cl(ctx, "}");
    cg_pop_cleanup(ctx);
}

static void cg_gen_defer(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    JobParamVec no_params;
    Job* job;
    Str scope;
    vec_init(&no_params);
    job = cg_make_closure_job(g, node_get_nodes(stmt, "body"), &no_params,
                              VOID, stmt, 0);
    scope = cg_current_defer_scope(ctx);
    if (scope.len == 0) {
        scope = ctx_new_label(ctx, "__d");
        ctx_line(ctx, strf("SWIM_DEFFERRUN(%s);", scope));
        ctx_line(ctx, strf("SwimDeferBegin(&%s);", scope));
        cg_push_cleanup(ctx, scope, CG_CLEANUP_SCOPE);
    }
    ctx_line(ctx, strf("SwimDeferAdd(&%s, SwimMakeClosure(%s, __fr));", scope,
                       job->cname));
}

static void cg_gen_stmt_labeled(CGen* g, Node* stmt) {
    Node* inner = node_get_node(stmt, "stmt");
    Str label = node_get_str(stmt, "label");
    if (inner->kind == NK_WHILE_STMT) {
        cg_gen_while(g, inner, label);
    } else if (inner->kind == NK_REPEAT_STMT) {
        cg_gen_repeat(g, inner, label);
    } else if (inner->kind == NK_FOR_STMT) {
        cg_gen_for(g, inner, label);
    } else if (inner->kind == NK_SWITCH_STMT) {
        cg_gen_switch(g, inner, label);
    } else {
        cg_gen_stmt(g, inner);
    }
}

static VarRef* cg_declare_var(CGen* g, Str name, Ty* ty, Node* node) {
    Ctx* ctx = g->ctx;
    VarRef* ref;
    if (ctx->is_main && ctx->block_depth == 0 &&
        map_has(g->global_slots, name)) {
        ref = varref_new("global", map_get_int(g->global_slots, name, -1), 0,
                         ty, node);
        ctx_bind(ctx, name, ref);
        return ref;
    }
    ref = varref_new("frame", ctx_slot_for_node(ctx, node), 0, ty, node);
    ctx_bind(ctx, name, ref);
    return ref;
}

static VarRef* cg_declare_var_at(CGen* g, Str name, Ty* ty, Node* node,
                                 int i) {
    Ctx* ctx = g->ctx;
    VarRef* ref;
    if (ctx->is_main && ctx->block_depth == 0 &&
        map_has(g->global_slots, name)) {
        ref = varref_new("global", map_get_int(g->global_slots, name, -1), 0,
                         ty, node);
        ctx_bind(ctx, name, ref);
        return ref;
    }
    ref = varref_new("frame", ctx_slot_for_node_at(ctx, node, i), 0, ty, node);
    ctx_bind(ctx, name, ref);
    return ref;
}

static void cg_store_var(CGen* g, VarRef* ref, Str value) {
    Ctx* ctx = g->ctx;
    if (strcmp(ref->kind, "global") == 0) {
        ctx_line(ctx, strf("SwimGlobalSet(%d, %s);", ref->slot, value));
    } else if (strcmp(ref->kind, "inout") == 0) {
        Str cell;
        if (ref->depth == 0) {
            cell = strf("SwimFrameGet(__fr, %d)", ref->slot);
        } else {
            cell = strf("SwimFrameGet(SwimFrameUp(__fr, %d), %d)", ref->depth,
                        ref->slot);
        }
        ctx_line(ctx,
                 strf("SwimFrameSet((SwimFrame*)%s, 0, %s);", cell, value));
    } else if (strcmp(ref->kind, "static") == 0) {
        ctx_line(ctx, strf("SwimSetStatic(&%s, %s, %s);",
                           user_desc_of(g, ref->type_info),
                           c_string(ref->decl_name), value));
    } else {
        Str frame = ref->depth == 0
                        ? cs("__fr")
                        : strf("SwimFrameUp(__fr, %d)", ref->depth);
        ctx_line(ctx,
                 strf("SwimFrameSet(%s, %d, %s);", frame, ref->slot, value));
    }
}

static Str cg_read_var(CGen* g, VarRef* ref) {
    if (strcmp(ref->kind, "global") == 0)
        return strf("SwimGlobalGet(%d)", ref->slot);
    if (strcmp(ref->kind, "temp") == 0) return ref->cname;
    if (strcmp(ref->kind, "static") == 0)
        return strf("SwimGetStatic(&%s, %s)", user_desc_of(g, ref->type_info),
                    c_string(ref->decl_name));
    if (strcmp(ref->kind, "inout") == 0) {
        Str cell;
        if (ref->depth == 0) {
            cell = strf("SwimFrameGet(__fr, %d)", ref->slot);
        } else {
            cell = strf("SwimFrameGet(SwimFrameUp(__fr, %d), %d)", ref->depth,
                        ref->slot);
        }
        return strf("SwimFrameGet((SwimFrame*)%s, 0)", cell);
    }
    if (ref->depth == 0)
        return strf("SwimFrameGet(__fr, %d)", ref->slot);
    return strf("SwimFrameGet(SwimFrameUp(__fr, %d), %d)", ref->depth,
                ref->slot);
}

static VarRef* cg_lookup_var(CGen* g, Str name) {
    Ctx* cur = g->ctx;
    int depth = 0;
    while (cur != NULL) {
        VarRef* ref = ctx_lookup(cur, name);
        if (ref != NULL) {
            if (strcmp(ref->kind, "frame") == 0)
                return varref_new("frame", ref->slot, ref->depth + depth,
                                  ref->ty, ref->decl);
            return ref;
        }
        cur = cur->parent;
        depth += 1;
    }
    return NULL;
}

static VarRef* cg_lookup_global(CGen* g, Str name) {
    Ty* ty;
    if (!map_has(g->global_slots, name)) return NULL;
    ty = map_get(g->globals_ty, name);
    return varref_new("global", map_get_int(g->global_slots, name, -1), 0,
                      ty != NULL ? ty : UNKNOWN, NULL);
}

static void cg_gen_var_stmt(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    StrVec* names = node_get_strs(stmt, "names");
    if (names->len != 0) {
        Str val = cg_gen_expr(g, node_get_node(stmt, "init"), NULL);
        size_t i;
        for (i = 0; i < names->len; i++) {
            Str elem;
            VarRef* ref;
            if (str_eq_cstr(names->data[i], "_")) continue;
            elem = ctx_new_temp(ctx);
            ctx_line(ctx, strf("%s = SwimTupleGet(%s, %d);", elem, val,
                               (int)i));
            ref = cg_declare_var_at(g, names->data[i], UNKNOWN, stmt, (int)i);
            cg_store_var(g, ref, elem);
        }
        return;
    }
    if (str_eq_cstr(node_get_str(stmt, "name"), "_")) {
        cg_gen_expr(g, node_get_node(stmt, "init"), NULL);
        return;
    }
    {
        Str name = node_get_str(stmt, "name");
        Node* ty_node = node_get_node(stmt, "ty");
        Node* init = node_get_node(stmt, "init");
        Ty* ty = ty_node != NULL ? cg_resolve_ty(g, ty_node) : UNKNOWN;
        Str value;
        VarRef* ref;
        if (init == NULL) {
            value = ty_is_optional(ty) ? cs("SwimNone()") : cs("SwimVoid()");
            ref = cg_declare_var(g, name, ty, stmt);
            cg_store_var(g, ref, value);
            return;
        }
        value = cg_gen_expr(g, init, ty);
        if (!str_eq_cstr(ty->kind, "unknown") &&
            !str_eq_cstr(ty->kind, "any") &&
            !str_eq_cstr(ty->kind, "generic"))
            value = cg_coerce_temp(g, value, ty);
        ref = cg_declare_var(g, name, ty, stmt);
        cg_store_var(g, ref, value);
    }
}

static void cg_gen_stmt_inner(CGen* g, Node* stmt) {
    switch (stmt->kind) {
    case NK_VAR_STMT:
        cg_gen_var_stmt(g, stmt);
        return;
    case NK_EXPR_STMT: {
        Node* expr = node_get_node(stmt, "expr");
        if (expr->kind == NK_ASSIGN_EXPR) {
            cg_gen_assign(g, node_get_node(expr, "target"),
                          node_get_str(expr, "op"),
                          node_get_node(expr, "value"));
        } else {
            cg_gen_expr(g, expr, NULL);
        }
        return;
    }
    case NK_IF_STMT:
        cg_gen_if(g, stmt);
        return;
    case NK_GUARD_STMT:
        cg_gen_guard(g, stmt);
        return;
    case NK_WHILE_STMT:
        cg_gen_while(g, stmt, str_make(NULL, 0));
        return;
    case NK_REPEAT_STMT:
        cg_gen_repeat(g, stmt, str_make(NULL, 0));
        return;
    case NK_FOR_STMT:
        cg_gen_for(g, stmt, str_make(NULL, 0));
        return;
    case NK_SWITCH_STMT:
        cg_gen_switch(g, stmt, str_make(NULL, 0));
        return;
    case NK_RETURN_STMT:
        cg_gen_return(g, stmt);
        return;
    case NK_BREAK_STMT:
        cg_gen_break(g, stmt);
        return;
    case NK_CONTINUE_STMT:
        cg_gen_continue(g, stmt);
        return;
    case NK_THROW_STMT: {
        Str val = cg_gen_expr(g, node_get_node(stmt, "expr"), NULL);
        ctx_line(g->ctx, strf("SwimThrow(%s);", val));
        return;
    }
    case NK_DO_STMT:
        cg_gen_do(g, stmt);
        return;
    case NK_DEFER_STMT:
        cg_gen_defer(g, stmt);
        return;
    case NK_LABELED_STMT:
        cg_gen_stmt_labeled(g, stmt);
        return;
    case NK_FALLTHROUGH_STMT:
        return;
    case NK_FUNC_DECL:
    case NK_VAR_DECL:
    case NK_IMPORT_DECL:
        return;
    default:
        cg_error(g, "unsupported statement", stmt);
        return;
    }
}

static void cg_gen_stmt(CGen* g, Node* stmt) {
    Ctx* ctx = g->ctx;
    size_t mark = ctx->temps.len;
    int base = ctx->em.indent;
    size_t i;
    cg_gen_stmt_inner(g, stmt);
    if (stmt->kind != NK_WHILE_STMT && stmt->kind != NK_REPEAT_STMT &&
        stmt->kind != NK_FOR_STMT && stmt->kind != NK_SWITCH_STMT &&
        stmt->kind != NK_DO_STMT && stmt->kind != NK_LABELED_STMT &&
        stmt->kind != NK_RETURN_STMT && stmt->kind != NK_BREAK_STMT &&
        stmt->kind != NK_CONTINUE_STMT && stmt->kind != NK_THROW_STMT) {
        for (i = mark; i < ctx->temps.len; i++) {
            if (ctx->temps.data[i].depth == base)
                ctx_line(ctx,
                         strf("SwimReleasePtr(&%s);", ctx->temps.data[i].name));
        }
    }
    ctx->temps.len = mark;
}

static void cg_gen_stmts(CGen* g, NodeVec* stmts, Ctx* ctx) {
    int has_defer = 0;
    Str scope_name = str_make(NULL, 0);
    size_t i;
    g->ctx = ctx;
    ctx_push_scope(ctx);
    for (i = 0; i < stmts->len; i++) {
        if (stmts->data[i]->kind == NK_DEFER_STMT) {
            has_defer = 1;
            break;
        }
    }
    if (has_defer) {
        scope_name = ctx_new_label(ctx, "__d");
        ctx_line(ctx, strf("SWIM_DEFFERRUN(%s);", scope_name));
        ctx_line(ctx, strf("SwimDeferBegin(&%s);", scope_name));
        cg_push_cleanup(ctx, scope_name, CG_CLEANUP_SCOPE);
    }
    for (i = 0; i < stmts->len; i++) {
        if (stmts->data[i]->kind == NK_FUNC_DECL)
            cg_gen_local_func(g, stmts->data[i]);
    }
    for (i = 0; i < stmts->len; i++) {
        if (stmts->data[i]->kind == NK_FUNC_DECL) continue;
        cg_gen_stmt(g, stmts->data[i]);
    }
    if (has_defer) {
        /* Normal scope exit: GCC/Clang run the cleanup attribute here, MSVC
         * needs the explicit call (a no-op on GCC/Clang). */
        ctx_line(ctx, strf("SWIM_SCOPE_CLEANUP(%s);", scope_name));
        cg_pop_cleanup(ctx);
    }
    ctx_pop_scope(ctx);
}

static void cg_gen_block(CGen* g, NodeVec* stmts, Ctx* ctx) {
    cl(ctx, "{");
    ctx_push(ctx);
    cg_gen_stmts(g, stmts, ctx);
    ctx_pop(ctx);
    cl(ctx, "}");
}

/* ============================================================== patterns == */

static Str cg_case_leaf(Str name) { return str_after_last_dot(name); }

static Str cg_binding_expr(CGen* g, Node* pattern, Str name, Str subj) {
    (void)g;
    if (pattern->kind == NK_BINDING_PATTERN) {
        if (node_get_bool(pattern, "optional_unwrap"))
            return strf("SwimOptionalGet(%s)", subj);
        return subj;
    }
    if (pattern->kind == NK_ENUM_CASE_PATTERN) {
        TupleVec* bindings = node_get_tuples(pattern, "bindings");
        size_t i;
        for (i = 0; i < bindings->len; i++) {
            TupleElem* bname = &bindings->data[i].e[1];
            if (bname->kind == TE_STR && str_eq(bname->s, name)) {
                return strf("SwimEnumPayload(%s, %s, %d)", subj,
                            c_string(cg_case_leaf(
                                node_get_str(pattern, "case_name"))),
                            (int)i);
            }
        }
    }
    return subj;
}

/* reference `pattern_condition(pattern, subj)` -> (code, bindings). */
static void cg_pattern_condition(CGen* g, Node* pattern, Str subj,
                                 PatternCond* out) {
    Ctx* ctx = g->ctx;
    vec_init(&out->bindings);
    out->code = cs("1");
    if (pattern->kind == NK_WILDCARD_PATTERN) return;
    if (pattern->kind == NK_LITERAL_PATTERN) {
        Str val = cg_gen_expr(g, node_get_node(pattern, "expr"), NULL);
        out->code =
            strf("SwimTruthy(SwimEqualsValue(%s, %s))", subj, val);
        return;
    }
    if (pattern->kind == NK_RANGE_PATTERN) {
        Str lo = cg_gen_expr(g, node_get_node(pattern, "low"), NULL);
        Str hi = cg_gen_expr(g, node_get_node(pattern, "high"), NULL);
        Str cmp_lo = strf("SwimCompareValues(%s, %s) >= 0", subj, lo);
        Str cmp_hi = node_get_bool(pattern, "closed")
                         ? strf("SwimCompareValues(%s, %s) <= 0", subj, hi)
                         : strf("SwimCompareValues(%s, %s) < 0", subj, hi);
        out->code = strf("(%s && %s)", cmp_lo, cmp_hi);
        return;
    }
    if (pattern->kind == NK_IS_PATTERN) {
        Ty* ty = cg_resolve_ty(g, node_get_node(pattern, "ty"));
        out->code = strf("SwimTruthy(SwimCast(%s, %s, 0))", subj,
                         cg_ty_desc(g, ty));
        return;
    }
    if (pattern->kind == NK_BINDING_PATTERN) {
        Str name = node_get_str(pattern, "name");
        if (!str_eq_cstr(name, "_")) {
            BindingSlot bs;
            bs.name = name;
            bs.slot = ctx_new_slot(ctx);
            vec_push(&out->bindings, bs);
        }
        if (node_get_bool(pattern, "optional_unwrap")) {
            out->code = strf("SwimIsSome(%s)", subj);
        } else {
            out->code = cs("1");
        }
        return;
    }
    if (pattern->kind == NK_ENUM_CASE_PATTERN) {
        Str cond = strf("SwimTruthy(SwimEnumIs(%s, %s))", subj,
                        c_string(cg_case_leaf(
                            node_get_str(pattern, "case_name"))));
        TupleVec* bindings = node_get_tuples(pattern, "bindings");
        size_t i;
        for (i = 0; i < bindings->len; i++) {
            TupleElem* bname = &bindings->data[i].e[1];
            if (bname->kind == TE_STR && bname->s.len != 0 &&
                !str_eq_cstr(bname->s, "_")) {
                BindingSlot bs;
                bs.name = bname->s;
                bs.slot = ctx_new_slot(ctx);
                vec_push(&out->bindings, bs);
            }
        }
        if (node_get_bool(pattern, "optional_unwrap"))
            cond = strf("(%s && SwimIsSome(%s))", cond, subj);
        out->code = cond;
        return;
    }
}

/* reference `catch_condition(clause, err)`; `code.data == NULL` is None. */
static Str cg_catch_condition(CGen* g, Node* clause, Str err) {
    NodeVec* patterns = node_get_nodes(clause, "patterns");
    StrVec parts;
    size_t i;
    if (node_get_bool(clause, "is_default") || patterns->len == 0)
        return str_make(NULL, 0);
    vec_init(&parts);
    for (i = 0; i < patterns->len; i++) {
        Node* pat = patterns->data[i];
        if (pat->kind == NK_ENUM_CASE_PATTERN) {
            vec_push(&parts,
                     strf("SwimTruthy(SwimEnumIs(%s, %s))", err,
                          c_string(cg_case_leaf(
                              node_get_str(pat, "case_name")))));
        } else if (is_type_node_kind(pat->kind)) {
            Ty* ty = cg_resolve_ty(g, pat);
            vec_push(&parts,
                     strf("SwimTruthy(SwimCast(%s, %s, 0))", err,
                          cg_ty_desc(g, ty)));
        } else {
            vec_push(&parts, cs("1"));
        }
    }
    if (parts.len == 0) return str_make(NULL, 0);
    return join_strs(&parts, " || ");
}

/* =========================================================== expressions == */

/* The variadic argument tail of a `*VN` runtime call: `", v1, v2"`, or an empty
 * string when the call takes no arguments.  MSVC has no compound literals, so
 * generated calls pass their arguments as varargs instead of an array. */
static Str cg_vn_args(StrVec* vals) {
    if (vals->len == 0) return cs("");
    return strf(", %s", join_strs(vals, ", "));
}

static Str cg_gen_expr(CGen* g, Node* node, Ty* expected) {
    Ctx* ctx = g->ctx;
    Str t = ctx_new_temp(ctx);
    cg_gen_expr_into(g, node, t, expected);
    return t;
}

static void cg_gen_try_expr(CGen* g, Node* node, Str dst) {
    Ctx* ctx = g->ctx;
    Str tf = ctx_new_label(ctx, "__tf");
    Str mode = node_get_str(node, "mode");
    Str inner;
    cl(ctx, "{");
    ctx_push(ctx);
    ctx_line(ctx, strf("SWIM_TRYFRAME(%s);", tf));
    ctx_line(ctx, strf("SwimTryBegin(&%s);", tf));
    cg_push_cleanup(ctx, tf, CG_CLEANUP_TRY);
    ctx_line(ctx, strf("if (setjmp(%s.buf) == 0) {", tf));
    ctx_push(ctx);
    inner = cg_gen_expr(g, node_get_node(node, "expr"), NULL);
    ctx_line(ctx, strf("SwimTryEnd(&%s);", tf));
    if (str_eq_cstr(mode, "try?")) {
        ctx_line(ctx, strf("%s = SwimSome(%s);", dst, inner));
    } else {
        ctx_line(ctx, strf("%s = SwimRetainResult(%s);", dst, inner));
    }
    ctx_pop(ctx);
    cl(ctx, "} else {");
    ctx_push(ctx);
    if (str_eq_cstr(mode, "try?")) {
        ctx_line(ctx, strf("%s = SwimNone();", dst));
    } else {
        cl(ctx, "SwimFatal(\"error thrown by 'try!'\");");
    }
    ctx_pop(ctx);
    cl(ctx, "}");
    ctx_pop(ctx);
    cl(ctx, "}");
    cg_pop_cleanup(ctx);
}

static void cg_gen_expr_into(CGen* g, Node* node, Str dst, Ty* expected) {
    Ctx* ctx = g->ctx;
    Str code;
    if (node->kind == NK_BINARY_EXPR) {
        Str op = node_get_str(node, "op");
        if (str_eq_cstr(op, "&&") || str_eq_cstr(op, "||")) {
            Str left = cg_gen_expr(g, node_get_node(node, "left"), NULL);
            ctx_line(ctx, strf("if (SwimTruthy(%s)) {", left));
            ctx_push(ctx);
            if (str_eq_cstr(op, "&&")) {
                Str right = cg_gen_expr(g, node_get_node(node, "right"), NULL);
                ctx_line(ctx,
                         strf("%s = SwimBool(SwimUnboxBool(%s));", dst, right));
            } else {
                ctx_line(ctx, strf("%s = SwimBool(true);", dst));
            }
            ctx_pop(ctx);
            cl(ctx, "} else {");
            ctx_push(ctx);
            if (str_eq_cstr(op, "&&")) {
                ctx_line(ctx, strf("%s = SwimBool(false);", dst));
            } else {
                Str right = cg_gen_expr(g, node_get_node(node, "right"), NULL);
                ctx_line(ctx,
                         strf("%s = SwimBool(SwimUnboxBool(%s));", dst, right));
            }
            ctx_pop(ctx);
            cl(ctx, "}");
            return;
        }
    }
    if (node->kind == NK_TERNARY_EXPR) {
        Str cond = cg_gen_expr(g, node_get_node(node, "cond"), NULL);
        ctx_line(ctx, strf("if (SwimTruthy(%s)) {", cond));
        ctx_push(ctx);
        cg_gen_expr_into(g, node_get_node(node, "then_expr"), dst, expected);
        ctx_pop(ctx);
        cl(ctx, "} else {");
        ctx_push(ctx);
        cg_gen_expr_into(g, node_get_node(node, "else_expr"), dst, expected);
        ctx_pop(ctx);
        cl(ctx, "}");
        return;
    }
    if (node->kind == NK_TRY_EXPR) {
        if (str_eq_cstr(node_get_str(node, "mode"), "try")) {
            cg_gen_expr_into(g, node_get_node(node, "expr"), dst, expected);
            return;
        }
        cg_gen_try_expr(g, node, dst);
        return;
    }
    if (node->kind == NK_CALL_EXPR) {
        cg_gen_call(g, node, dst, expected);
        return;
    }
    if (node->kind == NK_CLOSURE_EXPR) {
        cg_gen_closure_into(g, node, dst);
        return;
    }
    code = cg_expr_code(g, node, expected);
    ctx_line(ctx, strf("%s = %s;", dst, code));
}

static void cg_gen_call_args(CGen* g, NodeVec* args, Node* trailing,
                             StrVec* labels, StrVec* vals,
                             PendingWritebackVec* posts) {
    Ctx* ctx = g->ctx;
    size_t i;
    for (i = 0; i < args->len; i++) {
        Node* arg = args->data[i];
        Str label = node_get_opt_str(arg, "label");
        Node* expr = node_get_node(arg, "expr");
        if (label.data == NULL) label = cs("_");
        if (expr->kind == NK_UNARY_EXPR &&
            str_eq_cstr(node_get_str(expr, "op"), "&")) {
            Node* target = node_get_node(expr, "operand");
            Str cell = ctx_new_temp(ctx);
            Str cur;
            PendingWriteback pw;
            ctx_line(ctx, strf("%s = (SwimValue)SwimFrameNew(NULL, 1);", cell));
            cur = cg_read_lvalue(g, target);
            ctx_line(ctx,
                     strf("SwimFrameSet((SwimFrame*)%s, 0, %s);", cell, cur));
            vec_push(vals, cell);
            vec_push(labels, label);
            pw.target = target;
            pw.cell = cell;
            vec_push(posts, pw);
        } else {
            vec_push(vals, cg_gen_expr(g, expr, NULL));
            vec_push(labels, label);
        }
    }
    if (trailing != NULL) {
        vec_push(vals, cg_gen_closure(g, trailing, NULL));
        vec_push(labels, cs("*"));
    }
}

/* reference `make_writeback(target, cell)`, run as a deferred `post()`. */
static void cg_run_writeback(CGen* g, PendingWriteback* pw) {
    Ctx* ctx = g->ctx;
    Str value =
        strf("SwimFrameGet((SwimFrame*)%s, 0)", pw->cell);
    if (pw->target->kind == NK_IDENT) {
        Str name = node_get_str(pw->target, "name");
        VarRef* ref = cg_lookup_var(g, name);
        if (ref == NULL) ref = cg_lookup_global(g, name);
        if (ref == NULL) {
            cg_error(g, "cannot pass as inout", pw->target);
            return;
        }
        cg_store_var(g, ref, value);
        return;
    }
    if (pw->target->kind == NK_MEMBER_EXPR) {
        Str recv = cg_gen_expr(g, node_get_node(pw->target, "base"), NULL);
        ctx_line(ctx, strf("SwimSetMember(%s, %s, %s);", recv,
                           c_string(node_get_str(pw->target, "name")), value));
        return;
    }
    if (pw->target->kind == NK_SUBSCRIPT_EXPR) {
        Str base = cg_gen_expr(g, node_get_node(pw->target, "base"), NULL);
        NodeVec* nargs = node_get_nodes(pw->target, "args");
        StrVec argvals;
        size_t i;
        vec_init(&argvals);
        for (i = 0; i < nargs->len; i++)
            vec_push(&argvals,
                     cg_gen_expr(g, node_get_node(nargs->data[i], "expr"),
                                 NULL));
        ctx_line(ctx, strf("SwimSubscriptSetVN(%s, %d, %s%s);", base,
                           (int)argvals.len, value, cg_vn_args(&argvals)));
        return;
    }
    cg_error(g, "unsupported inout argument", pw->target);
}

static Str cg_read_self(CGen* g) {
    VarRef* ref = cg_lookup_var(g, cs("self"));
    if (ref == NULL || strcmp(ref->kind, "frame") != 0)
        return cs("SwimFramePeek(__fr, 0)");
    if (ref->depth == 0) return strf("SwimFramePeek(__fr, %d)", ref->slot);
    return strf("SwimFramePeek(SwimFrameUp(__fr, %d), %d)", ref->depth,
                ref->slot);
}

static Str cg_construct_code(CGen* g, Ty* ty, Str name, Str lbl, int argc,
                             StrVec* vals) {
    if (str_eq_cstr(ty->kind, "optional") ||
        str_eq_cstr(name, "Optional") ||
        str_eq_cstr(name, "Swift.Optional")) {
        if (argc >= 1 && vals->len >= 1) return strf("SwimSome(%s);",
                                                     vals->data[0]);
        return cs("SwimNone();");
    }
    if (str_eq_cstr(ty->kind, "named")) {
        TypeInfo* info = map_get(g->reg->types, ty->name);
        if (info != NULL && str_eq_cstr(info->kind, "enum"))
            return strf("SwimEnumRawVN(%s, %s, %d%s);", cg_ty_desc(g, ty),
                        c_string(lbl), argc, cg_vn_args(vals));
        if (info != NULL)
            return strf("SwimConstructVN(%s, %s, %d%s);", cg_ty_desc(g, ty),
                        c_string(lbl), argc, cg_vn_args(vals));
    }
    if (prim_desc_for(ty->kind) != NULL || str_eq_cstr(ty->kind, "array") ||
        str_eq_cstr(ty->kind, "dict") || str_eq_cstr(ty->kind, "set"))
        return strf("SwimBuiltinStaticVN(%s, \"init\", %s, %d%s);",
                    cg_ty_desc(g, ty), c_string(lbl), argc,
                    cg_vn_args(vals));
    return strf("SwimConstructVN(&SwimType_Any, %s, %d%s);", c_string(lbl),
                argc, cg_vn_args(vals));
}

static Str cg_find_init_cname(CGen* g, TypeInfo* info, StrVec* labels,
                              int argc, int* failable) {
    InitJobEntryVec* jobs = map_get(g->init_jobs, info->name);
    Str want = join_strs(labels, ",");
    size_t i;
    if (jobs != NULL) {
        for (i = 0; i < jobs->len; i++) {
            InitJobEntry* e = &jobs->data[i];
            if (str_eq(e->labels, want) && (int)e->param_tys.len == argc) {
                *failable = e->failable;
                return e->cname;
            }
        }
        for (i = 0; i < jobs->len; i++) {
            InitJobEntry* e = &jobs->data[i];
            if ((int)e->param_tys.len == argc) {
                *failable = e->failable;
                return e->cname;
            }
        }
    }
    cg_error(g, "no matching initializer", NULL);
    return cs("");
}

/* VN argument tail for a direct generated-job call: `self` first. */
static Str cg_self_call_args(CGen* g, StrVec* vals) {
    StrVec all;
    size_t i;
    vec_init(&all);
    vec_push(&all, cg_read_self(g));
    for (i = 0; i < vals->len; i++) vec_push(&all, vals->data[i]);
    return cg_vn_args(&all);
}

static Str cg_super_call(CGen* g, Node* node, StrVec* labels, StrVec* vals) {
    Ctx* ctx = g->ctx;
    TypeInfo* info = ctx->type_info;
    TypeInfo* parent = info != NULL ? info->superclass : NULL;
    Node* callee = node_get_node(node, "callee");
    if (parent == NULL) {
        cg_error(g, "'super' used without a superclass", node);
        return cs("");
    }
    if (str_eq_cstr(node_get_str(callee, "name"), "init")) {
        int failable = 0;
        Str cname =
            cg_find_init_cname(g, parent, labels, (int)vals->len, &failable);
        Str args = cg_self_call_args(g, vals);
        if (failable) {
            Str out = ctx_new_temp(ctx);
            ctx_line(ctx, strf("%s = SwimCallJobVN(%s, NULL, %d%s);", out,
                               cname, (int)vals->len + 1, args));
            return out;
        }
        ctx_line(ctx, strf("SwimCallJobVN(%s, NULL, %d%s);", cname,
                           (int)vals->len + 1, args));
        return cs("SwimVoid();");
    }
    return strf("SwimCallMethodFromVN(%s, &%s, %s, %s, %d%s);",
                cg_read_self(g), user_desc_of(g, parent),
                c_string(node_get_str(callee, "name")),
                c_string(join_strs(labels, ",")), (int)vals->len,
                cg_vn_args(vals));
}

static void cg_gen_init_delegation(CGen* g, Node* node, Str dst,
                                   StrVec* labels, StrVec* vals) {
    Ctx* ctx = g->ctx;
    Node* callee = node_get_node(node, "callee");
    TypeInfo* info = ctx->type_info;
    TypeInfo* target;
    Str cname;
    Str call;
    int failable = 0;
    if (node_get_node(callee, "base")->kind == NK_SUPER_EXPR) {
        target = info != NULL ? info->superclass : NULL;
    } else {
        target = info;
    }
    if (target == NULL) {
        cg_error(g, "initializer delegation outside of a type", node);
        return;
    }
    cname = cg_find_init_cname(g, target, labels, (int)vals->len, &failable);
    call = strf("SwimCallJobVN(%s, NULL, %d%s)", cname, (int)vals->len + 1,
                cg_self_call_args(g, vals));
    if (failable) {
        ctx_line(ctx, strf("%s = %s;", dst, call));
    } else {
        ctx_line(ctx, strf("%s;", call));
        ctx_line(ctx, strf("%s = SwimVoid();", dst));
    }
}

static StrVec cg_reorder_local_args(CGen* g, Node* decl, Node* node,
                                   StrVec* vals, StrVec* labels) {
    NodeVec* params = node_get_nodes(decl, "params");
    StrVec ordered;
    StrVec result;
    int* used;
    size_t i;
    size_t k = 0;
    (void)g;
    (void)node;
    vec_init(&ordered);
    vec_init(&result);
    used = aalloc((vals->len != 0 ? vals->len : 1) * sizeof *used);
    for (i = 0; i < vals->len; i++) used[i] = 0;
    for (i = 0; i < params->len; i++) vec_push(&ordered, str_make(NULL, 0));
    for (i = 0; i < params->len; i++) {
        Node* p = params->data[i];
        Str plabel = node_get_opt_str(p, "label");
        size_t j;
        if (plabel.data == NULL) continue;
        for (j = 0; j < labels->len; j++) {
            if (!used[j] && str_eq(labels->data[j], plabel)) {
                ordered.data[i] = vals->data[j];
                used[j] = 1;
                break;
            }
        }
    }
    for (i = 0; i < params->len; i++) {
        if (ordered.data[i].data != NULL && ordered.data[i].len != 0)
            continue;
        if (k < vals->len) {
            while (k < vals->len && used[k]) k += 1;
            if (k < vals->len) {
                ordered.data[i] = vals->data[k];
                used[k] = 1;
                k += 1;
            }
        }
    }
    for (i = 0; i < ordered.len; i++) {
        if (ordered.data[i].data != NULL && ordered.data[i].len != 0)
            vec_push(&result, ordered.data[i]);
    }
    return result;
}

static Str cg_call_code(CGen* g, Node* node, StrVec* labels, StrVec* vals) {
    Str lbl = join_strs(labels, ",");
    int argc = (int)vals->len;
    Str vn = cg_vn_args(vals);
    Node* callee = node_get_node(node, "callee");
    if (callee->kind == NK_MEMBER_EXPR) {
        Node* base = node_get_node(callee, "base");
        Str cname = node_get_str(callee, "name");
        int plain = base->kind != NK_SELF_EXPR && base->kind != NK_SUPER_EXPR &&
                    !(base->kind == NK_IDENT &&
                      cg_lookup_var(g, node_get_str(base, "name")) != NULL);
        if (plain) {
            Ty* ty = cg_type_name_of_expr(g, base);
            if (ty != NULL && str_eq_cstr(ty->kind, "named")) {
                Str nested_name = strf("%s.%s", ty->name, cname);
                TypeInfo* nested = map_get(g->reg->types, nested_name);
                if (nested != NULL)
                    return cg_construct_code(g, cg_self_type(g, nested),
                                             nested->name, lbl, argc, vals);
            }
            if (ty != NULL) {
                Str desc = cg_ty_desc(g, ty);
                if (str_eq_cstr(ty->kind, "named")) {
                    TypeInfo* info = map_get(g->reg->types, ty->name);
                    if (info != NULL &&
                        str_eq_cstr(info->kind, "enum") &&
                        type_info_enum_case(info, cname) != NULL)
                        return strf("SwimEnumCaseVN(%s, %s, %d%s);", desc,
                                    c_string(cname), argc, vn);
                }
                return strf("SwimCallStaticVN(%s, %s, %s, %d%s);", desc,
                            c_string(cname), c_string(lbl), argc, vn);
            }
        }
        if (base->kind == NK_SUPER_EXPR)
            return cg_super_call(g, node, labels, vals);
        if (node_get_bool(callee, "optional")) {
            Str recv = cg_gen_expr(g, base, NULL);
            return strf("SwimOptionalCallVN(%s, %s, %s, %d%s);", recv,
                        c_string(cname), c_string(lbl), argc, vn);
        }
        {
            Str recv = cg_gen_expr(g, base, NULL);
            return strf("SwimCallMethodVN(%s, %s, %s, %d%s);", recv,
                        c_string(cname), c_string(lbl), argc, vn);
        }
    }
    if (callee->kind == NK_CASE_REF_EXPR)
        return strf("SwimEnumCaseAnyVN(%s, %d%s);",
                    c_string(node_get_str(callee, "name")), argc, vn);
    if (callee->kind == NK_IDENT) {
        Str name = node_get_str(callee, "name");
        VarRef* ref = cg_lookup_var(g, name);
        if (ref != NULL) {
            if (strcmp(ref->kind, "localfn") == 0 && ref->decl != NULL) {
                StrVec ordered = cg_reorder_local_args(g, ref->decl, node, vals,
                                                       labels);
                return strf("SwimCallValueVN(%s, %d%s);",
                            cg_read_var(g, ref), (int)ordered.len,
                            cg_vn_args(&ordered));
            }
            return strf("SwimCallValueVN(%s, %d%s);", cg_read_var(g, ref),
                        argc, vn);
        }
        {
            Ty* ty = cg_ty_of_name(g, name);
            if (ty != NULL) return cg_construct_code(g, ty, name, lbl, argc,
                                                     vals);
        }
        {
            TypeInfo* inst = cg_instance_member_owner(g, name);
            FuncVec* m = inst != NULL ? map_get(inst->methods, name) : NULL;
            if (inst != NULL && m != NULL && m->len > 0)
                return strf("SwimCallMethodVN(%s, %s, %s, %d%s);",
                            cg_read_self(g), c_string(name), c_string(lbl),
                            argc, vn);
        }
        {
            TypeInfo* static_ty = cg_static_func_owner(g, name);
            if (static_ty != NULL)
                return strf("SwimCallStaticVN(&%s, %s, %s, %d%s);",
                            user_desc_of(g, static_ty), c_string(name),
                            c_string(lbl), argc, vn);
        }
        {
            FuncVec fns = registry_find_functions(g->reg, name);
            if (fns.len > 0 || is_builtin_func(name))
                return strf("SwimCallGlobalVN(%s, %s, %d%s);",
                            c_string(name), c_string(lbl), argc, vn);
        }
        if (cg_extension_member_owner(g, name) == 0) {
            VarRef* gref = cg_lookup_global(g, name);
            if (gref != NULL)
                return strf("SwimCallValueVN(%s, %d%s);",
                            cg_read_var(g, gref), argc, vn);
        }
        if (g->ctx->has_self)
            return strf("SwimCallMethodVN(%s, %s, %s, %d%s);",
                        cg_read_self(g), c_string(name), c_string(lbl), argc,
                        vn);
        return strf("SwimCallGlobalVN(%s, %s, %d%s);", c_string(name),
                    c_string(lbl), argc, vn);
    }
    if (callee->kind == NK_SUBSCRIPT_EXPR &&
        node_get_nodes(callee, "args")->len == 0) {
        Ty* elem_ty = cg_type_name_of_expr(g, node_get_node(callee, "base"));
        if (elem_ty != NULL)
            return strf("SwimArrayInitVN(%s, %s, %d%s);",
                        cg_ty_desc(g, elem_ty), c_string(lbl), argc, vn);
    }
    if (callee->kind == NK_GENERIC_REF_EXPR) {
        Str gname = node_get_str(callee, "name");
        Ty* ty = cg_ty_of_name(g, gname);
        if (ty == NULL) {
            Node* nt = node_new(NK_NAMED_TYPE, 0, 0);
            node_set_str(nt, "name", gname);
            node_set_nodes(nt, "args", *node_get_nodes(callee, "args"));
            ty = cg_resolve_ty(g, nt);
        }
        return cg_construct_code(g, ty, gname, lbl, argc, vals);
    }
    if (callee->kind == NK_CLOSURE_EXPR) {
        Str fn = cg_gen_closure(g, callee, NULL);
        return strf("SwimCallValueVN(%s, %d%s);", fn, argc, vn);
    }
    {
        Str fn = cg_gen_expr(g, callee, NULL);
        return strf("SwimCallValueVN(%s, %d%s);", fn, argc, vn);
    }
}

static void cg_gen_call(CGen* g, Node* node, Str dst, Ty* expected) {
    Ctx* ctx = g->ctx;
    StrVec labels;
    StrVec vals;
    PendingWritebackVec posts;
    Node* callee = node_get_node(node, "callee");
    Str code;
    size_t i;
    (void)expected;
    vec_init(&labels);
    vec_init(&vals);
    vec_init(&posts);
    cg_gen_call_args(g, node_get_nodes(node, "args"),
                     node_get_node(node, "trailing_closure"), &labels, &vals,
                     &posts);
    if (callee->kind == NK_MEMBER_EXPR &&
        str_eq_cstr(node_get_str(callee, "name"), "init")) {
        Node* base = node_get_node(callee, "base");
        if (base->kind == NK_SELF_EXPR || base->kind == NK_SUPER_EXPR) {
            cg_gen_init_delegation(g, node, dst, &labels, &vals);
            for (i = 0; i < posts.len; i++) cg_run_writeback(g, &posts.data[i]);
            return;
        }
    }
    code = cg_call_code(g, node, &labels, &vals);
    if (str_ends_with_cstr(code, ";")) {
        ctx_line(ctx, strf("%s = %s", dst, code));
    } else {
        ctx_line(ctx, strf("%s = %s;", dst, code));
    }
    for (i = 0; i < posts.len; i++) cg_run_writeback(g, &posts.data[i]);
}

static void cg_gen_closure_into(CGen* g, Node* node, Str dst) {
    Ctx* ctx = g->ctx;
    JobParamVec params;
    NodeVec* pnode_params = node_get_nodes(node, "params");
    Ty* ret_ty;
    Job* job;
    size_t i;
    vec_init(&params);
    for (i = 0; i < pnode_params->len; i++) {
        Node* p = pnode_params->data[i];
        Node* pty = node_get_node(p, "ty");
        Ty* ty = pty != NULL ? cg_resolve_ty(g, pty) : UNKNOWN;
        vec_push(&params,
                 job_param(node_get_str(p, "name"), ty, str_make(NULL, 0), 0,
                           0));
    }
    if (params.len == 0) {
        int count = cg_max_implicit_param(g, node);
        int k;
        for (k = 0; k < count; k++)
            vec_push(&params,
                     job_param(strf("$%d", k), UNKNOWN, str_make(NULL, 0), 0,
                               0));
    }
    ret_ty = node_get_node(node, "ret_type") != NULL
                 ? cg_resolve_ty(g, node_get_node(node, "ret_type"))
                 : UNKNOWN;
    job = cg_make_closure_job(g, node_get_nodes(node, "body"), &params,
                              ret_ty, node,
                              node_get_bool(node, "implicit_return"));
    ctx_line(ctx,
             strf("%s = SwimMakeClosure(%s, __fr);", dst, job->cname));
}

static Str cg_gen_closure(CGen* g, Node* node, Ty* expected) {
    Ctx* ctx = g->ctx;
    JobParamVec params;
    NodeVec* pnode_params = node_get_nodes(node, "params");
    Ty* ret_ty;
    Job* job;
    Str t;
    size_t i;
    (void)expected;
    vec_init(&params);
    for (i = 0; i < pnode_params->len; i++) {
        Node* p = pnode_params->data[i];
        Node* pty = node_get_node(p, "ty");
        Ty* ty = pty != NULL ? cg_resolve_ty(g, pty) : UNKNOWN;
        vec_push(&params,
                 job_param(node_get_str(p, "name"), ty, str_make(NULL, 0), 0,
                           0));
    }
    if (params.len == 0) {
        int count = cg_max_implicit_param(g, node);
        int k;
        for (k = 0; k < count; k++)
            vec_push(&params,
                     job_param(strf("$%d", k), UNKNOWN, str_make(NULL, 0), 0,
                               0));
    }
    ret_ty = node_get_node(node, "ret_type") != NULL
                 ? cg_resolve_ty(g, node_get_node(node, "ret_type"))
                 : UNKNOWN;
    job = cg_make_closure_job(g, node_get_nodes(node, "body"), &params,
                              ret_ty, node,
                              node_get_bool(node, "implicit_return"));
    t = ctx_new_temp(ctx);
    ctx_line(ctx, strf("%s = SwimMakeClosure(%s, __fr);", t, job->cname));
    return t;
}

static Job* cg_make_closure_job(CGen* g, NodeVec* body, JobParamVec* params,
                                Ty* ret_ty, Node* node, int implicit) {
    Job* job = job_new_plain(g, "closure", cs("closure"));
    Ctx* saved;
    (void)node;
    job->params = *params;
    job->body = *body;
    job->ret_ty = ret_ty != NULL ? ret_ty : VOID;
    job->parent_ctx = g->ctx;
    job->closure_has_return = !implicit;
    saved = g->ctx;
    cg_emit_job(g, job);
    g->ctx = saved;
    return job;
}

static void cg_max_implicit_walk(Node* node, int* highest);

static void cg_max_implicit_walk_list(NodeVec* list, int* highest) {
    size_t i;
    for (i = 0; i < list->len; i++) cg_max_implicit_walk(list->data[i], highest);
}

static void cg_max_implicit_walk(Node* node, int* highest) {
    int s;
    if (node == NULL) return;
    if (node->kind == NK_IDENT) {
        Str name = node_get_str(node, "name");
        if (name.len > 1 && name.data[0] == '$') {
            int all_digits = 1;
            size_t i;
            int value = 0;
            for (i = 1; i < name.len; i++) {
                if (name.data[i] < '0' || name.data[i] > '9') {
                    all_digits = 0;
                    break;
                }
            }
            if (all_digits) {
                for (i = 1; i < name.len; i++)
                    value = value * 10 + (name.data[i] - '0');
                if (value > *highest) *highest = value;
            }
        }
    }
    for (s = 0; s < AST_NODE_SLOTS; s++)
        cg_max_implicit_walk(node->nodes[s], highest);
    for (s = 0; s < AST_LIST_SLOTS; s++)
        cg_max_implicit_walk_list(&node->lists[s], highest);
    for (s = 0; s < AST_LIST_SLOTS; s++) {
        TupleVec* tuples = &node->tlists[s];
        size_t i;
        for (i = 0; i < tuples->len; i++) {
            int e;
            for (e = 0; e < tuples->data[i].n; e++) {
                if (tuples->data[i].e[e].kind == TE_NODE)
                    cg_max_implicit_walk(tuples->data[i].e[e].n, highest);
            }
        }
    }
}

static int cg_max_implicit_param(CGen* g, Node* node) {
    int highest = -1;
    (void)g;
    cg_max_implicit_walk_list(node_get_nodes(node, "body"), &highest);
    return highest + 1;
}

static Str cg_read_lvalue(CGen* g, Node* node) {
    if (node->kind == NK_IDENT) {
        Str name = node_get_str(node, "name");
        VarRef* ref = cg_lookup_var(g, name);
        if (ref == NULL) ref = cg_lookup_global(g, name);
        if (ref == NULL) {
            cg_error(g, "use of unresolved identifier", node);
            return cs("");
        }
        return cg_read_var(g, ref);
    }
    if (node->kind == NK_MEMBER_EXPR) {
        Str recv = cg_gen_expr(g, node_get_node(node, "base"), NULL);
        return strf("SwimGetMember(%s, %s)", recv,
                    c_string(node_get_str(node, "name")));
    }
    if (node->kind == NK_SUBSCRIPT_EXPR) {
        Str base = cg_gen_expr(g, node_get_node(node, "base"), NULL);
        NodeVec* nargs = node_get_nodes(node, "args");
        StrVec argvals;
        size_t i;
        vec_init(&argvals);
        for (i = 0; i < nargs->len; i++)
            vec_push(&argvals,
                     cg_gen_expr(g, node_get_node(nargs->data[i], "expr"),
                                 NULL));
        return strf("SwimSubscriptGetVN(%s, %d%s)", base, (int)argvals.len,
                    cg_vn_args(&argvals));
    }
    if (node->kind == NK_SELF_EXPR) {
        VarRef* ref = cg_lookup_var(g, cs("self"));
        if (ref == NULL) return cs("SwimFrameGet(__fr, 0)");
        return cg_read_var(g, ref);
    }
    cg_error(g, "invalid assignment target", node);
    return cs("");
}

static void cg_gen_assign(CGen* g, Node* target, Str op, Node* value_node) {
    Ctx* ctx = g->ctx;
    if (target->kind == NK_IDENT &&
        str_eq_cstr(node_get_str(target, "name"), "_")) {
        cg_gen_expr(g, value_node, NULL);
        return;
    }
    if (target->kind == NK_IDENT) {
        Str name = node_get_str(target, "name");
        VarRef* ref = cg_lookup_var(g, name);
        Str value;
        if (ref == NULL) ref = cg_lookup_global(g, name);
        if (ref == NULL) {
            TypeInfo* static_ty = cg_static_var_owner(g, name);
            if (static_ty != NULL) {
                value = cg_gen_expr(g, value_node, NULL);
                if (!str_eq_cstr(op, "=")) {
                    Str cur = strf("SwimGetStatic(&%s, %s)",
                                   user_desc_of(g, static_ty),
                                   c_string(name));
                    value = strf("SwimBinary(%s, %s, %s)",
                                 c_string(op_without_last(op)), cur, value);
                }
                ctx_line(ctx,
                         strf("SwimSetStatic(&%s, %s, %s);",
                              user_desc_of(g, static_ty), c_string(name),
                              value));
                return;
            }
            {
                TypeInfo* inst = cg_instance_member_owner(g, name);
                if (inst != NULL) {
                    value = cg_gen_expr(g, value_node, NULL);
                    if (!str_eq_cstr(op, "=")) {
                        Str cur = strf("SwimGetMember(%s, %s)",
                                       cg_read_self(g), c_string(name));
                        value = strf("SwimBinary(%s, %s, %s)",
                                     c_string(op_without_last(op)), cur,
                                     value);
                    }
                    if (g->ctx->is_init && cg_is_stored_field(g, name))
                        ctx_line(ctx,
                                 strf("SwimInitField(%s, %s, %s);",
                                      cg_read_self(g), c_string(name),
                                      value));
                    else
                        ctx_line(ctx,
                                 strf("SwimSetMember(%s, %s, %s);",
                                      cg_read_self(g), c_string(name),
                                      value));
                    return;
                }
            }
            cg_error(g, "use of unresolved identifier", target);
            return;
        }
        value = cg_gen_expr(g, value_node, NULL);
        if (!str_eq_cstr(op, "=")) {
            Str cur = cg_read_var(g, ref);
            value = strf("SwimBinary(%s, %s, %s)",
                         c_string(op_without_last(op)), cur, value);
        }
        value = cg_coerce_temp(g, value, ref->ty);
        cg_store_var(g, ref, value);
        return;
    }
    if (target->kind == NK_MEMBER_EXPR) {
        Str recv = cg_gen_expr(g, node_get_node(target, "base"), NULL);
        Str value = cg_gen_expr(g, value_node, NULL);
        Str mname = node_get_str(target, "name");
        if (!str_eq_cstr(op, "=")) {
            Str cur = strf("SwimGetMember(%s, %s)", recv, c_string(mname));
            value = strf("SwimBinary(%s, %s, %s)",
                         c_string(op_without_last(op)), cur, value);
        }
        if (ctx->is_init &&
            node_get_node(target, "base")->kind == NK_SELF_EXPR &&
            cg_is_stored_field(g, mname)) {
            ctx_line(ctx, strf("SwimInitField(%s, %s, %s);", cg_read_self(g),
                               c_string(mname), value));
            return;
        }
        ctx_line(ctx, strf("SwimSetMember(%s, %s, %s);", recv,
                           c_string(mname), value));
        return;
    }
    if (target->kind == NK_SUBSCRIPT_EXPR) {
        Str base = cg_gen_expr(g, node_get_node(target, "base"), NULL);
        NodeVec* nargs = node_get_nodes(target, "args");
        StrVec argvals;
        Str value;
        size_t i;
        vec_init(&argvals);
        for (i = 0; i < nargs->len; i++)
            vec_push(&argvals,
                     cg_gen_expr(g, node_get_node(nargs->data[i], "expr"),
                                 NULL));
        value = cg_gen_expr(g, value_node, NULL);
        if (!str_eq_cstr(op, "=")) {
            Str cur = strf("SwimSubscriptGetVN(%s, %d%s)", base,
                           (int)argvals.len, cg_vn_args(&argvals));
            value = strf("SwimBinary(%s, %s, %s)",
                         c_string(op_without_last(op)), cur, value);
        }
        ctx_line(ctx, strf("SwimSubscriptSetVN(%s, %d, %s%s);", base,
                           (int)argvals.len, value, cg_vn_args(&argvals)));
        return;
    }
    cg_error(g, "invalid assignment target", target);
}

static Str cg_coerce_temp(CGen* g, Str value, Ty* ty) {
    Str t;
    if (ty == NULL || str_eq_cstr(ty->kind, "unknown") ||
        str_eq_cstr(ty->kind, "any") || str_eq_cstr(ty->kind, "generic") ||
        str_eq_cstr(ty->kind, "void"))
        return value;
    t = ctx_new_temp(g->ctx);
    ctx_line(g->ctx,
             strf("%s = SwimCoerceOwned(%s, %s);", t, value,
                  cg_ty_desc(g, ty)));
    return t;
}

static int cg_is_stored_field(CGen* g, Str name) {
    TypeInfo* info = g->ctx->type_info;
    TypeInfo* cur;
    if (info == NULL) return 0;
    if (map_has(info->computed, name)) return 0;
    cur = info;
    while (cur != NULL) {
        if (type_info_field(cur, name) != NULL) return 1;
        cur = cur->superclass;
    }
    return 0;
}

/* ------------------------------------------------------- types / names -- */

static Ty* cg_ty_of_name(CGen* g, Str name) {
    TypeInfo* info = g->ctx != NULL ? g->ctx->type_info : NULL;
    TypeInfo* cur = info;
    const char* prim;
    while (cur != NULL) {
        Str candidate = strf("%s.%s", cur->name, name);
        TypeInfo* nested = map_get(g->reg->types, candidate);
        if (nested != NULL) return cg_self_type(g, nested);
        cur = cur->parent;
    }
    {
        TypeInfo* direct = map_get(g->reg->types, name);
        if (direct != NULL) return cg_self_type(g, direct);
    }
    {
        Node* alias = map_get(g->reg->aliases, name);
        if (alias != NULL)
            return cg_resolve_ty(g, node_get_node(alias, "ty"));
    }
    prim = prim_kind_for_swift(name);
    if (prim != NULL) return ty_prim_cstr(prim);
    if (str_eq_cstr(name, "Array")) return ty_array(ty_generic(cs("T")));
    if (str_eq_cstr(name, "Dictionary"))
        return ty_dict(ty_generic(cs("K")), ty_generic(cs("V")));
    if (str_eq_cstr(name, "Set")) return ty_set(ty_generic(cs("T")));
    if (str_eq_cstr(name, "Optional") ||
        str_eq_cstr(name, "Swift.Optional"))
        return ty_optional(UNKNOWN);
    return NULL;
}

static Ty* cg_type_name_of_expr(CGen* g, Node* node) {
    if (node->kind == NK_IDENT) return cg_ty_of_name(g, node_get_str(node, "name"));
    if (node->kind == NK_GENERIC_REF_EXPR) {
        Ty* base = cg_ty_of_name(g, node_get_str(node, "name"));
        if (base != NULL && str_eq_cstr(base->kind, "named")) {
            NodeVec* args = node_get_nodes(node, "args");
            Ty** types = aalloc((args->len != 0 ? args->len : 1) *
                                sizeof *types);
            size_t i;
            for (i = 0; i < args->len; i++)
                types[i] = cg_resolve_ty(g, args->data[i]);
            return ty_named(base->name, types, args->len);
        }
        return base;
    }
    if (node->kind == NK_MEMBER_EXPR) {
        Ty* base = cg_type_name_of_expr(g, node_get_node(node, "base"));
        if (base != NULL && str_eq_cstr(base->kind, "named")) {
            Str nested_name = strf("%s.%s", base->name,
                                   node_get_str(node, "name"));
            TypeInfo* nested = map_get(g->reg->types, nested_name);
            if (nested != NULL) return cg_self_type(g, nested);
        }
    }
    return NULL;
}

static TypeInfo* cg_static_var_owner(CGen* g, Str name) {
    TypeInfo* cur = g->ctx->type_info;
    while (cur != NULL) {
        ComputedProp* cp;
        if (map_has(cur->static_vars, name)) return cur;
        cp = map_get(cur->computed, name);
        if (cp != NULL && cp->is_static) return cur;
        cur = cur->superclass;
    }
    return NULL;
}

static TypeInfo* cg_instance_member_owner(CGen* g, Str name) {
    TypeInfo* info = g->ctx->type_info;
    TypeInfo* cur;
    if (info == NULL || !g->ctx->has_self) return NULL;
    cur = info;
    while (cur != NULL) {
        FuncVec* m;
        if (type_info_field(cur, name) != NULL) return cur;
        if (map_has(cur->computed, name)) return cur;
        m = map_get(cur->methods, name);
        if (m != NULL && m->len > 0) return cur;
        cur = cur->superclass;
    }
    return NULL;
}

/* Extension-declared members are kept in `reg.extensions` and are not merged
 * into `TypeInfo`; report whether the type's extension declares `name` (used to
 * keep member access shadowing module globals). */
static int cg_extension_member_owner(CGen* g, Str name) {
    TypeInfo* info = g->ctx->type_info;
    ExtensionInfo* ext;
    if (info == NULL || !g->ctx->has_self) return 0;
    ext = map_get(g->reg->extensions, info->name);
    if (ext == NULL) return 0;
    if (map_has(ext->methods, name) || map_has(ext->computed, name) ||
        map_has(ext->static_funcs, name))
        return 1;
    return 0;
}

static TypeInfo* cg_static_func_owner(CGen* g, Str name) {
    TypeInfo* cur = g->ctx->type_info;
    while (cur != NULL) {
        if (map_has(cur->static_funcs, name)) return cur;
        cur = cur->superclass;
    }
    return NULL;
}

/* --------------------------------------------------------- codegen exprs -- */

static Str cg_string_literal(CGen* g, Node* node, Ty* expected) {
    TupleVec* parts = node_get_tuples(node, "parts");
    StrVec out;
    size_t i;
    if (expected != NULL && str_eq_cstr(expected->kind, "char")) {
        if (parts->len == 1 &&
            str_eq_cstr(parts->data[0].e[0].s, "text")) {
            Str text = parts->data[0].e[1].s;
            if (text.len == 1)
                return strf("SwimChar(%d)",
                            (int)(unsigned char)text.data[0]);
        }
    }
    vec_init(&out);
    for (i = 0; i < parts->len; i++) {
        TupleElem* e = &parts->data[i].e[0];
        if (str_eq_cstr(e->s, "text")) {
            Str text = parts->data[i].e[1].s;
            if (text.data != NULL && text.len != 0)
                vec_push(&out, strf("SwimCStr(%s)", c_string(text)));
        } else {
            Str val = cg_gen_expr(g, parts->data[i].e[1].n, NULL);
            vec_push(&out, strf("SwimStr(%s)", val));
        }
    }
    if (out.len == 0) return cs("SwimCStr(\"\")");
    if (out.len == 1) return out.data[0];
    return strf("SwimConcat(%d, %s)", (int)out.len,
                join_strs(&out, ", "));
}

static Str cg_magic_literal(CGen* g, Node* node) {
    Str kind = node_get_str(node, "kind");
    Str name;
    if (str_eq_cstr(kind, "file")) {
        Str base = g->filename;
        size_t i = base.len;
        while (i-- > 0) {
            if (base.data[i] == '/') {
                base = str_slice(base, i + 1, base.len);
                break;
            }
        }
        return strf("SwimCStr(%s)", c_string(base));
    }
    if (str_eq_cstr(kind, "line")) return strf("SwimInt(%d)", node->line);
    if (str_eq_cstr(kind, "column")) return strf("SwimInt(%d)", node->col);
    name = g->ctx->proc_name.data != NULL && g->ctx->proc_name.len != 0
               ? g->ctx->proc_name
               : cs("main");
    if (!str_eq_cstr(name, "main") && !str_ends_with_cstr(name, "()"))
        name = strf("%s()", name);
    return strf("SwimCStr(%s)", c_string(name));
}

static Str cg_expr_code(CGen* g, Node* node, Ty* expected) {
    Ctx* ctx = g->ctx;
    switch (node->kind) {
    case NK_INT_LIT:
        return strf("SwimInt(%s)",
                    strip_underscores(node_get_str(node, "text")));
    case NK_FLOAT_LIT:
        return strf("SwimDouble(%s)",
                    strip_underscores(node_get_str(node, "text")));
    case NK_BOOL_LIT:
        return strf("SwimBool(%z)", node_get_bool(node, "value") ? "1" : "0");
    case NK_STRING_LIT:
        return cg_string_literal(g, node, expected);
    case NK_NIL_LIT:
        return cs("SwimNone()");
    case NK_MAGIC_LIT:
        return cg_magic_literal(g, node);
    case NK_IDENT: {
        Str name = node_get_str(node, "name");
        VarRef* ref = cg_lookup_var(g, name);
        TypeInfo* owner;
        if (ref != NULL) return cg_read_var(g, ref);
        {
            Ty* ty = cg_ty_of_name(g, name);
            if (ty != NULL)
                return strf("SwimTypeValue(%s)", cg_ty_desc(g, ty));
        }
        owner = cg_static_var_owner(g, name);
        if (owner == NULL && (str_eq_cstr(name, "allCases") ||
                              str_eq_cstr(name, "fromRaw"))) {
            TypeInfo* cur = ctx->type_info;
            while (cur != NULL) {
                if (str_eq_cstr(cur->kind, "enum"))
                    return strf("SwimGetStatic(&%s, %s)",
                                user_desc_of(g, cur), c_string(name));
                cur = cur->superclass;
            }
        }
        if (owner != NULL)
            return strf("SwimGetStatic(&%s, %s)", user_desc_of(g, owner),
                        c_string(name));
        if (ctx->has_self && (str_eq_cstr(name, "rawValue") ||
                              str_eq_cstr(name, "hashValue"))) {
            TypeInfo* ti = ctx->type_info;
            if (ti != NULL && str_eq_cstr(ti->kind, "enum"))
                return strf("SwimGetMember(%s, %s)", cg_read_self(g),
                            c_string(name));
        }
        {
            TypeInfo* inst = cg_instance_member_owner(g, name);
            if (inst != NULL) {
                FuncVec* m = map_get(inst->methods, name);
                if (m != NULL && m->len > 0)
                    return strf("SwimBindMethod(%s, %s, \"\")",
                                cg_read_self(g), c_string(name));
                return strf("SwimGetMember(%s, %s)", cg_read_self(g),
                            c_string(name));
            }
        }
        {
            FuncVec fns = registry_find_functions(g->reg, name);
            if (fns.len > 0 || is_builtin_func(name))
                return strf("SwimBindGlobalFn(%s, \"\")", c_string(name));
        }
        /* Extension members are not in TypeInfo, so a name that only the
         * type's extension declares still means "member access on self". */
        if (cg_extension_member_owner(g, name) != 0)
            return strf("SwimGetMember(%s, %s)", cg_read_self(g),
                        c_string(name));
        /* Module-level globals must resolve before the generic self-member
         * fallback; otherwise a global referenced inside a method compiles to
         * a member lookup on self (which yields nil at run time). */
        {
            VarRef* gref = cg_lookup_global(g, name);
            if (gref != NULL) return cg_read_var(g, gref);
        }
        if (ctx->has_self)
            return strf("SwimGetMember(%s, %s)", cg_read_self(g),
                        c_string(name));
        if (cg_static_func_owner(g, name) != NULL)
            return strf("SwimBindGlobalFn(%s, \"\")", c_string(name));
        cg_error(g, "use of unresolved identifier", node);
        return cs("");
    }
    case NK_SELF_EXPR: {
        VarRef* ref = cg_lookup_var(g, cs("self"));
        if (ref == NULL) return cs("SwimFrameGet(__fr, 0)");
        return cg_read_var(g, ref);
    }
    case NK_MEMBER_EXPR: {
        Node* base = node_get_node(node, "base");
        Str mname = node_get_str(node, "name");
        if (base->kind == NK_IDENT &&
            cg_lookup_var(g, node_get_str(base, "name")) != NULL) {
            if (node_get_bool(node, "optional"))
                return strf("SwimOptionalMember(%s, %s)",
                            cg_gen_expr(g, base, NULL), c_string(mname));
            return strf("SwimGetMember(%s, %s)",
                        cg_gen_expr(g, base, NULL), c_string(mname));
        }
        {
            Ty* ty = cg_type_name_of_expr(g, base);
            if (ty != NULL) {
                TypeInfo* info = str_eq_cstr(ty->kind, "named")
                                     ? map_get(g->reg->types, ty->name)
                                     : NULL;
                if (info != NULL && str_eq_cstr(info->kind, "enum") &&
                    type_info_enum_case(info, mname) != NULL)
                    return strf("SwimEnumCaseVN(%s, %s, 0)",
                                cg_ty_desc(g, ty), c_string(mname));
                return strf("SwimGetStatic(%s, %s)", cg_ty_desc(g, ty),
                            c_string(mname));
            }
        }
        if (node_get_bool(node, "optional"))
            return strf("SwimOptionalMember(%s, %s)",
                        cg_gen_expr(g, base, NULL), c_string(mname));
        return strf("SwimGetMember(%s, %s)", cg_gen_expr(g, base, NULL),
                    c_string(mname));
    }
    case NK_SUBSCRIPT_EXPR: {
        Str base = cg_gen_expr(g, node_get_node(node, "base"), NULL);
        NodeVec* nargs = node_get_nodes(node, "args");
        StrVec argvals;
        size_t i;
        vec_init(&argvals);
        for (i = 0; i < nargs->len; i++)
            vec_push(&argvals,
                     cg_gen_expr(g, node_get_node(nargs->data[i], "expr"),
                                 NULL));
        if (node_get_bool(node, "optional"))
            return strf("SwimOptionalSubscriptVN(%s, %d%s)", base,
                        (int)argvals.len, cg_vn_args(&argvals));
        return strf("SwimSubscriptGetVN(%s, %d%s)", base, (int)argvals.len,
                    cg_vn_args(&argvals));
    }
    case NK_FORCE_EXPR:
        return strf("SwimUnwrap(%s)",
                    cg_gen_expr(g, node_get_node(node, "operand"), NULL));
    case NK_UNARY_EXPR: {
        Str op = c_string(node_get_str(node, "op"));
        Str operand = cg_gen_expr(g, node_get_node(node, "operand"), NULL);
        return strf("SwimUnary(%s, %s)", op, operand);
    }
    case NK_POSTFIX_EXPR: {
        Str op = c_string(node_get_str(node, "op"));
        Str operand = cg_gen_expr(g, node_get_node(node, "operand"), NULL);
        return strf("SwimUnary(%s, %s)", op, operand);
    }
    case NK_BINARY_EXPR: {
        Str op = node_get_str(node, "op");
        if (str_eq_cstr(op, "...") || str_eq_cstr(op, "..<")) {
            Str lo = cg_gen_expr(g, node_get_node(node, "left"), NULL);
            Str hi = cg_gen_expr(g, node_get_node(node, "right"), NULL);
            return strf("SwimRangeFrom(%s, %s, %d)", lo, hi,
                        str_eq_cstr(op, "...") ? 1 : 0);
        }
        if (str_eq_cstr(op, "??")) {
            Str left = cg_gen_expr(g, node_get_node(node, "left"), NULL);
            Str right = cg_gen_expr(g, node_get_node(node, "right"), NULL);
            return strf("SwimCoalesce(%s, %s)", left, right);
        }
        {
            Str left = cg_gen_expr(g, node_get_node(node, "left"), NULL);
            Str right = cg_gen_expr(g, node_get_node(node, "right"), NULL);
            return strf("SwimBinary(%s, %s, %s)", c_string(op), left, right);
        }
    }
    case NK_CAST_EXPR: {
        Str mode = node_get_str(node, "mode");
        int m = 2;
        Str expr;
        Str desc;
        if (str_eq_cstr(mode, "as?")) m = 1;
        expr = cg_gen_expr(g, node_get_node(node, "expr"), NULL);
        desc = cg_ty_desc(g, cg_resolve_ty(g, node_get_node(node, "ty")));
        return strf("SwimCast(%s, %s, %d)", expr, desc, m);
    }
    case NK_TYPE_CHECK_EXPR: {
        Str expr = cg_gen_expr(g, node_get_node(node, "expr"), NULL);
        Str desc = cg_ty_desc(g, cg_resolve_ty(g, node_get_node(node, "ty")));
        return strf("SwimCast(%s, %s, 0)", expr, desc);
    }
    case NK_CLOSURE_EXPR:
        return cg_gen_closure(g, node, expected);
    case NK_ARRAY_LIT: {
        NodeVec* items = node_get_nodes(node, "items");
        StrVec vals;
        Str elem_desc = cs("NULL");
        size_t i;
        vec_init(&vals);
        for (i = 0; i < items->len; i++)
            vec_push(&vals, cg_gen_expr(g, items->data[i], NULL));
        if (expected != NULL && str_eq_cstr(expected->kind, "array"))
            elem_desc = cg_ty_desc(g, ty_elem(expected));
        return strf("SwimArrayFromVN(%d, %s%s)", (int)vals.len, elem_desc,
                    cg_vn_args(&vals));
    }
    case NK_DICT_LIT: {
        TupleVec* pairs = node_get_tuples(node, "pairs");
        StrVec keys;
        StrVec values;
        Str key_desc = cs("NULL");
        Str value_desc = cs("NULL");
        size_t i;
        vec_init(&keys);
        vec_init(&values);
        for (i = 0; i < pairs->len; i++)
            vec_push(&keys, cg_gen_expr(g, pairs->data[i].e[0].n, NULL));
        for (i = 0; i < pairs->len; i++)
            vec_push(&values, cg_gen_expr(g, pairs->data[i].e[1].n, NULL));
        if (expected != NULL && str_eq_cstr(expected->kind, "dict")) {
            key_desc = cg_ty_desc(g, ty_dict_key(expected));
            value_desc = cg_ty_desc(g, ty_value(expected));
        }
        {
            StrVec all;
            vec_init(&all);
            for (i = 0; i < keys.len; i++) vec_push(&all, keys.data[i]);
            for (i = 0; i < values.len; i++) vec_push(&all, values.data[i]);
            return strf("SwimDictFromVN(%d, %s, %s%s)", (int)keys.len,
                        key_desc, value_desc, cg_vn_args(&all));
        }
    }
    case NK_TUPLE_LIT: {
        TupleVec* items = node_get_tuples(node, "items");
        StrVec vals;
        StrVec labels;
        Ty** types;
        Str desc;
        size_t i;
        vec_init(&vals);
        vec_init(&labels);
        types = aalloc((items->len != 0 ? items->len : 1) * sizeof *types);
        for (i = 0; i < items->len; i++)
            vec_push(&vals, cg_gen_expr(g, items->data[i].e[1].n, NULL));
        for (i = 0; i < items->len; i++) {
            TupleElem* label = &items->data[i].e[0];
            if (label->kind == TE_STR)
                vec_push(&labels, label->s);
            else
                vec_push(&labels, strf("%d", (int)i));
            types[i] = UNKNOWN;
        }
        desc = cg_ty_desc(g, ty_tuple(types, items->len,
                                      labels.data != NULL ? labels.data : NULL,
                                      labels.len));
        return strf("SwimCoerce(SwimTupleFromVN(%d%s), %s)", (int)vals.len,
                    cg_vn_args(&vals), desc);
    }
    case NK_CASE_REF_EXPR: {
        NodeVec* args = node_get_nodes(node, "args");
        StrVec vals;
        size_t i;
        vec_init(&vals);
        for (i = 0; i < args->len; i++)
            vec_push(&vals,
                     cg_gen_expr(g, node_get_node(args->data[i], "expr"),
                                 NULL));
        return strf("SwimEnumCaseAnyVN(%s, %d%s)",
                    c_string(node_get_str(node, "name")), (int)vals.len,
                    cg_vn_args(&vals));
    }
    case NK_GENERIC_REF_EXPR: {
        Str name = node_get_str(node, "name");
        Ty* ty = cg_ty_of_name(g, name);
        if (ty != NULL) return strf("SwimTypeValue(%s)", cg_ty_desc(g, ty));
        cg_error(g, "unknown type", node);
        return cs("");
    }
    case NK_ASSIGN_EXPR:
        cg_gen_assign(g, node_get_node(node, "target"),
                      node_get_str(node, "op"),
                      node_get_node(node, "value"));
        return cs("SwimVoid()");
    default:
        cg_error(g, "unsupported expression", node);
        return cs("");
    }
}

static void cg_gen_local_func(CGen* g, Node* decl) {
    Ctx* ctx = g->ctx;
    JobParamVec params;
    NodeVec* plist = node_get_nodes(decl, "params");
    Ty* ret_ty;
    Job* job;
    Ctx* saved;
    VarRef* ref;
    Str slot;
    size_t i;
    vec_init(&params);
    for (i = 0; i < plist->len; i++) {
        Node* p = plist->data[i];
        Node* pty = node_get_node(p, "ty");
        Ty* ty = pty != NULL ? cg_resolve_ty(g, pty) : UNKNOWN;
        int is_variadic = node_get_bool(p, "is_variadic");
        if (is_variadic) ty = ty_array(ty);
        {
            JobParam jp = job_param(node_get_str(p, "name"), ty,
                                    node_get_opt_str(p, "label"),
                                    pty != NULL && pty->kind == NK_INOUT_TYPE,
                                    is_variadic);
            jp.default_expr = node_get_node(p, "default");
            vec_push(&params, jp);
        }
    }
    ret_ty = node_get_node(decl, "ret") != NULL
                 ? cg_resolve_ty(g, node_get_node(decl, "ret"))
                 : VOID;
    job = job_new_plain(g, "closure", node_get_str(decl, "name"));
    job->params = params;
    job->body = *node_get_nodes(decl, "body");
    job->ret_ty = ret_ty;
    job->parent_ctx = ctx;
    job->closure_has_return = 1;
    saved = g->ctx;
    cg_emit_job(g, job);
    g->ctx = saved;
    ctx = g->ctx;
    slot = strf("%d", ctx_slot_for_node(ctx, decl));
    ref = varref_new("localfn", ctx_slot_for_node(ctx, decl), 0, UNKNOWN, decl);
    ctx_bind(ctx, node_get_str(decl, "name"), ref);
    ctx_line(ctx, strf("SwimFrameSet(__fr, %s, SwimMakeClosure(%s, __fr));",
                       slot, job->cname));
}

/* =============================================================== assembly == */

static Str cg_emit(CGen* g) {
    StrVec parts;
    size_t i;
    cg_emit_user_types(g);
    cg_emit_registration_function(g);
    cg_emit_main(g);
    cg_emit_functions(g);
    vec_init(&parts);
    vec_push(&parts, strf("/* Generated by Swim %z -- direct C backend. */",
                          CSEED_SWIM_VERSION));
    vec_push(&parts, cs("#include \"swimrt.h\""));
    vec_push(&parts, cs(""));
    for (i = 0; i < g->data_names.len; i++)
        vec_push(&parts, strf("static SwimType %s;", g->data_names.data[i]));
    vec_push(&parts, cs(""));
    for (i = 0; i < g->data_defs.len; i++)
        vec_push(&parts, g->data_defs.data[i]);
    for (i = 0; i < map_len(g->type_defs); i++) {
        Str key = map_key_at(g->type_defs, i);
        Str* val = map_value_at(g->type_defs, i);
        vec_push(&parts, strf("static SwimType %s = %s;", key, *val));
    }
    vec_push(&parts, cs(""));
    for (i = 0; i < g->fn_protos.len; i++)
        vec_push(&parts, g->fn_protos.data[i]);
    vec_push(&parts, cs(""));
    vec_push(&parts, g->registration_code);
    vec_push(&parts, cs(""));
    for (i = 0; i < g->fn_defs.len; i++)
        vec_push(&parts, g->fn_defs.data[i]);
    vec_push(&parts, cs(""));
    vec_push(&parts, g->main_code);
    return strf("%s\n", join_strs(&parts, "\n"));
}

Str generate(Node* module, Registry* registry, const char* filename) {
    CGen* g = aalloc(sizeof *g);
    size_t i;
    memset(g, 0, sizeof *g);
    g->module = module;
    g->reg = registry;
    g->filename = cs(filename != NULL ? filename : "<input>");
    g->ctx = NULL;
    vec_init(&g->jobs);
    vec_init(&g->prologues);
    vec_init(&g->data_defs);
    vec_init(&g->data_names);
    vec_init(&g->fn_protos);
    vec_init(&g->fn_defs);
    vec_init(&g->registrations);
    vec_init(&g->static_inits);
    vec_init(&g->type_infos);
    vec_init(&g->raw_regs);
    vec_init(&g->main_stmts);
    vec_init(&g->main_stmts_decls);
    g->type_defs = map_new();
    g->ty_desc_names = map_new();
    g->global_slots = map_new();
    g->static_slots = map_new();
    g->user_desc = map_new();
    g->string_literals = map_new();
    g->init_jobs = map_new();
    g->globals_ty = map_new();
    g->registration_code = cs("");
    g->main_code = cs("");
    (void)i;
    cg_collect(g);
    return cg_emit(g);
}
