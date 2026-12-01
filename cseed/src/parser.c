/* parser.c -- recursive-descent + Pratt parser (port of src/swim/parser.sw).
 *
 * The control flow, the helper names and the token handling mirror the reference
 * oracle line for line; see parser.h for the backtracking technique.  Node
 * `line`/`col` values are reproduced exactly as reference sets them (often from
 * `self.peek()` *after* the construct that was just parsed), because the
 * canonical dump contains them.
 */
#include "parser.h"

#include <setjmp.h>
#include <stdio.h>
#include <string.h>

#include "ast.h"
#include "lexer.h"
#include "util.h"

#if defined(__GNUC__) || defined(__clang__)
#define CS_NORETURN __attribute__((noreturn))
#define CS_PRINTF(a, b) __attribute__((format(printf, a, b)))
#else
#define CS_NORETURN
#define CS_PRINTF(a, b)
#endif

/* ------------------------------------------------------------------------- */
/* Module constants (top of the reference parser)                            */
/* ------------------------------------------------------------------------- */

static const char* const ASSIGN_OPS[] = {
    "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "??\?=",
    NULL};

static const char* const RIGHT_ASSOC[] = {
    "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "??\?=",
    "??", NULL};

static const struct {
    const char* op;
    double prec;
} PREC_TABLE[] = {
    {"=", 1},    {"+=", 1},   {"-=", 1},   {"*=", 1},   {"/=", 1},
    {"%=", 1},   {"&=", 1},   {"|=", 1},   {"^=", 1},   {"<<=", 1},
    {">>=", 1},  {"??\?=", 1},  {"?", 2},    {"??", 3},   {"||", 4},
    {"&&", 5},   {"==", 6},   {"!=", 6},   {"<", 6},    {"<=", 6},
    {">", 6},    {">=", 6},   {"===", 6},  {"!==", 6},  {"~=", 6},
    {"...", 8},  {"..<", 8},  {"+", 9},    {"-", 9},    {"|", 9},
    {"^", 9},    {"&+", 9},   {"&-", 9},   {"*", 10},   {"/", 10},
    {"%", 10},   {"&", 10},   {"&*", 10},  {"<<", 11},  {">>", 11},
};

#define CAST_PREC 7.0

static const struct {
    const char* name;
    double prec;
} STANDARD_PRECEDENCE_GROUPS[] = {
    {"AssignmentPrecedence", 1.0},
    {"TernaryPrecedence", 2.0},
    {"DefaultPrecedence", 2.5},
    {"LogicalDisjunctionPrecedence", 4.0},
    {"LogicalConjunctionPrecedence", 5.0},
    {"ComparisonPrecedence", 6.0},
    {"CastingPrecedence", 7.0},
    {"RangeFormationPrecedence", 8.0},
    {"AdditionPrecedence", 9.0},
    {"MultiplicationPrecedence", 10.0},
    {"BitwiseShiftPrecedence", 11.0},
};

static const char* const MODIFIER_WORDS[] = {
    "public",     "private",     "internal",    "fileprivate", "open",
    "final",      "static",      "mutating",    "nonmutating", "override",
    "required",   "convenience", "lazy",        "weak",        "unowned",
    "indirect",   "dynamic",     "optional",    "prefix",      "postfix",
    "infix",      "nonisolated", "class",       "__consuming", "borrowing",
    "consuming",  NULL};

static const char* const MEMBER_CONTEXTUAL[] = {
    "get", "set", "willSet", "didSet", "init", "self", "Type", "none", "some",
    NULL};

static const char* const RAW_TYPES[] = {
    "Int",   "Int8",   "Int16",  "Int32",  "Int64", "UInt",  "UInt8",
    "UInt16", "UInt32", "UInt64", "String", "Character", "Double", "Float",
    "Bool",  NULL};

static const char* const CONTROL_KEYWORDS[] = {"for", "while", "repeat",
                                               "switch", "do", "if", NULL};

static const char* const ACCESSOR_NAMES[] = {"get", "set", "willSet", "didSet",
                                             NULL};

/* ------------------------------------------------------------------------- */
/* Parser state                                                              */
/* ------------------------------------------------------------------------- */

typedef struct GroupDef {
    Str assoc;
    StrVec higher;
    StrVec lower;
} GroupDef;

typedef struct ClosureSig {
    NodeVec params;
    Node* ret_type;
} ClosureSig;

struct Parser {
    Str src;
    const char* filename;
    TokenVec toks;
    size_t pos;
    int no_trailing;
    StrMap* prefix_ops;        /* set of Str */
    StrMap* postfix_ops;       /* set of Str */
    StrMap* operator_fixities; /* Str -> StrMap* (set of fixity names) */
    StrMap* op_groups;         /* Str -> Str* */
    StrMap* group_assoc;       /* Str -> Str* */
    StrMap* group_precedence;  /* Str -> double* */
    StrMap* prec;              /* Str -> double* */
    StrMap* right_assoc;       /* set of Str */
    ErrCtx* err;
};

/* ------------------------------------------------------------------------- */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------- */

/* NUL-terminated view of a `Str` (interned strings always are). */
static const char* scstr(Str s) { return s.data ? s.data : ""; }

static int str_in_list(Str v, const char* const* list) {
    size_t i;
    for (i = 0; list[i]; i++) {
        if (str_eq_cstr(v, list[i])) return 1;
    }
    return 0;
}

static void set_add(StrMap* m, Str key) { map_put(m, key, (void*)1); }

static void map_put_str(StrMap* m, Str key, Str v) {
    Str* p = aalloc(sizeof *p);
    *p = v;
    map_put(m, key, p);
}

static Str map_get_str(StrMap* m, Str key, Str dflt) {
    Str* p = map_get(m, key);
    return p ? *p : dflt;
}

static void map_put_num(StrMap* m, Str key, double v) {
    double* p = aalloc(sizeof *p);
    *p = v;
    map_put(m, key, p);
}

static double* map_get_num(StrMap* m, Str key) {
    return (double*)map_get(m, key);
}

static Str str_concat3(Str a, const char* mid, Str b) {
    Buf buf;
    buf_init(&buf);
    buf_put_str(&buf, a);
    buf_puts(&buf, mid);
    buf_put_str(&buf, b);
    return buf_str(&buf);
}

/* ------------------------------------------------------------------------- */
/* Tokens                                                                    */
/* ------------------------------------------------------------------------- */

static Token peek(Parser* p, int off) {
    size_t idx;
    if (off < 0) off = 0;
    idx = p->pos + (size_t)off;
    if (idx >= p->toks.len) return p->toks.data[p->toks.len - 1];
    return p->toks.data[idx];
}

static Token advance(Parser* p) {
    Token tok = p->toks.data[p->pos];
    if (!str_eq(tok.kind, TK_EOF)) p->pos++;
    return tok;
}

static int at_kind(Parser* p, Str kind) {
    return str_eq(peek(p, 0).kind, kind);
}

static int at_kind_value(Parser* p, Str kind, const char* value) {
    Token t = peek(p, 0);
    return str_eq(t.kind, kind) && str_eq_cstr(t.value, value);
}

static int at_op(Parser* p, const char* value) {
    return at_kind_value(p, TK_OP, value);
}

static int at_punct(Parser* p, const char* value) {
    return at_kind_value(p, TK_PUNCT, value);
}

static int at_kw(Parser* p, const char* value) {
    return at_kind_value(p, TK_KEYWORD, value);
}

static int at_ident_value(Parser* p, const char* value) {
    return at_kind_value(p, TK_IDENT, value);
}

static int consume_op(Parser* p, const char* value) {
    if (at_op(p, value)) {
        advance(p);
        return 1;
    }
    return 0;
}

static int consume_punct(Parser* p, const char* value) {
    if (at_punct(p, value)) {
        advance(p);
        return 1;
    }
    return 0;
}

static int consume_kw(Parser* p, const char* value) {
    if (at_kw(p, value)) {
        advance(p);
        return 1;
    }
    return 0;
}

/* the reference parser's `error()`: raise at the current token.              */
static void p_error(Parser* p, const char* msg) CS_NORETURN;
static void p_error(Parser* p, const char* msg) {
    Token t = peek(p, 0);
    err_raise(p->err, t.line, t.col, "%s", msg);
}

static void p_errorf(Parser* p, const char* fmt, ...) CS_NORETURN CS_PRINTF(2, 3);
static void p_errorf(Parser* p, const char* fmt, ...) {
    Token t = peek(p, 0);
    va_list ap;
    va_start(ap, fmt);
    {
        va_list ap2;
        int n;
        char* msg;
        va_copy(ap2, ap);
        n = vsnprintf(NULL, 0, fmt, ap2);
        va_end(ap2);
        if (n < 0) n = 0;
        msg = aalloc((size_t)n + 1);
        vsnprintf(msg, (size_t)n + 1, fmt, ap);
        va_end(ap);
        err_raise(p->err, t.line, t.col, "%s", msg);
    }
}

static Token expect_op(Parser* p, const char* value) {
    if (!at_op(p, value)) p_errorf(p, "expected '%s'", value);
    return advance(p);
}

static Token expect_punct(Parser* p, const char* value) {
    if (!at_punct(p, value)) p_errorf(p, "expected '%s'", value);
    return advance(p);
}

static Token expect_kw(Parser* p, const char* value) {
    if (!at_kw(p, value)) p_errorf(p, "expected '%s'", value);
    return advance(p);
}

/* the reference implementation's `expect_ident(what)`; returns the token's value. */
static Str expect_ident(Parser* p, const char* what) {
    Token tok = peek(p, 0);
    if (str_eq(tok.kind, TK_IDENT) ||
        (str_eq(tok.kind, TK_KEYWORD) && str_in_list(tok.value, MEMBER_CONTEXTUAL)))
        return advance(p).value;
    p_errorf(p, "expected %s, found '%s'", what, scstr(tok.value));
}

/* ---------------------------------------------------------------- guards --- */

/* Runs `fn` with a recovery point installed on the parser's error context.
 * Returns non-zero when `fn` succeeded; a raised diagnostic is swallowed (the
 * error state is left consumed) and the caller restores the token position. */
typedef int (*GuardFn)(Parser* p, void* ctx);

static int guarded(Parser* p, GuardFn fn, void* ctx) {
    jmp_buf saved;
    volatile int ok = 0;
    int no_trailing = p->no_trailing; /* the reference implementation's try/finally around it */
    memcpy(&saved, &p->err->jmp, sizeof(jmp_buf));
    if (setjmp(p->err->jmp) == 0) {
        if (fn(p, ctx)) ok = 1;
    }
    memcpy(&p->err->jmp, &saved, sizeof(jmp_buf));
    p->no_trailing = no_trailing;
    return ok;
}

/* ------------------------------------------------------- generic args ------ */

/* Consume a single '>' even when the lexer produced '>>' or '>>>'. */
static void consume_generic_close(Parser* p) {
    Token* t = &p->toks.data[p->pos];
    Str rest;
    if (!(str_eq(t->kind, TK_OP) && str_starts_with_cstr(t->value, ">")))
        p_error(p, "expected '>'");
    rest = str_slice(t->value, 1, t->value.len);
    if (rest.len) {
        Token nt;
        nt.kind = TK_OP;
        nt.value = rest;
        nt.line = t->line;
        nt.col = t->col + 1;
        vec_init(&nt.parts);
        *t = nt;
    } else {
        advance(p);
    }
}

static void skip_balanced(Parser* p, const char* open_ch, const char* close_ch) {
    int depth = 1;
    expect_punct(p, open_ch);
    while (depth > 0) {
        Token tok;
        if (at_kind(p, TK_EOF)) p_errorf(p, "expected '%s'", close_ch);
        tok = advance(p);
        if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, open_ch))
            depth++;
        else if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, close_ch))
            depth--;
    }
}

/* ------------------------------------------------------------------------- */
/* Forward declarations                                                      */
/* ------------------------------------------------------------------------- */

static Node* parse_module(Parser* p);
static Node* parse_decl(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_statement(Parser* p);
static Node* parse_expression(Parser* p);
static Node* parse_binary(Parser* p, double min_prec);
static Node* parse_unary(Parser* p);
static Node* parse_postfix(Parser* p);
static Node* parse_primary(Parser* p);
static Node* parse_type(Parser* p);
static Node* parse_type_primary(Parser* p);
static NodeVec parse_block(Parser* p);
static Node* parse_func(Parser* p, StrVec* attrs, StrVec* mods, int required);
static Node* parse_init(Parser* p, StrVec* attrs, StrVec* mods, int required);
static Node* parse_case_pattern(Parser* p);
static Node* parse_call_args(Parser* p, Node* callee);
static Node* parse_subscript(Parser* p);
static Node* parse_closure(Parser* p);
static Node* parse_collection_literal(Parser* p);
static Node* parse_tuple_or_paren(Parser* p);
static Node* parse_var_decl(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_struct(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_class(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_enum(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_protocol(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_extension(Parser* p, StrVec* attrs, StrVec* mods);
static NodeVec parse_type_members(Parser* p, const char* kind);
static void parse_enum_members(Parser* p, NodeVec* cases, NodeVec* members);
static NodeVec parse_enum_cases(Parser* p, StrVec* attrs, StrVec* mods);
static NodeVec parse_params(Parser* p, int allow_defaults);
static NodeVec parse_enum_assoc_params(Parser* p);
static NodeVec parse_inheritance_list(Parser* p);
static TupleVec parse_generic_params_opt(Parser* p);
static void parse_where_constraints(Parser* p, TupleVec* generics);
static NodeVec parse_statements_until(Parser* p, const char* close);
static NodeVec parse_conditions(Parser* p);
static NodeVec parse_case_patterns(Parser* p);
static NodeVec parse_case_body(Parser* p);
static Node* parse_local_var(Parser* p);
static Node* parse_if(Parser* p);
static Node* parse_guard(Parser* p);
static Node* parse_while(Parser* p);
static Node* parse_repeat(Parser* p);
static Node* parse_for(Parser* p);
static Node* parse_switch(Parser* p);
static Node* parse_return(Parser* p);
static Node* parse_do(Parser* p);
static Node* parse_catch(Parser* p);
static NodeVec parse_accessors(Parser* p);
static Node* parse_operator_decl(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_precedencegroup(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_import(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_typealias(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_deinit(Parser* p, StrVec* attrs, StrVec* mods);
static Node* parse_subscript_decl(Parser* p, StrVec* attrs, StrVec* mods,
                                  int required);
static void parse_attrs_mods(Parser* p, StrVec* attrs, StrVec* mods);
static Str parse_member_name(Parser* p);
static int starts_accessor_block(Parser* p);
static int try_parse_type_args_then_member(Parser* p, NodeVec* out);
static int try_parse_explicit_generic_call(Parser* p, NodeVec* out);
static int try_parse_collection_type_constructor(Parser* p, Node** out);
static int try_closure_signature(Parser* p, ClosureSig* sig);
static int starts_decl(Parser* p);
static void scan_operator_declarations(Parser* p);

/* ------------------------------------------------------------------------- */
/* Operator pre-pass (reference `_scan_operator_declarations`)                */
/* ------------------------------------------------------------------------- */

static void scan_operator_declarations(Parser* p) {
    TokenVec* toks = &p->toks;
    size_t n = toks->len;
    StrMap* group_defs = map_new();
    size_t i = 0;
    while (i + 1 < n) {
        Token tok = toks->data[i];
        Str val = tok.value;
        if (str_eq(tok.kind, TK_KEYWORD) && str_eq_cstr(val, "precedencegroup")) {
            size_t j = i + 1;
            if (j < n && str_eq(toks->data[j].kind, TK_IDENT)) {
                Str name = toks->data[j].value;
                j++;
                if (j < n && token_is_punct(toks->data[j], "{")) {
                    GroupDef* def;
                    j++;
                    def = aalloc(sizeof *def);
                    def->assoc = STR_LIT("none");
                    vec_init(&def->higher);
                    vec_init(&def->lower);
                    while (j < n && !token_is_punct(toks->data[j], "}")) {
                        Token key = toks->data[j];
                        if (str_eq(key.kind, TK_IDENT)) {
                            j++;
                            if (j < n && token_is_punct(toks->data[j], ":")) j++;
                            if (str_eq_cstr(key.value, "associativity") && j < n) {
                                def->assoc = toks->data[j].value;
                                j++;
                            } else if ((str_eq_cstr(key.value, "higherThan") ||
                                        str_eq_cstr(key.value, "lowerThan")) &&
                                       j < n) {
                                Str target = toks->data[j].value;
                                j++;
                                if (str_eq_cstr(key.value, "higherThan"))
                                    vec_push(&def->higher, target);
                                else
                                    vec_push(&def->lower, target);
                            }
                            /* other properties (assignment, ...) ignored */
                        } else {
                            j++;
                        }
                    }
                    map_put(group_defs, name, def);
                    i = j + 1;
                    continue;
                }
            }
        }
        if ((str_eq_cstr(val, "prefix") || str_eq_cstr(val, "postfix") ||
             str_eq_cstr(val, "infix")) &&
            i + 1 < n) {
            Token nxt = toks->data[i + 1];
            if (str_eq(nxt.kind, TK_KEYWORD) &&
                str_eq_cstr(nxt.value, "operator")) {
                size_t j = i + 2;
                if (j < n && str_eq(toks->data[j].kind, TK_OP)) {
                    Str symbol = toks->data[j].value;
                    Str group = str_make("", 0);
                    int has_group = 0;
                    StrMap* fix;
                    j++;
                    if (j < n && token_is_punct(toks->data[j], ":")) {
                        j++;
                        if (j < n && (str_eq(toks->data[j].kind, TK_IDENT) ||
                                      str_eq(toks->data[j].kind, TK_KEYWORD))) {
                            group = toks->data[j].value;
                            has_group = 1;
                            j++;
                        }
                    }
                    fix = map_get(p->operator_fixities, symbol);
                    if (!fix) {
                        fix = map_new();
                        map_put(p->operator_fixities, symbol, fix);
                    }
                    set_add(fix, val);
                    if (has_group) map_put_str(p->op_groups, symbol, group);
                    i = j;
                    continue;
                }
            }
        }
        i++;
    }
    /* Resolve custom precedence groups from higherThan/lowerThan relations. */
    {
        StrMap* values = map_new();
        StrMap* pending = map_new();
        size_t remaining;
        size_t k;
        int iter;
        for (k = 0; k < sizeof(STANDARD_PRECEDENCE_GROUPS) /
                            sizeof(STANDARD_PRECEDENCE_GROUPS[0]);
             k++) {
            map_put_num(values, str_intern_cstr(
                                     STANDARD_PRECEDENCE_GROUPS[k].name),
                        STANDARD_PRECEDENCE_GROUPS[k].prec);
        }
        for (k = 0; k < map_len(group_defs); k++) {
            map_put(pending, map_key_at(group_defs, k),
                    map_value_at(group_defs, k));
        }
        remaining = map_len(pending);
        for (iter = 0; iter < 50; iter++) {
            int progress = 0;
            Str* keys;
            size_t nk;
            size_t ki;
            map_key_vec(pending, &keys, &nk);
            for (ki = 0; ki < nk; ki++) {
                Str name = keys[ki];
                GroupDef* def = map_get(pending, name);
                double value;
                int has_highs = 0;
                int has_lows = 0;
                double hi = 0.0;
                double lo = 0.0;
                size_t e;
                if (!def) continue;
                for (e = 0; e < def->higher.len; e++) {
                    double* v = map_get_num(values, def->higher.data[e]);
                    if (!v) continue;
                    if (!has_highs || *v > hi) hi = *v;
                    has_highs = 1;
                }
                for (e = 0; e < def->lower.len; e++) {
                    double* v = map_get_num(values, def->lower.data[e]);
                    if (!v) continue;
                    if (!has_lows || *v < lo) lo = *v;
                    has_lows = 1;
                }
                if (!has_highs && !has_lows) continue;
                value = has_highs ? hi + 0.1 : lo - 0.1;
                if (has_lows) {
                    double cand = lo - 0.1;
                    if (cand < value) value = cand;
                }
                map_put_num(values, name, value);
                /* pending.pop(name) */
                map_put(pending, name, NULL);
                remaining--;
                progress = 1;
            }
            if (remaining == 0 || !progress) break;
        }
        /* `for name in pending: values[name] = values["DefaultPrecedence"]` */
        {
            Str* keys;
            size_t nk;
            size_t ki;
            double* dflt = map_get_num(values, STR_LIT("DefaultPrecedence"));
            map_key_vec(pending, &keys, &nk);
            for (ki = 0; ki < nk; ki++) {
                if (map_get(pending, keys[ki]) != NULL) {
                    map_put_num(values, keys[ki], *dflt);
                }
            }
        }
        p->group_precedence = values;
        {
            StrMap* assoc = map_new();
            for (k = 0; k < map_len(group_defs); k++) {
                GroupDef* def = map_value_at(group_defs, k);
                map_put_str(assoc, map_key_at(group_defs, k), def->assoc);
            }
            p->group_assoc = assoc;
        }
        for (k = 0; k < map_len(p->operator_fixities); k++) {
            Str symbol = map_key_at(p->operator_fixities, k);
            StrMap* fixities = map_value_at(p->operator_fixities, k);
            if (map_has(fixities, STR_LIT("infix"))) {
                Str* grp = map_get(p->op_groups, symbol);
                Str group = grp ? *grp : str_make(NULL, 0);
                int has_group = grp != NULL;
                Str assoc;
                if (has_group && map_get_num(values, group)) {
                    map_put_num(p->prec, symbol, *map_get_num(values, group));
                } else if (!map_get_num(p->prec, symbol)) {
                    map_put_num(p->prec, symbol,
                                *map_get_num(values,
                                             STR_LIT("DefaultPrecedence")));
                }
                if (has_group)
                    assoc = map_get_str(p->group_assoc, group,
                                        STR_LIT("none"));
                else
                    assoc = map_has(p->right_assoc, symbol)
                                ? STR_LIT("right")
                                : STR_LIT("left");
                if (str_eq_cstr(assoc, "right"))
                    set_add(p->right_assoc, symbol);
            }
            if (map_has(fixities, STR_LIT("prefix")))
                set_add(p->prefix_ops, symbol);
            if (map_has(fixities, STR_LIT("postfix")))
                set_add(p->postfix_ops, symbol);
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Entry                                                                     */
/* ------------------------------------------------------------------------- */

static Parser* parser_new(Str src, const char* filename, ErrCtx* err) {
    Parser* p;
    size_t i;
    p = aalloc(sizeof *p);
    memset(p, 0, sizeof *p);
    p->src = src;
    p->filename = filename;
    p->err = err;
    p->toks = tokenize(src, filename, err);
    p->pos = 0;
    p->no_trailing = 0;
    p->prefix_ops = map_new();
    p->postfix_ops = map_new();
    p->operator_fixities = map_new();
    p->op_groups = map_new();
    p->group_assoc = map_new();
    p->group_precedence = map_new();
    p->prec = map_new();
    p->right_assoc = map_new();
    for (i = 0; i < sizeof(PREC_TABLE) / sizeof(PREC_TABLE[0]); i++)
        map_put_num(p->prec, str_intern_cstr(PREC_TABLE[i].op),
                    PREC_TABLE[i].prec);
    for (i = 0; i < sizeof(RIGHT_ASSOC) / sizeof(RIGHT_ASSOC[0]) - 1; i++)
        set_add(p->right_assoc, str_intern_cstr(RIGHT_ASSOC[i]));
    scan_operator_declarations(p);
    return p;
}

/* ------------------------------------------------------------------------- */
/* Module                                                                    */
/* ------------------------------------------------------------------------- */

static Node* parse_module(Parser* p) {
    NodeVec decls;
    NodeVec stmts;
    NodeVec top_items;
    Node* mod;
    vec_init(&decls);
    vec_init(&stmts);
    vec_init(&top_items);
    while (!at_kind(p, TK_EOF)) {
        StrVec attrs;
        StrVec mods;
        int top_let_tuple;
        int top_let_discard;
        while (consume_punct(p, ";")) {
        }
        if (at_kind(p, TK_EOF)) break;
        if (at_punct(p, "}")) p_error(p, "unexpected '}'");
        vec_init(&attrs);
        vec_init(&mods);
        parse_attrs_mods(p, &attrs, &mods);
        top_let_tuple = (at_kw(p, "let") || at_kw(p, "var")) &&
                        str_eq(peek(p, 1).kind, TK_PUNCT) &&
                        str_eq_cstr(peek(p, 1).value, "(");
        top_let_discard = (at_kw(p, "let") || at_kw(p, "var")) &&
                          str_eq(peek(p, 1).kind, TK_IDENT) &&
                          str_eq_cstr(peek(p, 1).value, "_");
        if (starts_decl(p) && !top_let_tuple && !top_let_discard) {
            Node* decl = parse_decl(p, &attrs, &mods);
            vec_push(&decls, decl);
            vec_push(&top_items, decl);
        } else {
            Node* stmt;
            if (attrs.len || mods.len)
                p_error(p,
                        "attributes/modifiers are only allowed on declarations");
            stmt = parse_statement(p);
            vec_push(&stmts, stmt);
            vec_push(&top_items, stmt);
        }
    }
    mod = node_new(NK_MODULE, 1, 1);
    node_set_nodes(mod, "decls", decls);
    node_set_nodes(mod, "statements", stmts);
    node_set_nodes(mod, "top_items", top_items);
    node_set_str(mod, "filename", str_cstr(p->filename));
    return mod;
}

static int starts_decl(Parser* p) {
    Token tok = peek(p, 0);
    static const char* const DECL_KEYWORDS[] = {
        "import",   "func",  "struct", "class",    "enum",      "protocol",
        "extension", "typealias", "var", "let",     "init",      "deinit",
        "subscript", "operator", "precedencegroup", NULL};
    if (str_eq(tok.kind, TK_KEYWORD) && str_in_list(tok.value, DECL_KEYWORDS))
        return 1;
    return 0;
}

/* -------------------------------------------------- attributes/modifiers --- */

static void parse_attrs_mods(Parser* p, StrVec* attrs, StrVec* mods) {
    for (;;) {
        if (at_punct(p, "@")) {
            Str name;
            advance(p);
            name = expect_ident(p, "attribute name");
            while (at_punct(p, ".")) {
                Str part;
                advance(p);
                part = expect_ident(p, "attribute name");
                name = str_concat3(name, ".", part);
            }
            if (at_punct(p, "(")) skip_balanced(p, "(", ")");
            vec_push(attrs, name);
            continue;
        }
        {
            Token tok = peek(p, 0);
            Str val = tok.value;
            if (str_in_list(val, MODIFIER_WORDS) &&
                (str_eq(tok.kind, TK_IDENT) || str_eq(tok.kind, TK_KEYWORD))) {
                if (str_eq_cstr(val, "class")) {
                    Token nxt = peek(p, 1);
                    if (!(str_eq(nxt.kind, TK_KEYWORD) &&
                          (str_eq_cstr(nxt.value, "func") ||
                           str_eq_cstr(nxt.value, "var") ||
                           str_eq_cstr(nxt.value, "let") ||
                           str_eq_cstr(nxt.value, "subscript") ||
                           str_eq_cstr(nxt.value, "init"))))
                        break;
                }
                /* `optional` is only a modifier inside a protocol;
                 * `_in_protocol()` is always False in the oracle. */
                if (str_eq_cstr(val, "optional")) break;
                advance(p);
                vec_push(mods, val);
                continue;
            }
        }
        break;
    }
}

/* ---------------------------------------------------------- declarations --- */

static Node* parse_decl(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = peek(p, 0);
    if (str_eq(tok.kind, TK_KEYWORD)) {
        if (str_eq_cstr(tok.value, "import")) return parse_import(p, attrs, mods);
        if (str_eq_cstr(tok.value, "func"))
            return parse_func(p, attrs, mods, 1);
        if (str_eq_cstr(tok.value, "struct"))
            return parse_struct(p, attrs, mods);
        if (str_eq_cstr(tok.value, "class")) return parse_class(p, attrs, mods);
        if (str_eq_cstr(tok.value, "enum")) return parse_enum(p, attrs, mods);
        if (str_eq_cstr(tok.value, "protocol"))
            return parse_protocol(p, attrs, mods);
        if (str_eq_cstr(tok.value, "extension"))
            return parse_extension(p, attrs, mods);
        if (str_eq_cstr(tok.value, "typealias"))
            return parse_typealias(p, attrs, mods);
        if (str_eq_cstr(tok.value, "init"))
            return parse_init(p, attrs, mods, 1);
        if (str_eq_cstr(tok.value, "deinit"))
            return parse_deinit(p, attrs, mods);
        if (str_eq_cstr(tok.value, "var") || str_eq_cstr(tok.value, "let"))
            return parse_var_decl(p, attrs, mods);
        if (str_eq_cstr(tok.value, "subscript"))
            p_error(p, "subscript declarations are only allowed inside a type");
        if (str_eq_cstr(tok.value, "operator"))
            return parse_operator_decl(p, attrs, mods);
        if (str_eq_cstr(tok.value, "precedencegroup"))
            return parse_precedencegroup(p, attrs, mods);
    }
    p_error(p, "expected a declaration");
}

static Str fixity_from_mods(StrVec* mods) {
    size_t i;
    for (i = 0; i < mods->len; i++) {
        if (str_eq_cstr(mods->data[i], "prefix")) return STR_LIT("prefix");
    }
    for (i = 0; i < mods->len; i++) {
        if (str_eq_cstr(mods->data[i], "postfix")) return STR_LIT("postfix");
    }
    return STR_LIT("infix");
}

static Node* parse_operator_decl(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "operator");
    Str symbol;
    Str group = str_make(NULL, 0);
    int has_group = 0;
    Node* n;
    if (!str_eq(peek(p, 0).kind, TK_OP)) p_error(p, "expected an operator symbol");
    symbol = advance(p).value;
    if (consume_punct(p, ":")) {
        group = expect_ident(p, "precedence group name");
        has_group = 1;
    }
    n = node_new(NK_OPERATOR_DECL, tok.line, tok.col);
    node_set_str(n, "fixity", fixity_from_mods(mods));
    node_set_str(n, "symbol", symbol);
    if (has_group)
        node_set_opt_str(n, "precedence_group", group);
    else
        node_set_null_str(n, "precedence_group");
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_precedencegroup(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "precedencegroup");
    Str name = expect_ident(p, "precedence group name");
    Str associativity = STR_LIT("none");
    StrVec higher;
    StrVec lower;
    int assignment = 0;
    Node* n;
    expect_punct(p, "{");
    vec_init(&higher);
    vec_init(&lower);
    while (!at_punct(p, "}")) {
        Str key = peek(p, 0).value; /* the property name */
        expect_ident(p, "precedence group property");
        expect_punct(p, ":");
        if (str_eq_cstr(key, "associativity")) {
            Token value_tok = peek(p, 0);
            Str v = expect_ident(p, "associativity");
            if (!(str_eq_cstr(v, "left") || str_eq_cstr(v, "right") ||
                  str_eq_cstr(v, "none")))
                err_raise(p->err, value_tok.line, value_tok.col,
                          "associativity must be left, right or none");
            associativity = v;
        } else if (str_eq_cstr(key, "higherThan") ||
                   str_eq_cstr(key, "lowerThan")) {
            for (;;) {
                Str target = expect_ident(p, "precedence group name");
                if (str_eq_cstr(key, "higherThan"))
                    vec_push(&higher, target);
                else
                    vec_push(&lower, target);
                if (!consume_punct(p, ",")) break;
            }
        } else if (str_eq_cstr(key, "assignment")) {
            Str v = expect_ident(p, "boolean");
            assignment = str_eq_cstr(v, "true");
        } else {
            p_errorf(p, "unknown precedence group property '%s'",
                     scstr(key));
        }
        while (consume_punct(p, ";")) {
        }
    }
    expect_punct(p, "}");
    n = node_new(NK_PRECEDENCE_GROUP_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_str(n, "associativity", associativity);
    node_set_strs(n, "higher_than", higher);
    node_set_strs(n, "lower_than", lower);
    node_set_bool(n, "assignment", assignment);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_import(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "import");
    Str path;
    Node* n;
    if (at_kw(p, "typealias") || at_kw(p, "struct") || at_kw(p, "class")) {
        advance(p);
    } else if (at_kw(p, "enum") || at_kw(p, "protocol") || at_kw(p, "func")) {
        advance(p);
    } else if (at_kw(p, "let") || at_kw(p, "var")) {
        advance(p);
    }
    path = expect_ident(p, "module name");
    while (consume_punct(p, ".")) {
        Str part = expect_ident(p, "module name");
        path = str_concat3(path, ".", part);
    }
    n = node_new(NK_IMPORT_DECL, tok.line, tok.col);
    node_set_str(n, "path", path);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_typealias(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "typealias");
    Str name = expect_ident(p, "type alias name");
    TupleVec generics = parse_generic_params_opt(p);
    Node* ty;
    Node* n;
    expect_op(p, "=");
    ty = parse_type(p);
    n = node_new(NK_TYPE_ALIAS_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_tuples(n, "generic_params", generics);
    node_set_node(n, "ty", ty);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_func(Parser* p, StrVec* attrs, StrVec* mods, int required) {
    Token tok = expect_kw(p, "func");
    Token nt = peek(p, 0);
    int is_operator = 0;
    Str fixity = str_make(NULL, 0);
    int has_fixity = 0;
    Str name;
    TupleVec generics;
    NodeVec params;
    Node* ret = NULL;
    NodeVec body;
    Node* n;
    if (str_eq(nt.kind, TK_OP)) {
        name = advance(p).value;
        is_operator = 1;
        fixity = fixity_from_mods(mods);
        has_fixity = 1;
        if (!map_has(p->operator_fixities, name)) {
            StrMap* fix = map_new();
            set_add(fix, fixity);
            map_put(p->operator_fixities, name, fix);
            if (str_eq_cstr(fixity, "infix") && !map_get_num(p->prec, name)) {
                map_put_num(p->prec, name,
                            *map_get_num(p->group_precedence,
                                         STR_LIT("DefaultPrecedence")));
            }
        }
    } else {
        name = expect_ident(p, "function name");
    }
    generics = parse_generic_params_opt(p);
    params = parse_params(p, 1);
    for (;;) {
        if (at_kw(p, "async"))
            p_error(p, "async functions are not supported by Swim yet");
        if (at_kw(p, "throws") || at_kw(p, "rethrows"))
            advance(p);
        else
            break;
    }
    if (consume_op(p, "->")) ret = parse_type(p);
    for (;;) {
        if (at_kw(p, "async"))
            p_error(p, "async functions are not supported by Swim yet");
        if (at_kw(p, "throws") || at_kw(p, "rethrows"))
            advance(p);
        else if (at_kw(p, "where"))
            parse_where_constraints(p, &generics);
        else
            break;
    }
    vec_init(&body);
    if (at_punct(p, "{"))
        body = parse_block(p);
    else if (required)
        p_error(p, "expected function body");
    n = node_new(NK_FUNC_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_tuples(n, "generic_params", generics);
    node_set_nodes(n, "params", params);
    node_set_node(n, "ret", ret);
    node_set_nodes(n, "body", body);
    node_set_node(n, "owner", NULL);
    node_set_bool(n, "is_operator", is_operator);
    if (has_fixity)
        node_set_opt_str(n, "fixity", fixity);
    else
        node_set_null_str(n, "fixity");
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_init(Parser* p, StrVec* attrs, StrVec* mods, int required) {
    Token tok = expect_kw(p, "init");
    int failable = 0;
    Str failable_mode = str_make(NULL, 0);
    int has_mode = 0;
    NodeVec params;
    NodeVec body;
    Node* n;
    if (at_op(p, "?") || at_op(p, "!")) {
        failable_mode = advance(p).value;
        failable = 1;
        has_mode = 1;
    }
    params = parse_params(p, 1);
    while (at_kw(p, "throws") || at_kw(p, "rethrows")) advance(p);
    if (at_kw(p, "async"))
        p_error(p, "async initializers are not supported by Swim yet");
    vec_init(&body);
    if (at_punct(p, "{"))
        body = parse_block(p);
    else if (required)
        p_error(p, "expected initializer body");
    n = node_new(NK_INIT_DECL, tok.line, tok.col);
    node_set_nodes(n, "params", params);
    node_set_nodes(n, "body", body);
    node_set_bool(n, "failable", failable);
    if (has_mode)
        node_set_opt_str(n, "failable_mode", failable_mode);
    else
        node_set_null_str(n, "failable_mode");
    node_set_node(n, "owner", NULL);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_deinit(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "deinit");
    NodeVec body;
    Node* n;
    vec_init(&body);
    if (at_punct(p, "{")) body = parse_block(p);
    n = node_new(NK_DEINIT_DECL, tok.line, tok.col);
    node_set_nodes(n, "body", body);
    node_set_node(n, "owner", NULL);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_subscript_decl(Parser* p, StrVec* attrs, StrVec* mods,
                                  int required) {
    Token tok = expect_kw(p, "subscript");
    NodeVec params = parse_params(p, 1);
    Node* ret;
    NodeVec accessors;
    Node* n;
    expect_op(p, "->");
    ret = parse_type(p);
    vec_init(&accessors);
    if (at_punct(p, "{"))
        accessors = parse_accessors(p);
    else if (required)
        p_error(p, "expected subscript accessors");
    n = node_new(NK_SUBSCRIPT_DECL, tok.line, tok.col);
    node_set_nodes(n, "params", params);
    node_set_node(n, "ret", ret);
    node_set_nodes(n, "accessors", accessors);
    node_set_node(n, "owner", NULL);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_var_decl(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = peek(p, 0);
    int is_let = at_kw(p, "let");
    Str name;
    Node* ty = NULL;
    Node* init = NULL;
    NodeVec accessors;
    NodeVec observers;
    Node* n;
    advance(p);
    name = expect_ident(p, "variable name");
    if (consume_punct(p, ":")) ty = parse_type(p);
    if (consume_op(p, "=")) init = parse_expression(p);
    vec_init(&accessors);
    vec_init(&observers);
    if (at_punct(p, "{")) accessors = parse_accessors(p);
    n = node_new(NK_VAR_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_bool(n, "is_let", is_let);
    node_set_node(n, "ty", ty);
    node_set_node(n, "init", init);
    node_set_nodes(n, "accessors", accessors);
    node_set_nodes(n, "property_observers", observers);
    node_set_node(n, "owner", NULL);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static NodeVec parse_accessors(Parser* p) {
    NodeVec accessors;
    vec_init(&accessors);
    expect_punct(p, "{");
    while (!at_punct(p, "}")) {
        Token tok;
        while (consume_punct(p, ";")) {
        }
        if (at_punct(p, "}")) break;
        tok = peek(p, 0);
        if (str_eq(tok.kind, TK_IDENT) &&
            (str_eq_cstr(tok.value, "get") || str_eq_cstr(tok.value, "set") ||
             str_eq_cstr(tok.value, "willSet") ||
             str_eq_cstr(tok.value, "didSet"))) {
            Str kind = advance(p).value;
            Str param = str_make(NULL, 0);
            int has_param = 0;
            NodeVec body;
            Node* acc;
            vec_init(&body);
            if (at_punct(p, "(")) {
                advance(p);
                if (at_kind(p, TK_IDENT) || at_kind(p, TK_KEYWORD)) {
                    param = advance(p).value;
                    has_param = 1;
                }
                while (!at_punct(p, ")")) {
                    if (at_kind(p, TK_EOF)) p_error(p, "expected ')'");
                    advance(p);
                }
                expect_punct(p, ")");
            }
            if (at_punct(p, "{")) body = parse_block(p);
            acc = node_new(NK_ACCESSOR_DECL, tok.line, tok.col);
            node_set_str(acc, "kind", kind);
            node_set_nodes(acc, "body", body);
            if (has_param)
                node_set_opt_str(acc, "param", param);
            else
                node_set_null_str(acc, "param");
            vec_push(&accessors, acc);
            continue;
        }
        /* Shorthand getter: ``var x: Int { expr }``. */
        {
            NodeVec body = parse_statements_until(p, "}");
            Node* acc = node_new(NK_ACCESSOR_DECL, tok.line, tok.col);
            node_set_str(acc, "kind", STR_LIT("get"));
            node_set_nodes(acc, "body", body);
            node_set_null_str(acc, "param");
            vec_push(&accessors, acc);
            break;
        }
    }
    expect_punct(p, "}");
    return accessors;
}

/* ------------------------------------------------------------ type decls --- */

static Node* parse_struct(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "struct");
    Str name = expect_ident(p, "struct name");
    TupleVec generics = parse_generic_params_opt(p);
    NodeVec inherits;
    NodeVec members;
    Node* n;
    vec_init(&inherits);
    if (consume_punct(p, ":")) inherits = parse_inheritance_list(p);
    if (at_kw(p, "where")) parse_where_constraints(p, &generics);
    members = parse_type_members(p, "struct");
    n = node_new(NK_STRUCT_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_tuples(n, "generic_params", generics);
    node_set_nodes(n, "conformances", inherits);
    node_set_nodes(n, "members", members);
    node_set_bool(n, "is_extension", 0);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_class(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "class");
    Str name = expect_ident(p, "class name");
    TupleVec generics = parse_generic_params_opt(p);
    Node* superclass = NULL;
    NodeVec conformances;
    NodeVec members;
    Node* n;
    vec_init(&conformances);
    if (consume_punct(p, ":")) {
        NodeVec inherits = parse_inheritance_list(p);
        if (inherits.len) {
            superclass = inherits.data[0];
            conformances.len = 0;
            if (inherits.len > 1) {
                size_t i;
                for (i = 1; i < inherits.len; i++)
                    vec_push(&conformances, inherits.data[i]);
            }
        }
    }
    if (at_kw(p, "where")) parse_where_constraints(p, &generics);
    members = parse_type_members(p, "class");
    n = node_new(NK_CLASS_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_tuples(n, "generic_params", generics);
    node_set_node(n, "superclass", superclass);
    node_set_nodes(n, "conformances", conformances);
    node_set_nodes(n, "members", members);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_enum(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "enum");
    Str name = expect_ident(p, "enum name");
    TupleVec generics = parse_generic_params_opt(p);
    Node* raw_type = NULL;
    NodeVec conformances;
    NodeVec cases;
    NodeVec members;
    Node* n;
    vec_init(&conformances);
    if (consume_punct(p, ":")) {
        NodeVec inherits = parse_inheritance_list(p);
        if (inherits.len && inherits.data[0]->kind == NK_NAMED_TYPE &&
            str_in_list(node_get_str(inherits.data[0], "name"), RAW_TYPES)) {
            size_t i;
            raw_type = inherits.data[0];
            for (i = 1; i < inherits.len; i++)
                vec_push(&conformances, inherits.data[i]);
        } else {
            size_t i;
            for (i = 0; i < inherits.len; i++)
                vec_push(&conformances, inherits.data[i]);
        }
    }
    if (at_kw(p, "where")) parse_where_constraints(p, &generics);
    vec_init(&cases);
    vec_init(&members);
    parse_enum_members(p, &cases, &members);
    n = node_new(NK_ENUM_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_tuples(n, "generic_params", generics);
    node_set_node(n, "raw_type", raw_type);
    node_set_nodes(n, "conformances", conformances);
    node_set_nodes(n, "cases", cases);
    node_set_nodes(n, "members", members);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_protocol(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "protocol");
    Str name = expect_ident(p, "protocol name");
    TupleVec generics = parse_generic_params_opt(p);
    NodeVec inherits;
    NodeVec members;
    Node* n;
    vec_init(&inherits);
    if (consume_punct(p, ":")) inherits = parse_inheritance_list(p);
    if (at_kw(p, "where")) parse_where_constraints(p, &generics);
    members = parse_type_members(p, "protocol");
    n = node_new(NK_PROTOCOL_DECL, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_nodes(n, "inherits", inherits);
    node_set_nodes(n, "members", members);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static Node* parse_extension(Parser* p, StrVec* attrs, StrVec* mods) {
    Token tok = expect_kw(p, "extension");
    Node* target = parse_type(p);
    NodeVec conformances;
    NodeVec members;
    Node* n;
    vec_init(&conformances);
    if (consume_punct(p, ":")) conformances = parse_inheritance_list(p);
    if (at_kw(p, "where")) {
        TupleVec none;
        vec_init(&none);
        parse_where_constraints(p, &none);
    }
    members = parse_type_members(p, "extension");
    n = node_new(NK_EXTENSION_DECL, tok.line, tok.col);
    node_set_node(n, "target", target);
    node_set_nodes(n, "conformances", conformances);
    node_set_nodes(n, "members", members);
    node_set_strs(n, "attributes", *attrs);
    node_set_strs(n, "modifiers", *mods);
    return n;
}

static NodeVec parse_inheritance_list(Parser* p) {
    NodeVec items;
    vec_init(&items);
    for (;;) {
        vec_push(&items, parse_type(p));
        if (consume_punct(p, ",")) continue;
        break;
    }
    return items;
}

static TupleVec parse_generic_params_opt(Parser* p) {
    TupleVec params;
    vec_init(&params);
    if (!at_op(p, "<")) return params;
    advance(p);
    for (;;) {
        Str name = expect_ident(p, "generic parameter");
        StrVec cons;
        vec_init(&cons);
        if (consume_punct(p, ":")) {
            vec_push(&cons, expect_ident(p, "protocol name"));
            while (consume_op(p, "&"))
                vec_push(&cons, expect_ident(p, "protocol name"));
        }
        vec_push(&params, tuple_s_strs(name, cons));
        if (consume_punct(p, ",")) continue;
        break;
    }
    consume_generic_close(p);
    return params;
}

static void parse_where_constraints(Parser* p, TupleVec* generics) {
    expect_kw(p, "where");
    for (;;) {
        if (at_kind(p, TK_IDENT)) {
            Str name = advance(p).value;
            if (consume_punct(p, ":")) {
                Node* ty = parse_type(p);
                if (ty->kind == NK_NAMED_TYPE) {
                    Str ty_name = node_get_str(ty, "name");
                    size_t i;
                    for (i = 0; i < generics->len; i++) {
                        Tuple* g = &generics->data[i];
                        if (str_eq(g->e[0].s, name)) {
                            StrVec* cons = &g->e[1].strs;
                            size_t j;
                            int found = 0;
                            for (j = 0; j < cons->len; j++) {
                                if (str_eq(cons->data[j], ty_name)) found = 1;
                            }
                            if (!found) vec_push(cons, ty_name);
                        }
                    }
                }
            } else if (consume_op(p, "==")) {
                parse_type(p);
            } else {
                p_error(p, "invalid where clause");
            }
        } else {
            p_error(p, "invalid where clause");
        }
        if (consume_punct(p, ",")) continue;
        break;
    }
}

/* ---------------------------------------------------------------- members --- */

static NodeVec parse_type_members(Parser* p, const char* kind) {
    NodeVec members;
    int is_enum = strcmp(kind, "enum") == 0;
    int is_protocol = strcmp(kind, "protocol") == 0;
    vec_init(&members);
    expect_punct(p, "{");
    while (!at_punct(p, "}")) {
        StrVec attrs;
        StrVec mods;
        while (consume_punct(p, ";")) {
        }
        if (at_punct(p, "}")) break;
        vec_init(&attrs);
        vec_init(&mods);
        parse_attrs_mods(p, &attrs, &mods);
        if (is_enum && at_kw(p, "case")) {
            NodeVec cases = parse_enum_cases(p, &attrs, &mods);
            size_t i;
            for (i = 0; i < cases.len; i++) vec_push(&members, cases.data[i]);
            continue;
        }
        if (is_enum && at_kind(p, TK_IDENT) &&
            str_eq_cstr(peek(p, 0).value, "indirect")) {
            advance(p);
            if (at_kw(p, "case")) {
                NodeVec cases = parse_enum_cases(p, &attrs, &mods);
                size_t i;
                for (i = 0; i < cases.len; i++)
                    vec_push(&members, cases.data[i]);
                continue;
            }
        }
        if (at_kw(p, "func")) {
            vec_push(&members, parse_func(p, &attrs, &mods, !is_protocol));
        } else if (at_kw(p, "init")) {
            vec_push(&members, parse_init(p, &attrs, &mods, !is_protocol));
        } else if (at_kw(p, "deinit")) {
            vec_push(&members, parse_deinit(p, &attrs, &mods));
        } else if (at_kw(p, "var") || at_kw(p, "let")) {
            vec_push(&members, parse_var_decl(p, &attrs, &mods));
        } else if (at_kw(p, "typealias")) {
            vec_push(&members, parse_typealias(p, &attrs, &mods));
        } else if (at_kw(p, "subscript")) {
            vec_push(&members,
                     parse_subscript_decl(p, &attrs, &mods, !is_protocol));
        } else if (at_kw(p, "struct")) {
            vec_push(&members, parse_struct(p, &attrs, &mods));
        } else if (at_kw(p, "class")) {
            vec_push(&members, parse_class(p, &attrs, &mods));
        } else if (at_kw(p, "enum")) {
            vec_push(&members, parse_enum(p, &attrs, &mods));
        } else if (at_kw(p, "protocol")) {
            vec_push(&members, parse_protocol(p, &attrs, &mods));
        } else {
            p_error(p, "expected a member declaration");
        }
    }
    expect_punct(p, "}");
    return members;
}

static void parse_enum_members(Parser* p, NodeVec* cases, NodeVec* members) {
    expect_punct(p, "{");
    while (!at_punct(p, "}")) {
        StrVec attrs;
        StrVec mods;
        while (consume_punct(p, ";")) {
        }
        if (at_punct(p, "}")) break;
        vec_init(&attrs);
        vec_init(&mods);
        parse_attrs_mods(p, &attrs, &mods);
        if (at_kw(p, "case")) {
            NodeVec cs = parse_enum_cases(p, &attrs, &mods);
            size_t i;
            for (i = 0; i < cs.len; i++) vec_push(cases, cs.data[i]);
            continue;
        }
        if (at_kind(p, TK_IDENT) && str_eq_cstr(peek(p, 0).value, "indirect")) {
            advance(p);
            if (at_kw(p, "case")) {
                NodeVec cs = parse_enum_cases(p, &attrs, &mods);
                size_t i;
                for (i = 0; i < cs.len; i++) vec_push(cases, cs.data[i]);
                continue;
            }
        }
        if (at_kw(p, "func")) {
            vec_push(members, parse_func(p, &attrs, &mods, 1));
        } else if (at_kw(p, "init")) {
            vec_push(members, parse_init(p, &attrs, &mods, 1));
        } else if (at_kw(p, "var") || at_kw(p, "let")) {
            vec_push(members, parse_var_decl(p, &attrs, &mods));
        } else if (at_kw(p, "subscript")) {
            vec_push(members, parse_subscript_decl(p, &attrs, &mods, 1));
        } else if (at_kw(p, "deinit")) {
            vec_push(members, parse_deinit(p, &attrs, &mods));
        } else if (at_kw(p, "struct")) {
            vec_push(members, parse_struct(p, &attrs, &mods));
        } else if (at_kw(p, "class")) {
            vec_push(members, parse_class(p, &attrs, &mods));
        } else if (at_kw(p, "enum")) {
            vec_push(members, parse_enum(p, &attrs, &mods));
        } else if (at_kw(p, "protocol")) {
            vec_push(members, parse_protocol(p, &attrs, &mods));
        } else {
            p_error(p, "expected enum member");
        }
    }
    expect_punct(p, "}");
}

static NodeVec parse_enum_cases(Parser* p, StrVec* attrs, StrVec* mods) {
    NodeVec cases;
    expect_kw(p, "case");
    vec_init(&cases);
    for (;;) {
        Token tok = peek(p, 0);
        Str name = expect_ident(p, "enum case name");
        NodeVec assoc;
        Node* raw = NULL;
        Node* n;
        vec_init(&assoc);
        if (at_punct(p, "(")) assoc = parse_enum_assoc_params(p);
        if (consume_op(p, "=")) raw = parse_expression(p);
        n = node_new(NK_ENUM_CASE, tok.line, tok.col);
        node_set_str(n, "name", name);
        node_set_nodes(n, "assoc_params", assoc);
        node_set_node(n, "raw_value", raw);
        node_set_strs(n, "attributes", *attrs);
        node_set_strs(n, "modifiers", *mods);
        vec_push(&cases, n);
        if (consume_punct(p, ",")) continue;
        break;
    }
    return cases;
}

/* ------------------------------------------------------------- parameters --- */

static NodeVec parse_enum_assoc_params(Parser* p) {
    NodeVec params;
    int index = 0;
    vec_init(&params);
    expect_punct(p, "(");
    if (at_punct(p, ")")) {
        advance(p);
        return params;
    }
    for (;;) {
        Str label = str_make(NULL, 0);
        int has_label = 0;
        Node* ty;
        Str name;
        Token after;
        Node* prm;
        if (at_kind(p, TK_IDENT) && str_eq(peek(p, 1).kind, TK_PUNCT) &&
            str_eq_cstr(peek(p, 1).value, ":")) {
            label = advance(p).value;
            has_label = 1;
            advance(p);
        }
        ty = parse_type(p);
        if (has_label) {
            name = label;
        } else {
            char buf[32];
            snprintf(buf, sizeof buf, "arg%d", index);
            name = str_intern_cstr(buf);
        }
        after = peek(p, 0);
        prm = node_new(NK_PARAM, after.line, after.col);
        if (has_label)
            node_set_opt_str(prm, "label", label);
        else
            node_set_null_str(prm, "label");
        node_set_str(prm, "name", name);
        node_set_node(prm, "ty", ty);
        node_set_node(prm, "default", NULL);
        node_set_bool(prm, "is_inout", 0);
        node_set_bool(prm, "is_variadic", 0);
        vec_push(&params, prm);
        index++;
        if (consume_punct(p, ",")) continue;
        break;
    }
    expect_punct(p, ")");
    return params;
}

static NodeVec parse_params(Parser* p, int allow_defaults) {
    NodeVec params;
    vec_init(&params);
    expect_punct(p, "(");
    if (at_punct(p, ")")) {
        advance(p);
        return params;
    }
    for (;;) {
        Str label = str_make(NULL, 0);
        int has_label = 0;
        Str name = STR_LIT("");
        if (at_ident_value(p, "_")) {
            advance(p);
            name = expect_ident(p, "parameter name");
        } else {
            Str first = expect_ident(p, "parameter name");
            if (at_kind(p, TK_IDENT) && !at_kw(p, "inout")) {
                Str second = expect_ident(p, "parameter name");
                label = first;
                has_label = 1;
                name = second;
            } else if (at_kind(p, TK_IDENT) && str_eq(peek(p, 1).kind, TK_PUNCT) &&
                       str_eq_cstr(peek(p, 1).value, ":")) {
                /* unreachable, mirrors the reference branch order */
                Str second = expect_ident(p, "parameter name");
                label = first;
                has_label = 1;
                name = second;
            } else {
                label = first;
                has_label = 1;
                name = first;
            }
        }
        expect_punct(p, ":");
        {
            Node* ty = parse_type(p);
            int is_variadic = consume_op(p, "...");
            Node* dflt = NULL;
            int is_inout = ty->kind == NK_INOUT_TYPE;
            Token after;
            Node* prm;
            if (allow_defaults && !is_variadic && consume_op(p, "="))
                dflt = parse_expression(p);
            if (is_variadic && is_inout)
                p_error(p, "a variadic parameter cannot be inout");
            after = peek(p, 0);
            prm = node_new(NK_PARAM, after.line, after.col);
            if (has_label)
                node_set_opt_str(prm, "label", label);
            else
                node_set_null_str(prm, "label");
            node_set_str(prm, "name", name);
            node_set_node(prm, "ty", ty);
            node_set_node(prm, "default", dflt);
            node_set_bool(prm, "is_inout", is_inout);
            node_set_bool(prm, "is_variadic", is_variadic);
            vec_push(&params, prm);
        }
        if (consume_punct(p, ",")) continue;
        break;
    }
    expect_punct(p, ")");
    return params;
}

/* ------------------------------------------------------------- statements --- */

static NodeVec parse_block(Parser* p) {
    NodeVec body;
    expect_punct(p, "{");
    body = parse_statements_until(p, "}");
    expect_punct(p, "}");
    return body;
}

static NodeVec parse_statements_until(Parser* p, const char* close) {
    NodeVec stmts;
    vec_init(&stmts);
    while (!at_punct(p, close)) {
        if (at_kind(p, TK_EOF)) p_errorf(p, "expected '%s'", close);
        while (consume_punct(p, ";")) {
        }
        if (at_punct(p, close)) break;
        vec_push(&stmts, parse_statement(p));
    }
    return stmts;
}

static Node* parse_statement(Parser* p) {
    Token tok = peek(p, 0);
    if (str_eq(tok.kind, TK_KEYWORD)) {
        Str v = tok.value;
        if (str_eq_cstr(v, "let") || str_eq_cstr(v, "var"))
            return parse_local_var(p);
        if (str_eq_cstr(v, "if")) return parse_if(p);
        if (str_eq_cstr(v, "guard")) return parse_guard(p);
        if (str_eq_cstr(v, "while")) return parse_while(p);
        if (str_eq_cstr(v, "repeat")) return parse_repeat(p);
        if (str_eq_cstr(v, "for")) return parse_for(p);
        if (str_eq_cstr(v, "switch")) return parse_switch(p);
        if (str_eq_cstr(v, "return")) return parse_return(p);
        if (str_eq_cstr(v, "break")) {
            Str label = str_make(NULL, 0);
            int has_label = 0;
            Node* n;
            advance(p);
            if (at_kind(p, TK_IDENT)) {
                label = advance(p).value;
                has_label = 1;
            }
            n = node_new(NK_BREAK_STMT, tok.line, tok.col);
            if (has_label)
                node_set_opt_str(n, "label", label);
            else
                node_set_null_str(n, "label");
            return n;
        }
        if (str_eq_cstr(v, "continue")) {
            Str label = str_make(NULL, 0);
            int has_label = 0;
            Node* n;
            advance(p);
            if (at_kind(p, TK_IDENT)) {
                label = advance(p).value;
                has_label = 1;
            }
            n = node_new(NK_CONTINUE_STMT, tok.line, tok.col);
            if (has_label)
                node_set_opt_str(n, "label", label);
            else
                node_set_null_str(n, "label");
            return n;
        }
        if (str_eq_cstr(v, "fallthrough")) {
            advance(p);
            return node_new(NK_FALLTHROUGH_STMT, tok.line, tok.col);
        }
        if (str_eq_cstr(v, "throw")) {
            Node* e;
            Node* n;
            advance(p);
            e = parse_expression(p);
            n = node_new(NK_THROW_STMT, tok.line, tok.col);
            node_set_node(n, "expr", e);
            return n;
        }
        if (str_eq_cstr(v, "defer")) {
            Node* n;
            advance(p);
            n = node_new(NK_DEFER_STMT, tok.line, tok.col);
            node_set_nodes(n, "body", parse_block(p));
            return n;
        }
        if (str_eq_cstr(v, "do")) return parse_do(p);
        if (str_eq_cstr(v, "func")) {
            StrVec attrs;
            StrVec mods;
            vec_init(&attrs);
            vec_init(&mods);
            return parse_func(p, &attrs, &mods, 1);
        }
        if (str_eq_cstr(v, "typealias")) {
            StrVec attrs;
            StrVec mods;
            vec_init(&attrs);
            vec_init(&mods);
            return parse_typealias(p, &attrs, &mods);
        }
        if (str_eq_cstr(v, "import")) {
            StrVec attrs;
            StrVec mods;
            vec_init(&attrs);
            vec_init(&mods);
            return parse_import(p, &attrs, &mods);
        }
    }
    /* labeled statements: ``label: for`` / ``label: while`` ... */
    if (str_eq(tok.kind, TK_IDENT) && str_eq(peek(p, 1).kind, TK_PUNCT) &&
        str_eq_cstr(peek(p, 1).value, ":") &&
        str_eq(peek(p, 2).kind, TK_KEYWORD) &&
        str_in_list(peek(p, 2).value, CONTROL_KEYWORDS)) {
        Str label;
        Node* inner;
        Node* n;
        advance(p);
        advance(p);
        label = tok.value;
        inner = parse_statement(p);
        n = node_new(NK_LABELED_STMT, tok.line, tok.col);
        node_set_str(n, "label", label);
        node_set_node(n, "stmt", inner);
        return n;
    }
    {
        Node* expr = parse_expression(p);
        Node* n = node_new(NK_EXPR_STMT, tok.line, tok.col);
        node_set_node(n, "expr", expr);
        return n;
    }
}

static Node* parse_local_var(Parser* p) {
    Token tok = peek(p, 0);
    int is_let = at_kw(p, "let");
    StrVec names;
    Str name = STR_LIT("");
    Node* ty = NULL;
    Node* init = NULL;
    Node* n;
    vec_init(&names);
    advance(p);
    if (at_punct(p, "(")) {
        advance(p);
        for (;;) {
            if (at_ident_value(p, "_")) {
                advance(p);
                vec_push(&names, STR_LIT("_"));
            } else {
                vec_push(&names, expect_ident(p, "variable name"));
            }
            if (consume_punct(p, ",")) continue;
            break;
        }
        expect_punct(p, ")");
    }
    if (names.len == 0) name = expect_ident(p, "variable name");
    if (consume_punct(p, ":")) ty = parse_type(p);
    if (consume_op(p, "=")) init = parse_expression(p);
    n = node_new(NK_VAR_STMT, tok.line, tok.col);
    node_set_str(n, "name", name);
    node_set_bool(n, "is_let", is_let);
    node_set_node(n, "ty", ty);
    node_set_node(n, "init", init);
    node_set_strs(n, "names", names);
    return n;
}

static NodeVec parse_conditions(Parser* p) {
    NodeVec items;
    vec_init(&items);
    p->no_trailing++;
    for (;;) {
        Token tok = peek(p, 0);
        if (at_kw(p, "let") || at_kw(p, "var")) {
            Str kind = advance(p).value;
            Token name_tok = peek(p, 0);
            Str name = expect_ident(p, "binding name");
            Node* expr;
            Node* item;
            if (consume_op(p, "=")) {
                expr = parse_expression(p);
            } else {
                expr = node_new(NK_IDENT, name_tok.line, name_tok.col);
                node_set_str(expr, "name", name);
            }
            item = node_new(NK_COND_BINDING, tok.line, tok.col);
            node_set_str(item, "kind", kind);
            node_set_str(item, "name", name);
            node_set_node(item, "expr", expr);
            vec_push(&items, item);
        } else if (at_kw(p, "case")) {
            Node* pat;
            Node* expr;
            Node* item;
            advance(p);
            pat = parse_case_pattern(p);
            expect_op(p, "=");
            expr = parse_expression(p);
            item = node_new(NK_CASE_COND, tok.line, tok.col);
            node_set_node(item, "pattern", pat);
            node_set_node(item, "expr", expr);
            vec_push(&items, item);
        } else {
            Node* expr = parse_expression(p);
            Node* item = node_new(NK_COND_EXPR, tok.line, tok.col);
            node_set_node(item, "expr", expr);
            vec_push(&items, item);
        }
        if (consume_punct(p, ",")) continue;
        break;
    }
    p->no_trailing--;
    return items;
}

static Node* parse_if(Parser* p) {
    Token tok = expect_kw(p, "if");
    NodeVec conds = parse_conditions(p);
    NodeVec body = parse_block(p);
    NodeVec else_body;
    Node* n;
    vec_init(&else_body);
    if (consume_kw(p, "else")) {
        if (at_kw(p, "if")) {
            vec_push(&else_body, parse_if(p));
        } else {
            else_body = parse_block(p);
        }
    }
    n = node_new(NK_IF_STMT, tok.line, tok.col);
    node_set_nodes(n, "conditions", conds);
    node_set_nodes(n, "then_body", body);
    node_set_nodes(n, "else_body", else_body);
    return n;
}

static Node* parse_guard(Parser* p) {
    Token tok = expect_kw(p, "guard");
    NodeVec conds = parse_conditions(p);
    NodeVec body;
    Node* n;
    expect_kw(p, "else");
    body = parse_block(p);
    n = node_new(NK_GUARD_STMT, tok.line, tok.col);
    node_set_nodes(n, "conditions", conds);
    node_set_nodes(n, "else_body", body);
    return n;
}

static Node* parse_while(Parser* p) {
    Token tok = expect_kw(p, "while");
    NodeVec conds = parse_conditions(p);
    NodeVec body = parse_block(p);
    Node* n = node_new(NK_WHILE_STMT, tok.line, tok.col);
    node_set_nodes(n, "conditions", conds);
    node_set_nodes(n, "body", body);
    return n;
}

static Node* parse_repeat(Parser* p) {
    Token tok = expect_kw(p, "repeat");
    NodeVec body = parse_block(p);
    Node* cond;
    Node* n;
    expect_kw(p, "while");
    p->no_trailing++;
    cond = parse_expression(p);
    p->no_trailing--;
    n = node_new(NK_REPEAT_STMT, tok.line, tok.col);
    node_set_nodes(n, "body", body);
    node_set_node(n, "condition", cond);
    return n;
}

static Node* parse_for(Parser* p) {
    Token tok = expect_kw(p, "for");
    StrVec names;
    Node* pattern = NULL;
    Node* iterable;
    Node* where_cond = NULL;
    NodeVec body;
    Node* n;
    vec_init(&names);
    if (at_kw(p, "case")) {
        advance(p);
        pattern = parse_case_pattern(p);
    } else if (at_ident_value(p, "_")) {
        advance(p);
        vec_push(&names, STR_LIT("_"));
    } else if (at_punct(p, "(")) {
        advance(p);
        for (;;) {
            if (at_ident_value(p, "_")) {
                advance(p);
                vec_push(&names, STR_LIT("_"));
            } else {
                vec_push(&names, expect_ident(p, "loop variable"));
            }
            if (consume_punct(p, ",")) continue;
            break;
        }
        expect_punct(p, ")");
    } else {
        vec_push(&names, expect_ident(p, "loop variable"));
    }
    expect_kw(p, "in");
    p->no_trailing++;
    iterable = parse_expression(p);
    if (at_kw(p, "where")) {
        advance(p);
        where_cond = parse_expression(p);
    }
    p->no_trailing--;
    body = parse_block(p);
    n = node_new(NK_FOR_STMT, tok.line, tok.col);
    node_set_strs(n, "names", names);
    node_set_node(n, "iterable", iterable);
    node_set_node(n, "where_cond", where_cond);
    node_set_nodes(n, "body", body);
    node_set_node(n, "pattern", pattern);
    return n;
}

static Node* parse_switch(Parser* p) {
    Token tok = expect_kw(p, "switch");
    Node* subject;
    NodeVec cases;
    Node* n;
    p->no_trailing++;
    subject = parse_expression(p);
    p->no_trailing--;
    expect_punct(p, "{");
    vec_init(&cases);
    while (!at_punct(p, "}")) {
        Token ctok;
        while (consume_punct(p, ";")) {
        }
        if (at_punct(p, "}")) break;
        ctok = peek(p, 0);
        if (at_kw(p, "case")) {
            NodeVec patterns;
            Node* where_cond = NULL;
            NodeVec body;
            Node* cc;
            advance(p);
            patterns = parse_case_patterns(p);
            if (at_kw(p, "where")) {
                advance(p);
                p->no_trailing++;
                where_cond = parse_expression(p);
                p->no_trailing--;
            }
            expect_punct(p, ":");
            body = parse_case_body(p);
            cc = node_new(NK_CASE_CLAUSE, ctok.line, ctok.col);
            node_set_nodes(cc, "patterns", patterns);
            node_set_node(cc, "where_cond", where_cond);
            node_set_nodes(cc, "body", body);
            node_set_bool(cc, "is_default", 0);
            vec_push(&cases, cc);
        } else if (at_kw(p, "default")) {
            NodeVec body;
            Node* cc;
            advance(p);
            if (at_kw(p, "where"))
                p_error(p, "'default where' is not valid Swift");
            expect_punct(p, ":");
            body = parse_case_body(p);
            cc = node_new(NK_CASE_CLAUSE, ctok.line, ctok.col);
            {
                NodeVec empty;
                vec_init(&empty);
                node_set_nodes(cc, "patterns", empty);
            }
            node_set_node(cc, "where_cond", NULL);
            node_set_nodes(cc, "body", body);
            node_set_bool(cc, "is_default", 1);
            vec_push(&cases, cc);
        } else {
            p_error(p, "expected 'case' or 'default' in switch");
        }
    }
    expect_punct(p, "}");
    n = node_new(NK_SWITCH_STMT, tok.line, tok.col);
    node_set_node(n, "subject", subject);
    node_set_nodes(n, "cases", cases);
    return n;
}

static NodeVec parse_case_body(Parser* p) {
    NodeVec stmts;
    vec_init(&stmts);
    while (!at_punct(p, "}") && !at_kw(p, "case") && !at_kw(p, "default")) {
        if (at_kind(p, TK_EOF)) p_error(p, "expected '}'");
        while (consume_punct(p, ";")) {
        }
        if (at_punct(p, "}") || at_kw(p, "case") || at_kw(p, "default")) break;
        vec_push(&stmts, parse_statement(p));
    }
    return stmts;
}

static NodeVec parse_case_patterns(Parser* p) {
    NodeVec pats;
    vec_init(&pats);
    vec_push(&pats, parse_case_pattern(p));
    while (consume_punct(p, ",")) vec_push(&pats, parse_case_pattern(p));
    return pats;
}

static Node* parse_case_pattern(Parser* p) {
    Token tok = peek(p, 0);
    Str declared_kind = str_make(NULL, 0);
    int has_declared = 0;
    if (at_kw(p, "let") || at_kw(p, "var")) {
        declared_kind = advance(p).value;
        has_declared = 1;
    }
    if (at_punct(p, ".")) {
        Str name;
        TupleVec bindings;
        int has_parens = 0;
        Node* pat;
        advance(p);
        name = expect_ident(p, "enum case name");
        vec_init(&bindings);
        if (at_punct(p, "(")) {
            has_parens = 1;
            advance(p);
            if (!at_punct(p, ")")) {
                for (;;) {
                    Str label = str_make(NULL, 0);
                    int has_label = 0;
                    Str bkind = has_declared ? declared_kind : STR_LIT("let");
                    Str bname = str_make(NULL, 0);
                    int has_bname = 0;
                    if (at_kind(p, TK_IDENT) &&
                        str_eq(peek(p, 1).kind, TK_PUNCT) &&
                        str_eq_cstr(peek(p, 1).value, ":")) {
                        label = advance(p).value;
                        has_label = 1;
                        advance(p);
                    }
                    if (at_kw(p, "let") || at_kw(p, "var"))
                        bkind = advance(p).value;
                    if (at_ident_value(p, "_")) {
                        advance(p);
                    } else {
                        bname = expect_ident(p, "binding name");
                        has_bname = 1;
                    }
                    vec_push(&bindings,
                             tuple_oos(has_label, label, has_bname, bname,
                                       bkind));
                    if (consume_punct(p, ",")) continue;
                    break;
                }
            }
            expect_punct(p, ")");
        }
        pat = node_new(NK_ENUM_CASE_PATTERN, tok.line, tok.col);
        node_set_str(pat, "case_name", name);
        node_set_tuples(pat, "bindings", bindings);
        node_set_bool(pat, "has_parens", has_parens);
        node_set_bool(pat, "optional_unwrap", 0);
        if (at_op(p, "?")) {
            advance(p);
            node_set_bool(pat, "optional_unwrap", 1);
        }
        return pat;
    }
    if (has_declared) {
        if (at_ident_value(p, "_")) {
            advance(p);
            return node_new(NK_WILDCARD_PATTERN, tok.line, tok.col);
        }
        {
            Str name = expect_ident(p, "binding name");
            Node* pat = node_new(NK_BINDING_PATTERN, tok.line, tok.col);
            node_set_str(pat, "kind", declared_kind);
            node_set_str(pat, "name", name);
            node_set_bool(pat, "optional_unwrap", 0);
            if (at_op(p, "?")) {
                advance(p);
                node_set_bool(pat, "optional_unwrap", 1);
            }
            return pat;
        }
    }
    if (at_ident_value(p, "_")) {
        advance(p);
        return node_new(NK_WILDCARD_PATTERN, tok.line, tok.col);
    }
    if (at_kw(p, "is")) {
        Node* ty;
        Node* pat;
        advance(p);
        ty = parse_type(p);
        pat = node_new(NK_IS_PATTERN, tok.line, tok.col);
        node_set_node(pat, "ty", ty);
        return pat;
    }
    {
        Node* expr = parse_expression(p);
        if (expr->kind == NK_BINARY_EXPR) {
            Str op = node_get_str(expr, "op");
            if (str_eq_cstr(op, "...") || str_eq_cstr(op, "..<")) {
                Node* pat = node_new(NK_RANGE_PATTERN, tok.line, tok.col);
                node_set_node(pat, "low", node_get_node(expr, "left"));
                node_set_node(pat, "high", node_get_node(expr, "right"));
                node_set_bool(pat, "closed", str_eq_cstr(op, "..."));
                return pat;
            }
        }
        if (expr->kind == NK_IDENT && str_eq_cstr(node_get_str(expr, "name"), "_"))
            return node_new(NK_WILDCARD_PATTERN, tok.line, tok.col);
        {
            Node* pat = node_new(NK_LITERAL_PATTERN, tok.line, tok.col);
            node_set_node(pat, "expr", expr);
            return pat;
        }
    }
}

static Node* parse_return(Parser* p) {
    Token tok = expect_kw(p, "return");
    Token nxt = peek(p, 0);
    Node* expr = NULL;
    Node* n;
    if (!(str_eq(nxt.kind, TK_EOF) ||
          (str_eq(nxt.kind, TK_PUNCT) && str_eq_cstr(nxt.value, "}")) ||
          nxt.line > tok.line))
        expr = parse_expression(p);
    n = node_new(NK_RETURN_STMT, tok.line, tok.col);
    node_set_node(n, "expr", expr);
    return n;
}

static Node* parse_do(Parser* p) {
    Token tok = expect_kw(p, "do");
    NodeVec body = parse_block(p);
    NodeVec catches;
    Node* n;
    vec_init(&catches);
    while (at_kw(p, "catch")) vec_push(&catches, parse_catch(p));
    n = node_new(NK_DO_STMT, tok.line, tok.col);
    node_set_nodes(n, "body", body);
    node_set_nodes(n, "catches", catches);
    return n;
}

static Node* parse_catch(Parser* p) {
    Token tok = expect_kw(p, "catch");
    NodeVec patterns;
    Str name = str_make(NULL, 0);
    int has_name = 0;
    int is_default = 0;
    NodeVec body;
    Node* n;
    vec_init(&patterns);
    if (!at_punct(p, "{")) {
        if (at_kw(p, "let") || at_kw(p, "var")) {
            advance(p);
            name = expect_ident(p, "error binding");
            has_name = 1;
            if (at_kw(p, "as")) {
                advance(p);
                vec_push(&patterns, parse_type(p));
            }
        } else {
            StrVec parts;
            vec_init(&parts);
            vec_push(&parts, expect_ident(p, "error type"));
            while (consume_punct(p, "."))
                vec_push(&parts, expect_ident(p, "error case"));
            if (parts.len == 1) {
                Node* nt = node_new(NK_NAMED_TYPE, tok.line, tok.col);
                node_set_str(nt, "name", parts.data[0]);
                {
                    NodeVec empty;
                    vec_init(&empty);
                    node_set_nodes(nt, "args", empty);
                }
                vec_push(&patterns, nt);
            } else if (parts.len == 2) {
                TupleVec bindings;
                Node* pat;
                vec_init(&bindings);
                if (at_punct(p, "(")) {
                    advance(p);
                    if (!at_punct(p, ")")) {
                        for (;;) {
                            Str bkind = STR_LIT("let");
                            Str bname = str_make(NULL, 0);
                            int has_bname = 0;
                            if (at_kw(p, "let") || at_kw(p, "var"))
                                bkind = advance(p).value;
                            if (at_ident_value(p, "_")) {
                                advance(p);
                            } else {
                                bname = expect_ident(p, "binding name");
                                has_bname = 1;
                            }
                            vec_push(&bindings,
                                     tuple_oos(0, str_make(NULL, 0), has_bname,
                                               bname, bkind));
                            if (consume_punct(p, ",")) continue;
                            break;
                        }
                    }
                    expect_punct(p, ")");
                }
                pat = node_new(NK_ENUM_CASE_PATTERN, tok.line, tok.col);
                node_set_str(pat, "case_name",
                             str_concat3(parts.data[0], ".", parts.data[1]));
                node_set_tuples(pat, "bindings", bindings);
                node_set_bool(pat, "has_parens", bindings.len != 0);
                node_set_bool(pat, "optional_unwrap", 0);
                vec_push(&patterns, pat);
            } else {
                p_error(p, "invalid catch pattern");
            }
        }
        if (at_kw(p, "where")) {
            advance(p);
            p->no_trailing++;
            (void)parse_expression(p); /* parsed, then dropped (as in the reference implementation) */
            p->no_trailing--;
        }
    } else {
        is_default = 1;
    }
    body = parse_block(p);
    n = node_new(NK_CATCH_CLAUSE, tok.line, tok.col);
    node_set_nodes(n, "patterns", patterns);
    if (has_name)
        node_set_opt_str(n, "name", name);
    else
        node_set_null_str(n, "name");
    node_set_nodes(n, "body", body);
    node_set_bool(n, "is_default", is_default);
    return n;
}

/* ------------------------------------------------------------ expressions --- */

static Node* parse_expression(Parser* p) { return parse_binary(p, 1.0); }

static Node* parse_binary(Parser* p, double min_prec) {
    Node* left = parse_unary(p);
    for (;;) {
        Token tok = peek(p, 0);
        if (str_eq(tok.kind, TK_KEYWORD) &&
            (str_eq_cstr(tok.value, "as") || str_eq_cstr(tok.value, "is"))) {
            if ((double)CAST_PREC < min_prec) break;
            advance(p);
            if (str_eq_cstr(tok.value, "as")) {
                Str mode = STR_LIT("as");
                Node* ty;
                Node* e;
                if (at_op(p, "?")) {
                    advance(p);
                    mode = STR_LIT("as?");
                } else if (at_op(p, "!")) {
                    advance(p);
                    mode = STR_LIT("as!");
                }
                ty = parse_type(p);
                e = node_new(NK_CAST_EXPR, tok.line, tok.col);
                node_set_node(e, "expr", left);
                node_set_node(e, "ty", ty);
                node_set_str(e, "mode", mode);
                left = e;
            } else {
                Node* ty = parse_type(p);
                Node* e = node_new(NK_TYPE_CHECK_EXPR, tok.line, tok.col);
                node_set_node(e, "expr", left);
                node_set_node(e, "ty", ty);
                left = e;
            }
            continue;
        }
        if (!str_eq(tok.kind, TK_OP)) break;
        {
            Str op = tok.value;
            double prec;
            double* pv;
            if (str_eq_cstr(op, "?")) {
                Token nxt = peek(p, 1);
                if (str_eq(nxt.kind, TK_PUNCT) &&
                    (str_eq_cstr(nxt.value, ".") ||
                     str_eq_cstr(nxt.value, "[") ||
                     str_eq_cstr(nxt.value, "(")))
                    break;
            }
            pv = map_get_num(p->prec, op);
            if (!pv) break;
            prec = *pv;
            if (prec < min_prec) break;
            if (str_eq_cstr(op, "?")) {
                Node* then_expr;
                Node* else_expr;
                Node* e;
                advance(p);
                then_expr = parse_binary(p, 3.0);
                expect_punct(p, ":");
                else_expr = parse_binary(p, 2.0);
                e = node_new(NK_TERNARY_EXPR, tok.line, tok.col);
                node_set_node(e, "cond", left);
                node_set_node(e, "then_expr", then_expr);
                node_set_node(e, "else_expr", else_expr);
                left = e;
                continue;
            }
            advance(p);
            {
                double next_min =
                    map_has(p->right_assoc, op) ? prec : prec + 1e-6;
                Node* right = parse_binary(p, next_min);
                if (str_in_list(op, ASSIGN_OPS)) {
                    Node* e = node_new(NK_ASSIGN_EXPR, tok.line, tok.col);
                    node_set_node(e, "target", left);
                    node_set_str(e, "op", op);
                    node_set_node(e, "value", right);
                    left = e;
                } else {
                    Node* e = node_new(NK_BINARY_EXPR, tok.line, tok.col);
                    node_set_str(e, "op", op);
                    node_set_node(e, "left", left);
                    node_set_node(e, "right", right);
                    left = e;
                }
            }
        }
    }
    return left;
}

static Node* parse_unary(Parser* p) {
    Token tok = peek(p, 0);
    static const char* const BUILTIN_UNARY[] = {"!", "-", "+", "~", "&", "&+",
                                                NULL};
    if (str_eq(tok.kind, TK_OP) && map_has(p->prefix_ops, tok.value) &&
        !str_in_list(tok.value, BUILTIN_UNARY)) {
        Node* operand;
        Node* n;
        advance(p);
        operand = parse_unary(p);
        n = node_new(NK_UNARY_EXPR, tok.line, tok.col);
        node_set_str(n, "op", tok.value);
        node_set_node(n, "operand", operand);
        return n;
    }
    if (str_eq(tok.kind, TK_OP) && str_in_list(tok.value, BUILTIN_UNARY)) {
        Node* operand;
        Node* n;
        advance(p);
        operand = parse_unary(p);
        n = node_new(NK_UNARY_EXPR, tok.line, tok.col);
        node_set_str(n, "op", tok.value);
        node_set_node(n, "operand", operand);
        return n;
    }
    if (str_eq(tok.kind, TK_KEYWORD) && str_eq_cstr(tok.value, "try")) {
        Str mode = STR_LIT("try");
        Node* operand;
        Node* n;
        advance(p);
        if (at_op(p, "?")) {
            advance(p);
            mode = STR_LIT("try?");
        } else if (at_op(p, "!")) {
            advance(p);
            mode = STR_LIT("try!");
        }
        operand = parse_unary(p);
        n = node_new(NK_TRY_EXPR, tok.line, tok.col);
        node_set_str(n, "mode", mode);
        node_set_node(n, "expr", operand);
        return n;
    }
    if (str_eq(tok.kind, TK_KEYWORD) && str_eq_cstr(tok.value, "await"))
        p_error(p, "'await' is not supported: Swim has no concurrency yet");
    return parse_postfix(p);
}

static int is_trailing_closure_base(Node* expr) {
    return expr->kind == NK_CALL_EXPR || expr->kind == NK_MEMBER_EXPR ||
           expr->kind == NK_IDENT || expr->kind == NK_SUBSCRIPT_EXPR ||
           expr->kind == NK_TRY_EXPR || expr->kind == NK_FORCE_EXPR;
}

static Node* parse_postfix(Parser* p) {
    Node* expr = parse_primary(p);
    for (;;) {
        Token tok = peek(p, 0);
        if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, ".")) {
            Str name;
            Node* e;
            advance(p);
            name = parse_member_name(p);
            e = node_new(NK_MEMBER_EXPR, tok.line, tok.col);
            node_set_node(e, "base", expr);
            node_set_str(e, "name", name);
            node_set_bool(e, "optional", 0);
            expr = e;
            continue;
        }
        if (str_eq(tok.kind, TK_OP) && str_eq_cstr(tok.value, "?") &&
            str_eq(peek(p, 1).kind, TK_PUNCT)) {
            Str nxt = peek(p, 1).value;
            if (str_eq_cstr(nxt, ".")) {
                Str name;
                Node* e;
                advance(p);
                advance(p);
                name = parse_member_name(p);
                e = node_new(NK_MEMBER_EXPR, tok.line, tok.col);
                node_set_node(e, "base", expr);
                node_set_str(e, "name", name);
                node_set_bool(e, "optional", 1);
                expr = e;
                continue;
            }
            if (str_eq_cstr(nxt, "[")) {
                Node* sub;
                advance(p);
                sub = parse_subscript(p);
                node_set_bool(sub, "optional", 1);
                node_set_node(sub, "base", expr);
                expr = sub;
                continue;
            }
            if (str_eq_cstr(nxt, "(")) {
                Node* call;
                advance(p);
                call = parse_call_args(p, expr);
                call->line = tok.line;
                call->col = tok.col;
                expr = call;
                /* reference sets `expr.optional_call = True`, a dynamic attribute
                 * with no AST field; nothing reads it and it is not dumped. */
                continue;
            }
        }
        if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, "(")) {
            expr = parse_call_args(p, expr);
            continue;
        }
        if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, "[")) {
            Node* sub = parse_subscript(p);
            node_set_node(sub, "base", expr);
            expr = sub;
            continue;
        }
        if (str_eq(tok.kind, TK_OP) && map_has(p->postfix_ops, tok.value)) {
            Node* e;
            advance(p);
            e = node_new(NK_POSTFIX_EXPR, tok.line, tok.col);
            node_set_str(e, "op", tok.value);
            node_set_node(e, "operand", expr);
            expr = e;
            continue;
        }
        if (str_eq(tok.kind, TK_OP) && str_eq_cstr(tok.value, "!")) {
            Node* e;
            advance(p);
            e = node_new(NK_FORCE_EXPR, tok.line, tok.col);
            node_set_node(e, "operand", expr);
            expr = e;
            continue;
        }
        if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, "{") &&
            p->no_trailing == 0 && !starts_accessor_block(p) &&
            is_trailing_closure_base(expr)) {
            Node* closure = parse_closure(p);
            if (expr->kind == NK_CALL_EXPR &&
                node_get_node(expr, "trailing_closure") == NULL) {
                node_set_node(expr, "trailing_closure", closure);
            } else {
                Node* call = node_new(NK_CALL_EXPR, tok.line, tok.col);
                node_set_node(call, "callee", expr);
                node_set_node(call, "trailing_closure", closure);
                expr = call;
            }
            continue;
        }
        if (str_eq(tok.kind, TK_OP) && str_eq_cstr(tok.value, "<") &&
            expr->kind == NK_IDENT) {
            NodeVec gargs;
            if (try_parse_explicit_generic_call(p, &gargs)) {
                Node* call = parse_call_args(p, expr);
                node_set_nodes(call, "generic_args", gargs);
                expr = call;
                continue;
            }
            {
                NodeVec targs;
                if (try_parse_type_args_then_member(p, &targs)) {
                    Node* e = node_new(NK_GENERIC_REF_EXPR, tok.line, tok.col);
                    node_set_str(e, "name", node_get_str(expr, "name"));
                    node_set_nodes(e, "args", targs);
                    expr = e;
                    continue;
                }
            }
        }
        break;
    }
    return expr;
}

/* --- speculative type-argument parses (reference: Backtrack/SwimError catch) --- */

typedef struct {
    NodeVec args;
} TArgsCtx;

static int guard_explicit_generic_call(Parser* p, void* vctx) {
    TArgsCtx* ctx = vctx;
    if (!at_op(p, "<")) return 0;
    advance(p);
    if (at_op(p, ">")) {
        consume_generic_close(p);
    } else {
        for (;;) {
            vec_push(&ctx->args, parse_type(p));
            if (consume_punct(p, ",")) continue;
            break;
        }
        consume_generic_close(p);
    }
    if (!at_punct(p, "(")) return 0;
    return 1;
}

static int try_parse_explicit_generic_call(Parser* p, NodeVec* out) {
    size_t save = p->pos;
    TArgsCtx ctx;
    vec_init(&ctx.args);
    if (guarded(p, guard_explicit_generic_call, &ctx)) {
        *out = ctx.args;
        return 1;
    }
    p->pos = save;
    return 0;
}

static int guard_type_args_then_member(Parser* p, void* vctx) {
    TArgsCtx* ctx = vctx;
    if (!at_op(p, "<")) return 0;
    advance(p);
    if (!at_op(p, ">")) {
        for (;;) {
            vec_push(&ctx->args, parse_type(p));
            if (consume_punct(p, ",")) continue;
            break;
        }
    }
    consume_generic_close(p);
    {
        Token nxt = peek(p, 0);
        if (!(str_eq(nxt.kind, TK_PUNCT) &&
              (str_eq_cstr(nxt.value, ".") || str_eq_cstr(nxt.value, "("))))
            return 0;
    }
    return 1;
}

static int try_parse_type_args_then_member(Parser* p, NodeVec* out) {
    size_t save = p->pos;
    TArgsCtx ctx;
    vec_init(&ctx.args);
    if (guarded(p, guard_type_args_then_member, &ctx)) {
        *out = ctx.args;
        return 1;
    }
    p->pos = save;
    return 0;
}

static int starts_accessor_block(Parser* p) {
    Token nxt;
    Token after;
    if (!at_punct(p, "{")) return 0;
    nxt = peek(p, 1);
    if (!str_eq(nxt.kind, TK_IDENT) || !str_in_list(nxt.value, ACCESSOR_NAMES))
        return 0;
    after = peek(p, 2);
    if (str_eq(after.kind, TK_PUNCT) && str_eq_cstr(after.value, "{")) return 1;
    if ((str_eq_cstr(nxt.value, "willSet") ||
         str_eq_cstr(nxt.value, "didSet")) &&
        str_eq(after.kind, TK_PUNCT) && str_eq_cstr(after.value, "("))
        return 1;
    return 0;
}

static Str parse_member_name(Parser* p) {
    Token tok = peek(p, 0);
    if (str_eq(tok.kind, TK_IDENT)) return advance(p).value;
    if (str_eq(tok.kind, TK_NUMBER)) return advance(p).value;
    if (str_eq(tok.kind, TK_KEYWORD) &&
        str_in_list(tok.value, MEMBER_CONTEXTUAL))
        return advance(p).value;
    if (str_eq(tok.kind, TK_KEYWORD) &&
        (str_eq_cstr(tok.value, "init") || str_eq_cstr(tok.value, "self")))
        return advance(p).value;
    p_error(p, "expected member name");
}

static Node* parse_subscript(Parser* p) {
    Token tok = expect_punct(p, "[");
    NodeVec args;
    Node* n;
    vec_init(&args);
    if (!at_punct(p, "]")) {
        for (;;) {
            Str label = str_make(NULL, 0);
            int has_label = 0;
            Node* expr;
            Token after;
            Node* arg;
            if ((at_kind(p, TK_IDENT) || at_kind(p, TK_KEYWORD)) &&
                str_eq(peek(p, 1).kind, TK_PUNCT) &&
                str_eq_cstr(peek(p, 1).value, ":")) {
                label = advance(p).value;
                has_label = 1;
                advance(p);
            }
            expr = parse_expression(p);
            after = peek(p, 0);
            arg = node_new(NK_CALL_ARG, after.line, after.col);
            if (has_label)
                node_set_opt_str(arg, "label", label);
            else
                node_set_null_str(arg, "label");
            node_set_node(arg, "expr", expr);
            vec_push(&args, arg);
            if (consume_punct(p, ",")) continue;
            break;
        }
    }
    expect_punct(p, "]");
    n = node_new(NK_SUBSCRIPT_EXPR, tok.line, tok.col);
    node_set_node(n, "base", NULL);
    node_set_nodes(n, "args", args);
    node_set_bool(n, "optional", 0);
    return n;
}

static Node* parse_call_args(Parser* p, Node* callee) {
    Token tok = expect_punct(p, "(");
    NodeVec args;
    Node* n;
    vec_init(&args);
    if (!at_punct(p, ")")) {
        for (;;) {
            Str label = str_make(NULL, 0);
            int has_label = 0;
            Node* expr;
            Node* arg;
            if ((at_kind(p, TK_IDENT) || at_kind(p, TK_KEYWORD)) &&
                str_eq(peek(p, 1).kind, TK_PUNCT) &&
                str_eq_cstr(peek(p, 1).value, ":")) {
                label = advance(p).value;
                has_label = 1;
                advance(p);
            }
            expr = parse_expression(p);
            arg = node_new(NK_CALL_ARG, expr->line, expr->col);
            if (has_label)
                node_set_opt_str(arg, "label", label);
            else
                node_set_null_str(arg, "label");
            node_set_node(arg, "expr", expr);
            vec_push(&args, arg);
            if (consume_punct(p, ",")) continue;
            break;
        }
    }
    expect_punct(p, ")");
    n = node_new(NK_CALL_EXPR, tok.line, tok.col);
    node_set_node(n, "callee", callee);
    node_set_nodes(n, "args", args);
    node_set_node(n, "trailing_closure", NULL);
    return n;
}

static int number_is_float(Str text) {
    size_t i;
    int has_e = 0;
    if (str_contains_cstr(text, ".")) return 1;
    for (i = 0; i < text.len; i++) {
        unsigned char c = (unsigned char)text.data[i];
        if (c == 'e' || c == 'E') {
            has_e = 1;
            break;
        }
    }
    if (!has_e) return 0;
    if (text.len >= 2 && text.data[0] == '0' &&
        (text.data[1] == 'x' || text.data[1] == 'X'))
        return 0;
    return 1;
}

/* reference: `Parser(src, self.filename)` + `parse_expression` for one
 * interpolation part, with diagnostics re-anchored at the part's position. */
typedef struct {
    Node* expr;
} InterpCtx;

static int guard_interp_expr(Parser* p, void* vctx) {
    InterpCtx* ctx = vctx;
    ctx->expr = parse_expression(p);
    return at_kind(p, TK_EOF);
}

static Node* parse_interpolation(Parser* p, Str src, int line, int col) {
    Parser* sub = parser_new(src, p->filename, p->err);
    InterpCtx ctx;
    ctx.expr = NULL;
    if (!guarded(sub, guard_interp_expr, &ctx))
        err_raise(p->err, line, col,
                  "invalid expression in string interpolation");
    return ctx.expr;
}

static Node* parse_primary(Parser* p) {
    Token tok = peek(p, 0);
    if (str_eq(tok.kind, TK_NUMBER)) {
        Str text;
        advance(p);
        text = tok.value;
        if (number_is_float(text)) {
            Node* n = node_new(NK_FLOAT_LIT, tok.line, tok.col);
            node_set_str(n, "text", text);
            return n;
        }
        {
            Node* n = node_new(NK_INT_LIT, tok.line, tok.col);
            node_set_str(n, "text", text);
            return n;
        }
    }
    if (str_eq(tok.kind, TK_STRING)) {
        Token t = advance(p);
        TupleVec parts;
        size_t i;
        Node* n;
        vec_init(&parts);
        for (i = 0; i < t.parts.len; i++) {
            StringPart* part = &t.parts.data[i];
            if (str_eq_cstr(part->kind, "text")) {
                vec_push(&parts, tuple_ss(STR_LIT("text"), part->text));
            } else {
                Node* expr =
                    parse_interpolation(p, part->text, part->line, part->col);
                vec_push(&parts, tuple_sn(STR_LIT("expr"), expr));
            }
        }
        n = node_new(NK_STRING_LIT, tok.line, tok.col);
        node_set_tuples(n, "parts", parts);
        return n;
    }
    if (str_eq(tok.kind, TK_KEYWORD)) {
        Str v = tok.value;
        if (str_eq_cstr(v, "true") || str_eq_cstr(v, "false")) {
            Node* n;
            advance(p);
            n = node_new(NK_BOOL_LIT, tok.line, tok.col);
            node_set_bool(n, "value", str_eq_cstr(v, "true"));
            return n;
        }
        if (str_eq_cstr(v, "nil")) {
            advance(p);
            return node_new(NK_NIL_LIT, tok.line, tok.col);
        }
        if (str_eq_cstr(v, "self")) {
            advance(p);
            return node_new(NK_SELF_EXPR, tok.line, tok.col);
        }
        if (str_eq_cstr(v, "super")) {
            advance(p);
            return node_new(NK_SUPER_EXPR, tok.line, tok.col);
        }
        if (str_eq_cstr(v, "await")) {
            advance(p);
            return parse_primary(p);
        }
    }
    if (str_eq(tok.kind, TK_IDENT)) {
        Node* n;
        advance(p);
        n = node_new(NK_IDENT, tok.line, tok.col);
        node_set_str(n, "name", tok.value);
        return n;
    }
    if (str_eq(tok.kind, TK_PUNCT)) {
        Str v = tok.value;
        if (str_eq_cstr(v, "#")) {
            Token name_tok;
            Str literal;
            advance(p);
            name_tok = peek(p, 0);
            if (!(str_eq(name_tok.kind, TK_IDENT) ||
                  str_eq(name_tok.kind, TK_KEYWORD)))
                p_error(p, "expected a compiler literal after '#'");
            advance(p);
            literal = name_tok.value;
            if (!(str_eq_cstr(literal, "file") ||
                  str_eq_cstr(literal, "line") ||
                  str_eq_cstr(literal, "column") ||
                  str_eq_cstr(literal, "function")))
                p_errorf(p,
                         "unsupported compiler literal '#%s'; Swim supports "
                         "#file, #line, #column and #function",
                         scstr(literal));
            {
                Node* n = node_new(NK_MAGIC_LIT, tok.line, tok.col);
                node_set_str(n, "kind", literal);
                return n;
            }
        }
        if (str_eq_cstr(v, "[")) {
            Node* ctor = NULL;
            if (try_parse_collection_type_constructor(p, &ctor)) return ctor;
            return parse_collection_literal(p);
        }
        if (str_eq_cstr(v, "(")) return parse_tuple_or_paren(p);
        if (str_eq_cstr(v, "{")) return parse_closure(p);
        if (str_eq_cstr(v, ".")) {
            Str name;
            NodeVec args;
            Node* n;
            advance(p);
            name = expect_ident(p, "case name");
            vec_init(&args);
            if (at_punct(p, "(")) {
                Node* ident = node_new(NK_IDENT, tok.line, tok.col);
                Node* call;
                node_set_str(ident, "name", name);
                call = parse_call_args(p, ident);
                args = *node_get_nodes(call, "args");
            }
            n = node_new(NK_CASE_REF_EXPR, tok.line, tok.col);
            node_set_str(n, "name", name);
            node_set_nodes(n, "args", args);
            return n;
        }
    }
    p_errorf(p, "unexpected token '%s' in expression", scstr(tok.value));
}

/* --- `[T](...)` / `[K: V](...)` collection type constructor (speculative) --- */

typedef struct {
    NodeVec args;
    Node* node;
} CollCtorCtx;

static int guard_collection_type_ctor(Parser* p, void* vctx) {
    CollCtorCtx* ctx = vctx;
    Node* ident;
    Node* call;
    expect_punct(p, "[");
    vec_push(&ctx->args, parse_type(p));
    if (consume_punct(p, ":")) vec_push(&ctx->args, parse_type(p));
    expect_punct(p, "]");
    if (!at_punct(p, "(")) return 0;
    {
        Token t = peek(p, 0);
        ident = node_new(NK_IDENT, t.line, t.col);
        node_set_str(ident, "name",
                     ctx->args.len == 1 ? STR_LIT("Array")
                                        : STR_LIT("Dictionary"));
    }
    call = parse_call_args(p, ident);
    node_set_nodes(call, "generic_args", ctx->args);
    ctx->node = call;
    return 1;
}

static int try_parse_collection_type_constructor(Parser* p, Node** out) {
    size_t save = p->pos;
    CollCtorCtx ctx;
    vec_init(&ctx.args);
    ctx.node = NULL;
    if (guarded(p, guard_collection_type_ctor, &ctx)) {
        *out = ctx.node;
        return 1;
    }
    p->pos = save;
    return 0;
}

static Node* parse_collection_literal(Parser* p) {
    Token tok = expect_punct(p, "[");
    if (at_punct(p, "]")) {
        Node* n;
        advance(p);
        n = node_new(NK_ARRAY_LIT, tok.line, tok.col);
        return n;
    }
    if (at_punct(p, ":")) {
        Node* n;
        advance(p);
        expect_punct(p, "]");
        n = node_new(NK_DICT_LIT, tok.line, tok.col);
        return n;
    }
    {
        Node* first = parse_expression(p);
        if (consume_punct(p, ":")) {
            Node* value = parse_expression(p);
            TupleVec pairs;
            Node* n;
            vec_init(&pairs);
            vec_push(&pairs, tuple_nn(first, value));
            while (consume_punct(p, ",")) {
                Node* k;
                Node* v;
                if (at_punct(p, "]")) break;
                k = parse_expression(p);
                expect_punct(p, ":");
                v = parse_expression(p);
                vec_push(&pairs, tuple_nn(k, v));
            }
            expect_punct(p, "]");
            n = node_new(NK_DICT_LIT, tok.line, tok.col);
            node_set_tuples(n, "pairs", pairs);
            return n;
        }
        {
            NodeVec items;
            Node* n;
            vec_init(&items);
            vec_push(&items, first);
            while (consume_punct(p, ",")) {
                if (at_punct(p, "]")) break;
                vec_push(&items, parse_expression(p));
            }
            expect_punct(p, "]");
            n = node_new(NK_ARRAY_LIT, tok.line, tok.col);
            node_set_nodes(n, "items", items);
            return n;
        }
    }
}

static Node* parse_tuple_or_paren(Parser* p) {
    Token tok = expect_punct(p, "(");
    TupleVec items;
    if (at_punct(p, ")")) {
        Node* n;
        advance(p);
        n = node_new(NK_TUPLE_LIT, tok.line, tok.col);
        return n;
    }
    vec_init(&items);
    for (;;) {
        Str label = str_make(NULL, 0);
        int has_label = 0;
        Node* expr;
        if (at_kind(p, TK_IDENT) && str_eq(peek(p, 1).kind, TK_PUNCT) &&
            str_eq_cstr(peek(p, 1).value, ":")) {
            label = advance(p).value;
            has_label = 1;
            advance(p);
        }
        expr = parse_expression(p);
        vec_push(&items, tuple_osn(has_label, label, expr));
        if (consume_punct(p, ",")) {
            if (at_punct(p, ")")) break;
            continue;
        }
        break;
    }
    expect_punct(p, ")");
    if (items.len == 1 && items.data[0].e[0].kind == TE_NULL)
        return items.data[0].e[1].n;
    {
        Node* n = node_new(NK_TUPLE_LIT, tok.line, tok.col);
        node_set_tuples(n, "items", items);
        return n;
    }
}

/* -------------------------------------------------------------- closures --- */

static void parse_closure_param_loop(Parser* p, NodeVec* params) {
    for (;;) {
        Str name = expect_ident(p, "closure parameter");
        Node* ty = NULL;
        Token after;
        Node* cp;
        if (consume_punct(p, ":")) ty = parse_type(p);
        after = peek(p, 0);
        cp = node_new(NK_CLOSURE_PARAM, after.line, after.col);
        node_set_str(cp, "name", name);
        node_set_node(cp, "ty", ty);
        vec_push(params, cp);
        if (consume_punct(p, ",")) continue;
        break;
    }
}

static int guard_closure_sig(Parser* p, void* vctx) {
    ClosureSig* sig = vctx;
    if (at_punct(p, "(")) {
        advance(p);
        if (!at_punct(p, ")")) parse_closure_param_loop(p, &sig->params);
        expect_punct(p, ")");
        if (at_op(p, "->")) {
            advance(p);
            sig->ret_type = parse_type(p);
        }
        if (!at_kw(p, "in")) return 0;
        advance(p);
        return 1;
    }
    if (at_kind(p, TK_IDENT)) {
        Token p1 = peek(p, 1);
        if (!(str_eq(p1.kind, TK_PUNCT) &&
              (str_eq_cstr(p1.value, ",") || str_eq_cstr(p1.value, ":"))) &&
            !at_kw(p, "in")) {
            if (!(str_eq(p1.kind, TK_KEYWORD) &&
                  str_eq_cstr(p1.value, "in")))
                return 0;
        }
        parse_closure_param_loop(p, &sig->params);
        if (at_op(p, "->")) {
            advance(p);
            sig->ret_type = parse_type(p);
        }
        if (!at_kw(p, "in")) return 0;
        advance(p);
        return 1;
    }
    return 0;
}

/* the reference implementation's `try_closure_signature`: `(params, ret_type)` or None.  On failure
 * the token position is restored and the raised diagnostic is swallowed. */
static int try_closure_signature(Parser* p, ClosureSig* out) {
    size_t save = p->pos;
    ClosureSig sig;
    vec_init(&sig.params);
    sig.ret_type = NULL;
    if (guarded(p, guard_closure_sig, &sig)) {
        *out = sig;
        return 1;
    }
    p->pos = save;
    return 0;
}

static int guard_capture_sig(Parser* p, void* vctx) {
    skip_balanced(p, "[", "]");
    return guard_closure_sig(p, vctx);
}

static Node* parse_closure(Parser* p) {
    Token tok = expect_punct(p, "{");
    NodeVec params;
    Node* ret_type = NULL;
    int has_signature = 0;
    NodeVec body;
    int implicit_return = 0;
    int uses_implicit = 0;
    Node* n;
    vec_init(&params);
    if (at_punct(p, "[")) {
        /* Optional capture list, then a closure signature. */
        size_t save = p->pos;
        ClosureSig sig;
        vec_init(&sig.params);
        sig.ret_type = NULL;
        if (guarded(p, guard_capture_sig, &sig)) {
            params = sig.params;
            ret_type = sig.ret_type;
            has_signature = 1;
        } else {
            p->pos = save;
        }
    }
    if (!has_signature) {
        ClosureSig sig;
        vec_init(&sig.params);
        sig.ret_type = NULL;
        if (try_closure_signature(p, &sig)) {
            params = sig.params;
            ret_type = sig.ret_type;
            has_signature = 1;
        }
    }
    body = parse_statements_until(p, "}");
    expect_punct(p, "}");
    if (!(ret_type != NULL && ret_type->kind == NK_NAMED_TYPE &&
          str_eq_cstr(node_get_str(ret_type, "name"), "Void"))) {
        if (body.len == 1 && body.data[0]->kind == NK_EXPR_STMT &&
            node_get_node(body.data[0], "expr")->kind != NK_ASSIGN_EXPR)
            implicit_return = 1;
    }
    {
        size_t i;
        for (i = 0; i < params.len; i++) {
            Node* cp = params.data[i];
            if (cp->kind == NK_CLOSURE_PARAM &&
                str_starts_with_cstr(node_get_str(cp, "name"), "$"))
                uses_implicit = 1;
        }
    }
    n = node_new(NK_CLOSURE_EXPR, tok.line, tok.col);
    node_set_nodes(n, "params", params);
    node_set_node(n, "ret_type", ret_type);
    node_set_nodes(n, "body", body);
    node_set_bool(n, "implicit_return", implicit_return);
    node_set_bool(n, "uses_implicit_params", uses_implicit);
    node_set_bool(n, "has_signature", has_signature);
    return n;
}

/* ------------------------------------------------------------------ types --- */

static Node* parse_type(Parser* p) {
    Token tok = peek(p, 0);
    Node* ty;
    while (at_punct(p, "@")) {
        advance(p);
        expect_ident(p, "attribute");
        if (at_punct(p, "(")) skip_balanced(p, "(", ")");
    }
    if (at_kw(p, "inout")) {
        Node* inner;
        Node* n;
        advance(p);
        inner = parse_type(p);
        n = node_new(NK_INOUT_TYPE, tok.line, tok.col);
        node_set_node(n, "inner", inner);
        return n;
    }
    ty = parse_type_primary(p);
    for (;;) {
        Token nxt = peek(p, 0);
        if (str_eq(nxt.kind, TK_OP) && nxt.value.len > 0) {
            size_t i;
            int all = 1;
            for (i = 0; i < nxt.value.len; i++) {
                char c = nxt.value.data[i];
                if (c != '?' && c != '!') {
                    all = 0;
                    break;
                }
            }
            if (!all) break;
            advance(p);
            for (i = 0; i < nxt.value.len; i++) {
                Node* n = node_new(NK_OPTIONAL_TYPE, tok.line, tok.col);
                node_set_node(n, "inner", ty);
                ty = n;
            }
            continue;
        }
        break;
    }
    return ty;
}

static Node* parse_type_primary(Parser* p) {
    Token tok = peek(p, 0);
    if (str_eq(tok.kind, TK_IDENT) || str_eq(tok.kind, TK_KEYWORD)) {
        if (str_eq_cstr(tok.value, "some") || str_eq_cstr(tok.value, "any")) {
            advance(p);
            return parse_type_primary(p);
        }
        if (str_eq_cstr(tok.value, "inout")) {
            Node* inner;
            Node* n;
            advance(p);
            inner = parse_type(p);
            n = node_new(NK_INOUT_TYPE, tok.line, tok.col);
            node_set_node(n, "inner", inner);
            return n;
        }
        {
            Str name = expect_ident(p, "type name");
            NodeVec args;
            Node* n;
            while (at_punct(p, ".") &&
                   (str_eq(peek(p, 1).kind, TK_IDENT) ||
                    str_eq(peek(p, 1).kind, TK_KEYWORD))) {
                Str part;
                advance(p);
                part = expect_ident(p, "type name");
                name = str_concat3(name, ".", part);
            }
            vec_init(&args);
            if (at_op(p, "<")) {
                advance(p);
                if (at_op(p, ">")) {
                    consume_generic_close(p);
                } else {
                    for (;;) {
                        vec_push(&args, parse_type(p));
                        if (consume_punct(p, ",")) continue;
                        break;
                    }
                    consume_generic_close(p);
                }
            }
            n = node_new(NK_NAMED_TYPE, tok.line, tok.col);
            node_set_str(n, "name", name);
            node_set_nodes(n, "args", args);
            return n;
        }
    }
    if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, "[")) {
        Node* first;
        advance(p);
        first = parse_type(p);
        if (consume_punct(p, ":")) {
            Node* value = parse_type(p);
            Node* n;
            expect_punct(p, "]");
            n = node_new(NK_DICT_TYPE, tok.line, tok.col);
            node_set_node(n, "key", first);
            node_set_node(n, "value", value);
            return n;
        }
        {
            Node* n;
            expect_punct(p, "]");
            n = node_new(NK_ARRAY_TYPE, tok.line, tok.col);
            node_set_node(n, "elem", first);
            return n;
        }
    }
    if (str_eq(tok.kind, TK_PUNCT) && str_eq_cstr(tok.value, "(")) {
        advance(p);
        if (at_punct(p, ")")) {
            advance(p);
            if (consume_op(p, "->")) {
                Node* ret = parse_type(p);
                Node* n = node_new(NK_FUNC_TYPE, tok.line, tok.col);
                {
                    NodeVec empty;
                    vec_init(&empty);
                    node_set_nodes(n, "params", empty);
                }
                node_set_node(n, "ret", ret);
                return n;
            }
            {
                Node* n = node_new(NK_NAMED_TYPE, tok.line, tok.col);
                node_set_str(n, "name", STR_LIT("Void"));
                {
                    NodeVec empty;
                    vec_init(&empty);
                    node_set_nodes(n, "args", empty);
                }
                return n;
            }
        }
        {
            TupleVec elements;
            vec_init(&elements);
            for (;;) {
                Str label = str_make(NULL, 0);
                int has_label = 0;
                Node* ty;
                if (at_kind(p, TK_IDENT) &&
                    str_eq(peek(p, 1).kind, TK_PUNCT) &&
                    str_eq_cstr(peek(p, 1).value, ":")) {
                    label = advance(p).value;
                    has_label = 1;
                    advance(p);
                }
                ty = parse_type(p);
                vec_push(&elements, tuple_osn(has_label, label, ty));
                if (consume_punct(p, ",")) continue;
                break;
            }
            expect_punct(p, ")");
            if (consume_op(p, "->")) {
                Node* ret = parse_type(p);
                Node* n = node_new(NK_FUNC_TYPE, tok.line, tok.col);
                NodeVec params;
                size_t i;
                vec_init(&params);
                for (i = 0; i < elements.len; i++)
                    vec_push(&params, elements.data[i].e[1].n);
                node_set_nodes(n, "params", params);
                node_set_node(n, "ret", ret);
                return n;
            }
            if (elements.len == 1 && elements.data[0].e[0].kind == TE_NULL)
                return elements.data[0].e[1].n;
            {
                Node* n = node_new(NK_TUPLE_TYPE, tok.line, tok.col);
                node_set_tuples(n, "elements", elements);
                return n;
            }
        }
    }
    p_error(p, "expected a type");
}

/* ------------------------------------------------------------------ entry --- */

static Node* parser_parse(Parser* p) { return parse_module(p); }

Node* parse_source(Str src, const char* filename, ErrCtx* err) {
    Parser* p = parser_new(src, filename, err);
    return parser_parse(p);
}
