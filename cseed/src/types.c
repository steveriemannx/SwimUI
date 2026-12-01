/* types.c -- the Swim type model and the type registry.
 *
 * Port of `src/swim/types.sw` (reference model), adapted the same way as the
 * verified Swim port `src/swim/types.sw`.  Function names match the reference
 * methods (`_fill_type` -> `registry_fill_type`, ...) so the two files can be
 * read side by side.  Everything is arena/leak allocated (docs/cseed.md); the
 * input is valid by construction, so diagnostics are internal errors (`die`)
 * unless they are user-facing registry errors, which also die (the seed has no
 * diagnostic recovery).
 */
#include "types.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------- */

static void* zalloc(size_t n) {
    void* p = aalloc(n);
    memset(p, 0, n);
    return p;
}

static const char* str_z(Str s) {
    char* p;
    if (s.data == NULL) return "";
    p = aalloc(s.len + 1);
    memcpy(p, s.data, s.len);
    p[s.len] = '\0';
    return p;
}

int ty_str_none(Str s) { return s.data == NULL; }

Str ty_str_or(Str s, const char* fallback) {
    return (s.data == NULL || s.len == 0) ? str_cstr(fallback) : s;
}

/* reference `name in list`. */
static int strvec_contains(StrVec* v, const char* s) {
    size_t i;
    for (i = 0; i < v->len; i++) {
        if (str_eq_cstr(v->data[i], s)) return 1;
    }
    return 0;
}

static int strvec_contains_str(StrVec* v, Str s) {
    size_t i;
    for (i = 0; i < v->len; i++) {
        if (str_eq(v->data[i], s)) return 1;
    }
    return 0;
}

static int str_in_list(const char* s, const char* const* list, size_t n) {
    size_t i;
    for (i = 0; i < n; i++) {
        if (strcmp(s, list[i]) == 0) return 1;
    }
    return 0;
}

#define ARRAY_LEN(a) (sizeof(a) / sizeof((a)[0]))

static StrMap* strmap_copy(StrMap* src) {
    StrMap* m = map_new();
    size_t i;
    if (src == NULL) return m;
    for (i = 0; i < map_len(src); i++) {
        map_put(m, map_key_at(src, i), map_value_at(src, i));
    }
    return m;
}

/* reference `d.setdefault(key, [])` for the Dictionary-of-arrays idiom. */
static FuncVec* map_funcvec(StrMap* m, Str key) {
    FuncVec* v = map_get(m, key);
    if (v == NULL) {
        v = zalloc(sizeof *v);
        map_put(m, key, v);
    }
    return v;
}

static FuncVec funcvec_of(const void* p) {
    FuncVec v;
    if (p == NULL) {
        vec_init(&v);
        return v;
    }
    return *(FuncVec*)p;
}

/* ------------------------------------------------------------------------- */
/* Ty                                                                        */
/* ------------------------------------------------------------------------- */

#define TY_SINGLETON(cname, lit)                                             \
    static Ty g_ty_##cname = {{lit, sizeof(lit) - 1}, {NULL, 0},             \
                              {NULL, 0, 0}, {NULL, 0, 0}, NULL, {NULL, 0, 0}}

TY_SINGLETON(unknown, "unknown");
TY_SINGLETON(void_, "void");
TY_SINGLETON(int_, "int");
TY_SINGLETON(float_, "float");
TY_SINGLETON(bool_, "bool");
TY_SINGLETON(string, "string");
TY_SINGLETON(char_, "char");
TY_SINGLETON(any, "any");

Ty* const UNKNOWN = &g_ty_unknown;
Ty* const VOID = &g_ty_void_;
Ty* const INT = &g_ty_int_;
Ty* const FLOAT = &g_ty_float_;
Ty* const BOOL = &g_ty_bool_;
Ty* const STRING = &g_ty_string;
Ty* const CHAR = &g_ty_char_;
Ty* const ANY = &g_ty_any;

/* reference `NIM_PRIM` membership: these kinds render as themselves. */
static const char* const NIM_PRIM_KINDS[] = {
    "int",   "int8",  "int16", "int32", "int64", "uint", "uint8",
    "uint16", "uint32", "uint64", "float", "float32", "float64",
    "bool",  "string", "char", "void",
};

static const char* const INT_KINDS[] = {
    "int", "int8", "int16", "int32", "int64",
    "uint", "uint8", "uint16", "uint32", "uint64",
};

static const char* const FLOAT_KINDS[] = {"float", "float32", "float64"};

static Ty* ty_new(void) { return zalloc(sizeof(Ty)); }

Ty* ty_prim(Str kind) {
    Ty* t = ty_new();
    t->kind = kind;
    return t;
}

Ty* ty_prim_cstr(const char* kind) { return ty_prim(str_cstr(kind)); }

static void ty_push_args(Ty* t, Ty** args, size_t n) {
    size_t i;
    for (i = 0; i < n; i++) vec_push(&t->args, args[i]);
}

Ty* ty_named(Str name, Ty** args, size_t nargs) {
    Ty* t = ty_new();
    t->kind = str_cstr("named");
    t->name = name;
    ty_push_args(t, args, nargs);
    return t;
}

Ty* ty_named0(Str name) { return ty_named(name, NULL, 0); }

Ty* ty_generic(Str name) {
    Ty* t = ty_new();
    t->kind = str_cstr("generic");
    t->name = name;
    return t;
}

Ty* ty_array(Ty* elem) {
    Ty* t = ty_new();
    t->kind = str_cstr("array");
    vec_push(&t->args, elem);
    return t;
}

Ty* ty_dict(Ty* key, Ty* value) {
    Ty* t = ty_new();
    t->kind = str_cstr("dict");
    vec_push(&t->args, key);
    vec_push(&t->args, value);
    return t;
}

Ty* ty_set(Ty* elem) {
    Ty* t = ty_new();
    t->kind = str_cstr("set");
    vec_push(&t->args, elem);
    return t;
}

Ty* ty_optional(Ty* inner) {
    Ty* t = ty_new();
    t->kind = str_cstr("optional");
    vec_push(&t->args, inner);
    return t;
}

Ty* ty_tuple(Ty** types, size_t ntypes, Str* labels, size_t nlabels) {
    Ty* t = ty_new();
    size_t i;
    t->kind = str_cstr("tuple");
    ty_push_args(t, types, ntypes);
    for (i = 0; i < nlabels; i++) vec_push(&t->labels, labels[i]);
    return t;
}

Ty* ty_func(Ty** params, size_t nparams, Ty* ret) {
    Ty* t = ty_new();
    size_t i;
    t->kind = str_cstr("func");
    for (i = 0; i < nparams; i++) vec_push(&t->params, params[i]);
    t->ret = ret;
    return t;
}

Ty* ty_range(Ty* elem) {
    Ty* t = ty_new();
    t->kind = str_cstr("range");
    vec_push(&t->args, elem);
    return t;
}

static Ty* ty_arg(Ty* ty, size_t i) {
    if (ty == NULL || i >= ty->args.len) {
        die(0, 0, "internal: missing type argument");
    }
    return ty->args.data[i];
}

Ty* ty_elem(Ty* ty) { return ty_arg(ty, 0); }
Ty* ty_dict_key(Ty* ty) { return ty_arg(ty, 0); }
Ty* ty_value(Ty* ty) { return ty_arg(ty, 1); }
Ty* ty_inner(Ty* ty) { return ty_arg(ty, 0); }
Ty* ty_ret(Ty* ty) {
    if (ty == NULL || ty->ret == NULL) die(0, 0, "internal: missing return type");
    return ty->ret;
}
TyVec ty_params(Ty* ty) { return ty->params; }

int ty_is_optional(Ty* ty) { return ty != NULL && str_eq_cstr(ty->kind, "optional"); }
int ty_is_void(Ty* ty) { return ty != NULL && str_eq_cstr(ty->kind, "void"); }
int ty_is_named(Ty* ty) { return ty != NULL && str_eq_cstr(ty->kind, "named"); }

int ty_is_int(Ty* ty) {
    size_t i;
    if (ty == NULL) return 0;
    for (i = 0; i < ARRAY_LEN(INT_KINDS); i++) {
        if (str_eq_cstr(ty->kind, INT_KINDS[i])) return 1;
    }
    return 0;
}

int ty_is_float(Ty* ty) {
    size_t i;
    if (ty == NULL) return 0;
    for (i = 0; i < ARRAY_LEN(FLOAT_KINDS); i++) {
        if (str_eq_cstr(ty->kind, FLOAT_KINDS[i])) return 1;
    }
    return 0;
}

int ty_is(Ty* ty, const char* kind) {
    return ty != NULL && str_eq_cstr(ty->kind, kind);
}

/* Port of `ty_to_str`: exact reference rendering (the dump escapes the result). */
static void ty_to_str_into(Buf* b, Ty* ty) {
    size_t i;
    if (ty == NULL) {
        buf_puts(b, "unknown");
        return;
    }
    for (i = 0; i < ARRAY_LEN(NIM_PRIM_KINDS); i++) {
        if (str_eq_cstr(ty->kind, NIM_PRIM_KINDS[i])) {
            buf_put_str(b, ty->kind);
            return;
        }
    }
    if (str_eq_cstr(ty->kind, "array")) {
        buf_putc(b, '[');
        ty_to_str_into(b, ty_elem(ty));
        buf_putc(b, ']');
        return;
    }
    if (str_eq_cstr(ty->kind, "dict")) {
        buf_putc(b, '[');
        ty_to_str_into(b, ty_dict_key(ty));
        buf_puts(b, ": ");
        ty_to_str_into(b, ty_value(ty));
        buf_putc(b, ']');
        return;
    }
    if (str_eq_cstr(ty->kind, "set")) {
        buf_puts(b, "Set<");
        ty_to_str_into(b, ty_elem(ty));
        buf_putc(b, '>');
        return;
    }
    if (str_eq_cstr(ty->kind, "optional")) {
        ty_to_str_into(b, ty_inner(ty));
        buf_putc(b, '?');
        return;
    }
    if (str_eq_cstr(ty->kind, "tuple")) {
        size_t n;
        buf_putc(b, '(');
        if (ty->labels.len > 0) {
            n = ty->labels.len < ty->args.len ? ty->labels.len : ty->args.len;
            for (i = 0; i < n; i++) {
                if (i > 0) buf_puts(b, ", ");
                buf_put_str(b, ty->labels.data[i]);
                buf_puts(b, ": ");
                ty_to_str_into(b, ty->args.data[i]);
            }
        } else {
            for (i = 0; i < ty->args.len; i++) {
                if (i > 0) buf_puts(b, ", ");
                ty_to_str_into(b, ty->args.data[i]);
            }
        }
        buf_putc(b, ')');
        return;
    }
    if (str_eq_cstr(ty->kind, "func")) {
        buf_putc(b, '(');
        for (i = 0; i < ty->params.len; i++) {
            if (i > 0) buf_puts(b, ", ");
            ty_to_str_into(b, ty->params.data[i]);
        }
        buf_puts(b, ") -> ");
        ty_to_str_into(b, ty->ret);
        return;
    }
    if (str_eq_cstr(ty->kind, "named")) {
        if (ty->args.len == 0) {
            buf_put_str(b, ty->name);
            return;
        }
        buf_put_str(b, ty->name);
        buf_putc(b, '<');
        for (i = 0; i < ty->args.len; i++) {
            if (i > 0) buf_puts(b, ", ");
            ty_to_str_into(b, ty->args.data[i]);
        }
        buf_putc(b, '>');
        return;
    }
    if (str_eq_cstr(ty->kind, "generic")) {
        buf_put_str(b, ty->name);
        return;
    }
    if (str_eq_cstr(ty->kind, "range")) {
        buf_puts(b, "Range<");
        ty_to_str_into(b, ty_elem(ty));
        buf_putc(b, '>');
        return;
    }
    buf_put_str(b, ty->kind);
}

Str ty_to_str(Ty* ty) {
    Buf b;
    buf_init(&b);
    ty_to_str_into(&b, ty);
    return buf_str(&b);
}

Str ty_key(Ty* ty) { return ty_to_str(ty); }

Ty* unwrap_optional(Ty* ty) { return ty_is_optional(ty) ? ty_inner(ty) : ty; }

Ty* make_optional(Ty* ty) {
    return ty_is_optional(ty) ? ty : ty_optional(ty);
}

/* Copy of a one-argument container with substituted element (reference keeps
 * `labels`).  Used by `substitute` for array/optional/set/range. */
static Ty* ty_same_kind(Ty* ty, Ty* elem) {
    Ty* t = ty_new();
    size_t i;
    t->kind = ty->kind;
    vec_push(&t->args, elem);
    for (i = 0; i < ty->labels.len; i++) vec_push(&t->labels, ty->labels.data[i]);
    return t;
}

Ty* substitute(Ty* ty, StrMap* mapping) {
    size_t i;
    if (ty == NULL) return UNKNOWN;
    if (str_eq_cstr(ty->kind, "generic")) {
        Ty* mapped = map_get(mapping, ty->name);
        return mapped != NULL ? mapped : ty;
    }
    if (str_eq_cstr(ty->kind, "array") || str_eq_cstr(ty->kind, "optional") ||
        str_eq_cstr(ty->kind, "set") || str_eq_cstr(ty->kind, "range")) {
        return ty_same_kind(ty, substitute(ty_elem(ty), mapping));
    }
    if (str_eq_cstr(ty->kind, "dict")) {
        return ty_dict(substitute(ty_dict_key(ty), mapping),
                       substitute(ty_value(ty), mapping));
    }
    if (str_eq_cstr(ty->kind, "named")) {
        Ty** args;
        if (ty->args.len == 0) return ty;
        args = aalloc(ty->args.len * sizeof *args);
        for (i = 0; i < ty->args.len; i++) {
            args[i] = substitute(ty->args.data[i], mapping);
        }
        return ty_named(ty->name, args, ty->args.len);
    }
    if (str_eq_cstr(ty->kind, "tuple")) {
        Ty** types = aalloc((ty->args.len ? ty->args.len : 1) * sizeof *types);
        for (i = 0; i < ty->args.len; i++) {
            types[i] = substitute(ty->args.data[i], mapping);
        }
        return ty_tuple(types, ty->args.len, ty->labels.data, ty->labels.len);
    }
    if (str_eq_cstr(ty->kind, "func")) {
        Ty** params = aalloc((ty->params.len ? ty->params.len : 1) * sizeof *params);
        for (i = 0; i < ty->params.len; i++) {
            params[i] = substitute(ty->params.data[i], mapping);
        }
        return ty_func(params, ty->params.len, substitute(ty->ret, mapping));
    }
    return ty;
}

static int ty_structural_equal(Ty* a, Ty* b) {
    size_t i;
    if (a == b) return 1;
    if (a == NULL || b == NULL) return 0;
    if (!str_eq(a->kind, b->kind) || !str_eq(a->name, b->name)) return 0;
    if (a->labels.len != b->labels.len) return 0;
    for (i = 0; i < a->labels.len; i++) {
        if (!str_eq(a->labels.data[i], b->labels.data[i])) return 0;
    }
    if (str_eq_cstr(a->kind, "func")) {
        if (a->params.len != b->params.len) return 0;
        for (i = 0; i < a->params.len; i++) {
            if (!ty_structural_equal(a->params.data[i], b->params.data[i]))
                return 0;
        }
        return ty_structural_equal(a->ret, b->ret);
    }
    if (a->args.len != b->args.len) return 0;
    for (i = 0; i < a->args.len; i++) {
        if (!ty_structural_equal(a->args.data[i], b->args.data[i])) return 0;
    }
    return 1;
}

int types_equal(Ty* a, Ty* b) {
    if (a == NULL || b == NULL) return 0;
    if (str_eq_cstr(a->kind, "unknown") || str_eq_cstr(b->kind, "unknown"))
        return 1;
    return ty_structural_equal(a, b);
}

/* ------------------------------------------------------------------------- */
/* AST access helpers                                                        */
/* ------------------------------------------------------------------------- */
/* The AST API exposes named getters for `int`/`bool`/`Node`/`NodeVec` fields
 * only; the registry also needs the declaration header lists, the generic
 * parameter tuples and the optional strings.  Those are always the first slot
 * of their shape on the kinds that have them (see the schema table in ast.c),
 * so they are read from the generic Node arrays.  `node_new` initializes every
 * slot, so reading a slot on a kind without that field yields an empty
 * vector/NULL, exactly like the reference implementation's `getattr(..., default)`. */

static StrVec* decl_modifiers(Node* n) { return &n->slists[0]; }
static StrVec* decl_attributes(Node* n) { return &n->slists[1]; }
static TupleVec* decl_generic_params(Node* n) { return &n->tlists[0]; }
static Str param_label(Node* n) { return n->optstrs[0]; }
static Str func_fixity(Node* n) { return n->optstrs[0]; }
static Str init_failable_mode(Node* n) { return n->optstrs[0]; }
static Str accessor_kind(Node* n) { return n->strs[0]; }
static TupleVec* string_lit_parts(Node* n) { return &n->tlists[0]; }
static TupleVec* tuple_type_elements(Node* n) { return &n->tlists[0]; }

/* reference `getattr(decl, "members", [])`. */
static NodeVec* decl_members(Node* n) {
    static NodeVec empty;
    switch (n->kind) {
    case NK_STRUCT_DECL:
    case NK_CLASS_DECL:
    case NK_ENUM_DECL:
    case NK_PROTOCOL_DECL:
    case NK_EXTENSION_DECL:
        return node_get_nodes(n, "members");
    default:
        vec_init(&empty);
        return &empty;
    }
}

/* reference `getattr(decl, "conformances", [])` (nodes at parse time). */
static NodeVec* decl_conformances(Node* n) {
    static NodeVec empty;
    switch (n->kind) {
    case NK_STRUCT_DECL:
    case NK_CLASS_DECL:
    case NK_ENUM_DECL:
    case NK_EXTENSION_DECL:
        return node_get_nodes(n, "conformances");
    default:
        vec_init(&empty);
        return &empty;
    }
}

/* the reference implementation's `isinstance(t, A.NamedType)` filter when collecting conformances. */
static void append_named_conformances(StrVec* out, NodeVec* nodes) {
    size_t i;
    for (i = 0; i < nodes->len; i++) {
        Node* t = nodes->data[i];
        if (t->kind == NK_NAMED_TYPE) {
            vec_push(out, node_get_str(t, "name"));
        }
    }
}

static int modifiers_have(StrVec* mods, const char* name) {
    return strvec_contains(mods, name);
}

/* reference `sorted(mods & UNSUPPORTED_PROPERTY_MODIFIERS)[0]`; returns 0 when
 * empty.  UNSUPPORTED_PROPERTY_MODIFIERS is {"lazy"}. */
static int first_unsupported_modifier(StrVec* mods, Str* out) {
    if (strvec_contains(mods, "lazy")) {
        *out = str_cstr("lazy");
        return 1;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Model constructors                                                        */
/* ------------------------------------------------------------------------- */

static FieldInfo* field_info_new(void) {
    FieldInfo* f = zalloc(sizeof *f);
    f->ty = UNKNOWN;
    return f;
}

static ComputedProp* computed_prop_new(void) {
    ComputedProp* c = zalloc(sizeof *c);
    c->ty = UNKNOWN;
    return c;
}

static SubscriptInfo* subscript_info_new(void) {
    SubscriptInfo* s = zalloc(sizeof *s);
    s->ret = UNKNOWN;
    s->nim_get = str_make(NULL, 0);
    s->nim_set = str_make(NULL, 0);
    return s;
}

static FuncInfo* func_info_new(void) {
    FuncInfo* f = zalloc(sizeof *f);
    f->ret = VOID;
    f->failable_mode = str_make(NULL, 0);
    f->operator_fixity = str_make(NULL, 0);
    f->generic_env = map_new();
    return f;
}

static EnumCaseInfo* enum_case_info_new(void) {
    return zalloc(sizeof(EnumCaseInfo));
}

static TypeInfo* type_info_new(void) {
    TypeInfo* t = zalloc(sizeof *t);
    t->kind = str_cstr("struct");
    t->methods = map_new();
    t->computed = map_new();
    t->static_funcs = map_new();
    t->static_vars = map_new();
    t->nested = map_new();
    t->raw_type = NULL;
    t->superclass_name = str_make(NULL, 0);
    return t;
}

static ExtensionInfo* extension_info_new(void) {
    ExtensionInfo* e = zalloc(sizeof *e);
    e->methods = map_new();
    e->static_funcs = map_new();
    e->computed = map_new();
    return e;
}

/* ------------------------------------------------------------------------- */
/* Registry construction                                                     */
/* ------------------------------------------------------------------------- */

static Registry* registry_new(Node* module, const char* filename) {
    Registry* reg = zalloc(sizeof *reg);
    reg->module = module;
    reg->filename = str_cstr(filename);
    reg->types = map_new();
    reg->aliases = map_new();
    reg->global_funcs = map_new();
    reg->operators = map_new();
    reg->global_vars = map_new();
    reg->extensions = map_new();
    reg->protocols = map_new();
    reg->main_type = str_make(NULL, 0);
    return reg;
}
/* ------------------------------------------------------------------------- */
/* Diagnostics                                                               */
/* ------------------------------------------------------------------------- */

void registry_error(Registry* reg, Str msg, Node* node) {
    (void)reg;
    if (node != NULL) die(node->line, node->col, str_z(msg));
    die(0, 0, str_z(msg));
}

static const char* const ALLOWED_ATTRIBUTES[] = {
    "main",          "discardableResult", "inlinable", "inline",
    "usableFromInline", "nonobjc",        "objc",      "available",
    "escaping",      "autoclosure",       "testable",  "frozen",
};

static const char* const BUILTIN_CONFORMANCES[] = {
    "Equatable", "Comparable", "Hashable", "CustomStringConvertible",
    "CaseIterable", "Error", "AnyObject",
};

static const char* const RESERVED_TYPE_NAMES[] = {
    "Option",   "Table",     "TableRef",  "HashSet",   "HashSetRef",
    "seq",      "array",     "string",    "int",       "float",
    "bool",     "char",      "Result",    "SomeInteger", "SomeFloat",
    "RootObj",  "CatchableError", "Defect", "SortOrder", "Slice",
    "OpenArray", "untyped",  "typed",
};

void registry_validate_attributes(Registry* reg, Node* node) {
    StrVec* attrs = decl_attributes(node);
    size_t i;
    for (i = 0; i < attrs->len; i++) {
        Str attr = attrs->data[i];
        size_t dot = 0;
        Str base;
        Buf b;
        while (dot < attr.len && attr.data[dot] != '.') dot++;
        base = str_slice(attr, 0, dot);
        if (str_in_list(str_z(base), ALLOWED_ATTRIBUTES,
                        ARRAY_LEN(ALLOWED_ATTRIBUTES))) {
            continue;
        }
        buf_init(&b);
        buf_puts(&b, "attribute '@");
        buf_put_str(&b, attr);
        buf_puts(&b,
                 "' is not supported by Swim (property wrappers and custom "
                 "attributes have no semantics)");
        registry_error(reg, buf_str(&b), node);
    }
}

void registry_validate_conformance(Registry* reg, Str name, Node* node) {
    TypeInfo* info = map_get(reg->types, name);
    Buf b;
    if (info != NULL) {
        if (!str_eq_cstr(info->kind, "protocol")) {
            buf_init(&b);
            buf_puts(&b, "'");
            buf_put_str(&b, name);
            buf_puts(&b, "' is a ");
            buf_put_str(&b, info->kind);
            buf_puts(&b, ", not a protocol");
            registry_error(reg, buf_str(&b), node);
        }
        return;
    }
    if (str_in_list(str_z(name), BUILTIN_CONFORMANCES,
                    ARRAY_LEN(BUILTIN_CONFORMANCES))) {
        return;
    }
    buf_init(&b);
    buf_puts(&b, "unknown protocol '");
    buf_put_str(&b, name);
    buf_puts(&b,
             "'; Swim supports user-declared protocols and Equatable, "
             "Comparable, Hashable, CustomStringConvertible, CaseIterable, "
             "Error");
    registry_error(reg, buf_str(&b), node);
}

/* ------------------------------------------------------------------------- */
/* TypeInfo helpers                                                          */
/* ------------------------------------------------------------------------- */

int type_info_is_generic(TypeInfo* info) {
    return info != NULL && info->generic_params.len > 0;
}

static void put_generic_env(StrMap* out, TupleVec* generic_params) {
    size_t i;
    for (i = 0; i < generic_params->len; i++) {
        Str name = generic_params->data[i].e[0].s;
        map_put(out, name, ty_generic(name));
    }
}

StrMap* type_info_generic_env(TypeInfo* info) {
    StrMap* out = map_new();
    if (info != NULL) put_generic_env(out, &info->generic_params);
    return out;
}

FieldInfo* type_info_field(TypeInfo* info, Str name) {
    size_t i;
    if (info == NULL) return NULL;
    for (i = 0; i < info->fields.len; i++) {
        if (str_eq(info->fields.data[i]->name, name)) return info->fields.data[i];
    }
    return NULL;
}

FuncVec type_info_method(TypeInfo* info, Str name) {
    FuncVec empty;
    vec_init(&empty);
    if (info == NULL) return empty;
    return funcvec_of(map_get(info->methods, name));
}

EnumCaseInfo* type_info_enum_case(TypeInfo* info, Str name) {
    size_t i;
    if (info == NULL) return NULL;
    for (i = 0; i < info->enum_cases.len; i++) {
        if (str_eq(info->enum_cases.data[i]->name, name))
            return info->enum_cases.data[i];
    }
    return NULL;
}

int field_info_is_observed(FieldInfo* f) {
    return f != NULL && f->observers.len > 0;
}

int subscript_info_has_setter(SubscriptInfo* si) {
    size_t i;
    if (si == NULL) return 0;
    for (i = 0; i < si->accessors.len; i++) {
        if (str_eq_cstr(accessor_kind(si->accessors.data[i]), "set")) return 1;
    }
    return 0;
}

TypeInfoVec type_info_ancestors(TypeInfo* info) {
    TypeInfoVec out;
    TypeInfo* cur = info;
    vec_init(&out);
    while (cur != NULL) {
        vec_push(&out, cur);
        cur = cur->superclass;
    }
    return out;
}

static void collect_all_conformances(TypeInfo* info, StrVec* out) {
    size_t i;
    if (info == NULL) return;
    for (i = 0; i < info->conformances.len; i++) {
        if (!strvec_contains_str(out, info->conformances.data[i])) {
            vec_push(out, info->conformances.data[i]);
        }
    }
    collect_all_conformances(info->superclass, out);
}

StrVec type_info_all_conformances(TypeInfo* info) {
    StrVec out;
    vec_init(&out);
    collect_all_conformances(info, &out);
    return out;
}

/* ------------------------------------------------------------------------- */
/* Registry building (pass 0..3 of `_build`)                                 */
/* ------------------------------------------------------------------------- */

static void registry_register_type_decls(Registry* reg, NodeVec* decls,
                                         TypeInfo* parent);
static TypeInfo* registry_add_type(Registry* reg, Str name, Str kind,
                                   Node* decl, TypeInfo* parent, Str leaf);
static void registry_fill_type(Registry* reg, TypeInfo* info, Node* decl);
static void registry_add_member(Registry* reg, TypeInfo* info, Node* member,
                                StrMap* env);
static void registry_fill_enum(Registry* reg, TypeInfo* info, Node* decl,
                               StrMap* env);
static void registry_collect_member_aliases(Registry* reg, NodeVec* members,
                                            StrMap* env);
static Str registry_relative_type_name(Registry* reg, Str name, TypeInfo* info);
static StrMap* registry_nested_type_env(Registry* reg, TypeInfo* info);
static TyVec registry_param_types(Registry* reg, NodeVec* params, StrMap* env);
static FuncInfo* registry_func_info(Registry* reg, Node* decl, TypeInfo* owner,
                                    StrMap* env);
static void registry_resolve_inheritance(Registry* reg, TypeInfo* info);
static void registry_add_extension(Registry* reg, Node* decl);

static TypeInfoVec map_type_values(StrMap* m) {
    TypeInfoVec out;
    size_t i;
    vec_init(&out);
    for (i = 0; i < map_len(m); i++) {
        vec_push(&out, map_get(m, map_key_at(m, i)));
    }
    return out;
}

/* the reference implementation's `list(self.types.values())`; the pass-2/pass-3 snapshots mean a map
 * that grows during filling cannot invalidate the iteration. */
static void registry_build(Registry* reg) {
    NodeVec* decls = node_get_nodes(reg->module, "decls");
    TypeInfoVec values;
    size_t i;

    /* Pass 0: reject attributes that would be silently ignored. */
    for (i = 0; i < decls->len; i++) {
        registry_validate_attributes(reg, decls->data[i]);
    }
    /* Pass 1: create TypeInfos (recursively for nested types) and aliases. */
    registry_register_type_decls(reg, decls, NULL);
    /* Pass 2: fill in members. */
    values = map_type_values(reg->types);
    for (i = 0; i < values.len; i++) {
        TypeInfo* info = values.data[i];
        if (str_eq_cstr(info->kind, "struct") ||
            str_eq_cstr(info->kind, "class") ||
            str_eq_cstr(info->kind, "enum") ||
            str_eq_cstr(info->kind, "protocol")) {
            registry_fill_type(reg, info, info->decl);
        }
    }
    for (i = 0; i < decls->len; i++) {
        Node* decl = decls->data[i];
        if (decl->kind == NK_EXTENSION_DECL) {
            registry_add_extension(reg, decl);
        } else if (decl->kind == NK_FUNC_DECL) {
            FuncInfo* fi = registry_func_info(reg, decl, NULL, NULL);
            vec_push(map_funcvec(reg->global_funcs, fi->name), fi);
            if (fi->is_operator) {
                Str key = str_concat(
                    str_concat(ty_str_or(fi->operator_fixity, "infix"),
                               str_cstr(" ")),
                    fi->name);
                vec_push(map_funcvec(reg->operators, key), fi);
            }
        } else if (decl->kind == NK_VAR_DECL) {
            StrVec* gmods = decl_modifiers(decl);
            if (modifiers_have(gmods, "weak") || modifiers_have(gmods, "unowned")) {
                registry_error(
                    reg,
                    str_cstr("'weak'/'unowned' are only supported on stored "
                             "properties of classes"),
                    decl);
            }
            map_put(reg->global_vars, node_get_str(decl, "name"), decl);
        }
    }
    /* Pass 3: resolve superclass / conformances / extensions superclass. */
    values = map_type_values(reg->types);
    for (i = 0; i < values.len; i++) {
        registry_resolve_inheritance(reg, values.data[i]);
    }
    /* detect @main (top level only) */
    for (i = 0; i < decls->len; i++) {
        Node* decl = decls->data[i];
        if (decl->kind == NK_STRUCT_DECL &&
            strvec_contains(decl_attributes(decl), "main")) {
            reg->main_type = node_get_str(decl, "name");
        }
    }
}

static void registry_register_type_decls(Registry* reg, NodeVec* decls,
                                         TypeInfo* parent) {
    size_t i;
    for (i = 0; i < decls->len; i++) {
        Node* decl = decls->data[i];
        Str kind = str_make(NULL, 0);
        Str leaf = str_make(NULL, 0);
        if (decl->kind == NK_STRUCT_DECL) {
            kind = str_cstr("struct");
            leaf = node_get_str(decl, "name");
        } else if (decl->kind == NK_CLASS_DECL) {
            kind = str_cstr("class");
            leaf = node_get_str(decl, "name");
        } else if (decl->kind == NK_ENUM_DECL) {
            kind = str_cstr("enum");
            leaf = node_get_str(decl, "name");
        } else if (decl->kind == NK_PROTOCOL_DECL) {
            kind = str_cstr("protocol");
            leaf = node_get_str(decl, "name");
        }
        if (kind.data != NULL) {
            Str name = leaf;
            TypeInfo* info;
            if (parent != NULL) {
                name = str_concat(str_concat(parent->name, str_cstr(".")), leaf);
            }
            info = registry_add_type(reg, name, kind, decl, parent, leaf);
            if (str_eq_cstr(kind, "protocol")) {
                map_put(reg->protocols, name, info);
            }
            registry_register_type_decls(reg, decl_members(decl), info);
        } else if (decl->kind == NK_TYPE_ALIAS_DECL && parent == NULL) {
            map_put(reg->aliases, node_get_str(decl, "name"), decl);
        }
    }
}

static TypeInfo* registry_add_type(Registry* reg, Str name, Str kind,
                                   Node* decl, TypeInfo* parent, Str leaf) {
    Str nim_name;
    TypeInfo* info;
    if (parent != NULL) {
        nim_name = str_concat(str_concat(parent->nim_name, str_cstr("_")), leaf);
    } else {
        nim_name = leaf;
        if (str_in_list(str_z(leaf), RESERVED_TYPE_NAMES,
                        ARRAY_LEN(RESERVED_TYPE_NAMES))) {
            nim_name = str_concat(str_cstr("Swim"), leaf);
        }
    }
    info = type_info_new();
    info->kind = kind;
    info->name = name;
    info->nim_name = nim_name;
    info->generic_params = *decl_generic_params(decl);
    info->decl = decl;
    info->parent = parent;
    map_put(reg->types, name, info);
    if (parent != NULL) {
        map_put(parent->nested, leaf, info);
    }
    return info;
}

static void registry_fill_type(Registry* reg, TypeInfo* info, Node* decl) {
    StrMap* env = type_info_generic_env(info);
    StrMap* nested = registry_nested_type_env(reg, info);
    NodeVec* members;
    StrVec relative;
    size_t i;

    for (i = 0; i < map_len(nested); i++) {
        map_put(env, map_key_at(nested, i), map_value_at(nested, i));
    }
    members = decl_members(decl);
    registry_collect_member_aliases(reg, members, env);
    if (decl->kind == NK_ENUM_DECL) {
        registry_fill_enum(reg, info, decl, env);
    }
    if (decl->kind == NK_CLASS_DECL) {
        Node* sup = node_get_node(decl, "superclass");
        if (sup != NULL) {
            Str sup_name = node_get_str(sup, "name");
            /* Heuristic: if the name is a protocol, treat as conformance. */
            if (map_has(reg->protocols, sup_name)) {
                vec_push(&info->conformances, sup_name);
            } else {
                info->superclass_name = sup_name;
            }
        }
        append_named_conformances(&info->conformances,
                                  node_get_nodes(decl, "conformances"));
    } else {
        append_named_conformances(&info->conformances, decl_conformances(decl));
    }
    vec_init(&relative);
    for (i = 0; i < info->conformances.len; i++) {
        vec_push(&relative,
                 registry_relative_type_name(reg, info->conformances.data[i],
                                             info));
    }
    info->conformances = relative;
    for (i = 0; i < info->conformances.len; i++) {
        registry_validate_conformance(reg, info->conformances.data[i], decl);
    }
    if (str_eq_cstr(info->kind, "protocol")) {
        NodeVec* inherits = node_get_nodes(decl, "inherits");
        for (i = 0; i < inherits->len; i++) {
            Node* inherited = inherits->data[i];
            if (inherited->kind == NK_NAMED_TYPE) {
                registry_validate_conformance(
                    reg, node_get_str(inherited, "name"), decl);
            }
        }
    }
    for (i = 0; i < members->len; i++) {
        registry_add_member(reg, info, members->data[i], env);
    }
}

/* the reference implementation's `weak_kind != None`; returns the kind (NULL data = none). */
static Str registry_validate_weak_property(Registry* reg, Node* member,
                                           TypeInfo* info, StrMap* env,
                                           StrVec* mods, int is_static) {
    Str weak_kind = str_make(NULL, 0);
    Ty* ty;
    Ty* base;
    TypeInfo* target;
    (void)info;
    if (modifiers_have(mods, "weak")) {
        weak_kind = str_cstr("weak");
    } else if (modifiers_have(mods, "unowned")) {
        weak_kind = str_cstr("unowned");
    }
    if (weak_kind.data == NULL) return weak_kind;
    if (is_static) {
        Buf b;
        buf_init(&b);
        buf_puts(&b, "'");
        buf_put_str(&b, weak_kind);
        buf_puts(&b, "' cannot be applied to a static property");
        registry_error(reg, buf_str(&b), member);
    }
    if (node_get_bool(member, "is_let")) {
        Buf b;
        buf_init(&b);
        buf_puts(&b, "a '");
        buf_put_str(&b, weak_kind);
        buf_puts(&b, "' property must be a 'var'");
        registry_error(reg, buf_str(&b), member);
    }
    if (node_get_nodes(member, "accessors")->len > 0) {
        Buf b;
        buf_init(&b);
        buf_puts(&b, "'");
        buf_put_str(&b, weak_kind);
        buf_puts(&b,
                 "' requires a stored property (get/set accessors and "
                 "property observers are not supported on weak/unowned "
                 "properties yet)");
        registry_error(reg, buf_str(&b), member);
    }
    {
        Node* ty_node = node_get_node(member, "ty");
        ty = ty_node != NULL ? registry_resolve_type(reg, ty_node, env) : UNKNOWN;
    }
    base = ty_is_optional(ty) ? ty_inner(ty) : ty;
    target = registry_type_info(reg, base);
    if (target == NULL || !str_eq_cstr(target->kind, "class")) {
        Buf b;
        buf_init(&b);
        buf_puts(&b, "'");
        buf_put_str(&b, weak_kind);
        buf_puts(&b, "' properties must have a class type");
        registry_error(reg, buf_str(&b), member);
    }
    if (str_eq_cstr(weak_kind, "weak") && !ty_is_optional(ty)) {
        registry_error(reg, str_cstr("a 'weak' property must be optional"),
                       member);
    }
    return weak_kind;
}

static void registry_add_member(Registry* reg, TypeInfo* info, Node* member,
                                StrMap* env) {
    StrVec* mods;
    int is_static;
    Str weak_kind = str_make(NULL, 0);
    Str bad = str_make(NULL, 0);

    registry_validate_attributes(reg, member);
    mods = decl_modifiers(member);
    if (member->kind == NK_DEINIT_DECL) {
        if (!str_eq_cstr(info->kind, "class")) {
            registry_error(reg,
                           str_cstr("deinit is only allowed in classes (ARC "
                                    "releases value types automatically)"),
                           member);
        }
        if (info->deinit != NULL) {
            registry_error(reg, str_cstr("a class may declare at most one deinit"),
                           member);
        }
        info->deinit = member;
        return;
    }
    if ((member->kind == NK_VAR_DECL || member->kind == NK_SUBSCRIPT_DECL) &&
        first_unsupported_modifier(mods, &bad)) {
        Buf b;
        buf_init(&b);
        buf_puts(&b, "'");
        buf_put_str(&b, bad);
        buf_puts(&b, "' properties are not supported by Swim yet");
        registry_error(reg, buf_str(&b), member);
    }
    is_static = modifiers_have(mods, "static") || modifiers_have(mods, "class");
    if (member->kind == NK_VAR_DECL) {
        NodeVec* decl_accessors = node_get_nodes(member, "accessors");
        NodeVec observers;
        NodeVec accessors;
        size_t i;
        weak_kind = registry_validate_weak_property(reg, member, info, env, mods,
                                                    is_static);
        vec_init(&observers);
        vec_init(&accessors);
        for (i = 0; i < decl_accessors->len; i++) {
            Node* accessor = decl_accessors->data[i];
            Str kind = accessor_kind(accessor);
            if (str_eq_cstr(kind, "willSet") || str_eq_cstr(kind, "didSet")) {
                vec_push(&observers, accessor);
            }
            if (str_eq_cstr(kind, "get") || str_eq_cstr(kind, "set")) {
                vec_push(&accessors, accessor);
            }
        }
        if (observers.len > 0) {
            Ty* ty;
            FieldInfo* fi;
            Node* ty_node;
            if (node_get_bool(member, "is_let")) {
                registry_error(reg,
                               str_cstr("a 'let' constant cannot have property "
                                        "observers (willSet/didSet)"),
                               member);
            }
            if (accessors.len > 0) {
                registry_error(reg,
                               str_cstr("a property cannot have both get/set "
                                        "accessors and willSet/didSet "
                                        "observers"),
                               member);
            }
            if (is_static) {
                registry_error(
                    reg,
                    str_cstr("property observers on static properties are not "
                             "supported by Swim yet"),
                    member);
            }
            ty_node = node_get_node(member, "ty");
            ty = ty_node != NULL ? registry_resolve_type(reg, ty_node, env)
                                 : UNKNOWN;
            fi = field_info_new();
            fi->name = node_get_str(member, "name");
            fi->ty = ty;
            fi->is_let = node_get_bool(member, "is_let");
            fi->default_expr = node_get_node(member, "init");
            fi->owner = info;
            fi->order = (int)info->fields.len;
            fi->is_static = 0;
            fi->line = member->line;
            fi->observers = observers;
            vec_push(&info->fields, fi);
        } else if (decl_accessors->len > 0) {
            ComputedProp* cp = computed_prop_new();
            Node* ty_node;
            cp->name = node_get_str(member, "name");
            cp->ty = UNKNOWN;
            cp->owner = info;
            cp->accessors = *decl_accessors;
            cp->is_static = is_static;
            cp->decl = member;
            ty_node = node_get_node(member, "ty");
            if (ty_node != NULL) {
                cp->ty = registry_resolve_type(reg, ty_node, env);
            }
            if (is_static) {
                StaticVarInfo* sv = zalloc(sizeof *sv);
                sv->is_computed = 1;
                sv->ty = cp->ty;
                sv->computed = cp;
                map_put(info->static_vars, cp->name, sv);
            } else {
                map_put(info->computed, cp->name, cp);
            }
        } else {
            FieldInfo* fi = field_info_new();
            Node* ty_node = node_get_node(member, "ty");
            fi->name = node_get_str(member, "name");
            fi->ty = ty_node != NULL ? registry_resolve_type(reg, ty_node, env)
                                     : UNKNOWN;
            fi->is_let = node_get_bool(member, "is_let");
            fi->default_expr = node_get_node(member, "init");
            fi->owner = info;
            fi->order = (int)info->fields.len;
            fi->is_static = is_static;
            fi->line = member->line;
            fi->weak = str_eq_cstr(weak_kind, "weak");
            fi->unowned = str_eq_cstr(weak_kind, "unowned");
            if (is_static) {
                StaticVarInfo* sv = zalloc(sizeof *sv);
                sv->is_computed = 0;
                sv->ty = fi->ty;
                sv->field = fi;
                map_put(info->static_vars, fi->name, sv);
            } else {
                vec_push(&info->fields, fi);
            }
        }
    } else if (member->kind == NK_SUBSCRIPT_DECL) {
        NodeVec* decl_accessors = node_get_nodes(member, "accessors");
        SubscriptInfo* si;
        if (decl_accessors->len == 0) {
            registry_error(reg, str_cstr("expected subscript accessors"), member);
        }
        si = subscript_info_new();
        si->params = *node_get_nodes(member, "params");
        si->param_types = registry_param_types(reg, &si->params, env);
        si->ret = registry_resolve_type(reg, node_get_node(member, "ret"), env);
        si->accessors = *decl_accessors;
        si->owner = info;
        si->is_static = is_static;
        si->decl = member;
        vec_push(&info->subscripts, si);
    } else if (member->kind == NK_FUNC_DECL) {
        FuncInfo* fi = registry_func_info(reg, member, info, env);
        if (fi->is_operator) {
            Str key = str_concat(
                str_concat(ty_str_or(fi->operator_fixity, "infix"),
                           str_cstr(" ")),
                fi->name);
            is_static = 1;
            vec_push(map_funcvec(reg->operators, key), fi);
        }
        fi->is_static = is_static;
        fi->is_mutating = modifiers_have(mods, "mutating");
        fi->is_method = str_eq_cstr(info->kind, "protocol") ? 0 : !is_static;
        if (is_static) {
            vec_push(map_funcvec(info->static_funcs, fi->name), fi);
        } else {
            vec_push(map_funcvec(info->methods, fi->name), fi);
        }
    } else if (member->kind == NK_INIT_DECL) {
        FuncInfo* fi = func_info_new();
        fi->name = str_cstr("init");
        fi->params = *node_get_nodes(member, "params");
        fi->param_types = registry_param_types(reg, &fi->params, env);
        fi->body = *node_get_nodes(member, "body");
        fi->owner = info;
        fi->is_init = 1;
        fi->failable = node_get_bool(member, "failable");
        fi->failable_mode = init_failable_mode(member);
        fi->decl = member;
        fi->generic_env = env;
        fi->line = member->line;
        if (type_info_is_generic(info)) {
            Ty** args = aalloc((map_len(env) ? map_len(env) : 1) * sizeof *args);
            size_t i;
            for (i = 0; i < map_len(env); i++) {
                args[i] = map_value_at(env, i);
            }
            fi->ret = ty_named(info->name, args, map_len(env));
        } else {
            fi->ret = ty_named0(info->name);
        }
        vec_push(&info->inits, fi);
    } else if (member->kind == NK_ENUM_CASE) {
        /* enum cases live in `EnumDecl.cases`, not in `members` */
    } else if (member->kind == NK_TYPE_ALIAS_DECL) {
        Str key = str_concat(str_concat(info->name, str_cstr(".")),
                             node_get_str(member, "name"));
        map_put(reg->aliases, key, member);
    }
}

/* the reference implementation's `int(text.replace("_", ""), 0)`; returns 0 on ValueError (in
 * reference, an unparsable raw value leaves the ordinal unchanged).  `int(x, 0)`
 * semantics: optional sign, 0x/0o/0b prefixes, and a leading zero only for an
 * all-zero decimal literal ("00" is 0, "007" is a ValueError).  Underscores are
 * removed before parsing, like the reference source does. */
static int ty_parse_int_base0(Str text, int64_t* out) {
    char* buf = aalloc(text.len + 1);
    size_t n = 0;
    size_t i;
    size_t start;
    size_t end;
    size_t digits = 0;
    int base = 10;
    int neg = 0;
    uint64_t value = 0;
    char* s;

    for (i = 0; i < text.len; i++) {
        if (text.data[i] != '_') buf[n++] = text.data[i];
    }
    buf[n] = '\0';
    start = 0;
    end = n;
    while (start < end && (unsigned char)buf[start] <= 0x20) start++;
    while (end > start && (unsigned char)buf[end - 1] <= 0x20) end--;
    buf[end] = '\0';
    s = buf + start;
    n = end - start;
    i = 0;
    if (i < n && (s[i] == '+' || s[i] == '-')) {
        neg = s[i] == '-';
        i++;
    }
    if (n - i >= 2 && s[i] == '0') {
        char c1 = s[i + 1];
        if (c1 == 'x' || c1 == 'X') {
            base = 16;
            i += 2;
        } else if (c1 == 'o' || c1 == 'O') {
            base = 8;
            i += 2;
        } else if (c1 == 'b' || c1 == 'B') {
            base = 2;
            i += 2;
        }
    }
    if (i >= n) return 0;
    if (base == 10 && s[i] == '0' && n - i > 1) {
        size_t k;
        for (k = i + 1; k < n; k++) {
            if (s[k] != '0') return 0;
        }
    }
    for (; i < n; i++) {
        char c = s[i];
        unsigned d;
        if (c >= '0' && c <= '9') {
            d = (unsigned)(c - '0');
        } else if (c >= 'a' && c <= 'f') {
            d = (unsigned)(c - 'a' + 10);
        } else if (c >= 'A' && c <= 'F') {
            d = (unsigned)(c - 'A' + 10);
        } else {
            return 0;
        }
        if (d >= (unsigned)base) return 0;
        if (value > (UINT64_MAX - (uint64_t)d) / (uint64_t)base) return 0;
        value = value * (uint64_t)base + (uint64_t)d;
        digits = 1;
    }
    if (!digits) return 0;
    if (neg) {
        if (value > (uint64_t)INT64_MAX + 1u) return 0;
        *out = value == (uint64_t)INT64_MAX + 1u ? INT64_MIN : -(int64_t)value;
    } else {
        if (value > (uint64_t)INT64_MAX) return 0;
        *out = (int64_t)value;
    }
    return 1;
}

/* reference `f"arg{i}"` for an unlabelled enum case associated value. */
static Str enum_arg_name(size_t i) {
    Buf b;
    buf_init(&b);
    buf_printf(&b, "arg%zu", i);
    return buf_str(&b);
}

static void registry_fill_enum(Registry* reg, TypeInfo* info, Node* decl,
                               StrMap* env) {
    Node* raw_type_node = node_get_node(decl, "raw_type");
    NodeVec* cases = node_get_nodes(decl, "cases");
    StrVec relative;
    int64_t ordinal = 0;
    size_t i;

    if (raw_type_node != NULL) {
        info->raw_type = registry_resolve_type(reg, raw_type_node, env);
    }
    append_named_conformances(&info->conformances,
                              node_get_nodes(decl, "conformances"));
    vec_init(&relative);
    for (i = 0; i < info->conformances.len; i++) {
        vec_push(&relative,
                 registry_relative_type_name(reg, info->conformances.data[i],
                                             info));
    }
    info->conformances = relative;
    info->is_error = strvec_contains(&info->conformances, "Error");
    for (i = 0; i < cases->len; i++) {
        Node* case_decl = cases->data[i];
        NodeVec* assoc_params = node_get_nodes(case_decl, "assoc_params");
        EnumCaseInfo* ci = enum_case_info_new();
        Node* raw = node_get_node(case_decl, "raw_value");
        size_t j;
        for (j = 0; j < assoc_params->len; j++) {
            Node* p = assoc_params->data[j];
            Str label = param_label(p);
            EnumCaseAssoc entry;
            entry.name = (label.data != NULL && label.len > 0)
                             ? label
                             : enum_arg_name(j);
            entry.ty = registry_resolve_type(reg, node_get_node(p, "ty"), env);
            vec_push(&ci->assoc, entry);
        }
        ci->name = node_get_str(case_decl, "name");
        ci->raw_value.kind = ENUM_RAW_NONE;
        ci->ordinal = ordinal;
        ci->has_assoc = ci->assoc.len > 0;
        ci->decl = case_decl;
        ci->owner = info;
        if (info->raw_type != NULL && raw == NULL) {
            if (ty_is_int(info->raw_type)) {
                ci->raw_value.kind = ENUM_RAW_INT;
                ci->raw_value.int_value = ordinal;
            } else if (str_eq_cstr(info->raw_type->kind, "string")) {
                ci->raw_value.kind = ENUM_RAW_STRING;
                ci->raw_value.string_value = ci->name;
            }
            vec_push(&info->enum_cases, ci);
            ordinal += 1;
        } else {
            if (raw != NULL) {
                ci->raw_value.kind = ENUM_RAW_EXPR;
                ci->raw_value.expr = raw;
            }
            vec_push(&info->enum_cases, ci);
            if (raw != NULL && raw->kind == NK_INT_LIT) {
                int64_t parsed;
                if (ty_parse_int_base0(node_get_str(raw, "text"), &parsed)) {
                    ordinal = parsed + 1;
                } else {
                    ordinal += 1;
                }
            } else if (raw == NULL) {
                ordinal += 1;
            }
        }
    }
}

static void registry_collect_member_aliases(Registry* reg, NodeVec* members,
                                            StrMap* env) {
    size_t i;
    for (i = 0; i < members->len; i++) {
        Node* member = members->data[i];
        if (member->kind == NK_TYPE_ALIAS_DECL) {
            map_put(env, node_get_str(member, "name"),
                    registry_resolve_type(reg, node_get_node(member, "ty"), env));
        }
    }
}

static Str registry_relative_type_name(Registry* reg, Str name, TypeInfo* info) {
    TypeInfo* cur;
    if (map_has(reg->types, name) || map_has(reg->protocols, name)) return name;
    cur = info->parent;
    while (cur != NULL) {
        Str candidate = str_concat(str_concat(cur->name, str_cstr(".")), name);
        if (map_has(reg->types, candidate) || map_has(reg->protocols, candidate)) {
            return candidate;
        }
        cur = cur->parent;
    }
    return name;
}

static StrMap* registry_nested_type_env(Registry* reg, TypeInfo* info) {
    StrMap* out = map_new();
    StrMap* filtered = map_new();
    TypeInfoVec chain;
    TypeInfo* cur = info;
    StrVec generic_names;
    size_t i;

    vec_init(&chain);
    while (cur != NULL) {
        vec_push(&chain, cur);
        cur = cur->parent;
    }
    for (i = chain.len; i-- > 0;) {
        TypeInfo* anc = chain.data[i];
        size_t j;
        StrMap* anc_env;
        NodeVec* members;
        for (j = 0; j < map_len(anc->nested); j++) {
            Str leaf = map_key_at(anc->nested, j);
            TypeInfo* child = map_get(anc->nested, leaf);
            map_put(out, leaf, ty_named0(child->name));
        }
        anc_env = type_info_generic_env(anc);
        members = anc->decl != NULL ? decl_members(anc->decl) : NULL;
        if (members != NULL) {
            for (j = 0; j < members->len; j++) {
                Node* member = members->data[j];
                if (member->kind == NK_TYPE_ALIAS_DECL) {
                    Str name = node_get_str(member, "name");
                    if (!map_has(out, name)) {
                        map_put(out, name,
                                registry_resolve_type(
                                    reg, node_get_node(member, "ty"), anc_env));
                    }
                }
            }
        }
    }
    vec_init(&generic_names);
    for (i = 0; i < info->generic_params.len; i++) {
        vec_push(&generic_names, info->generic_params.data[i].e[0].s);
    }
    for (i = 0; i < map_len(out); i++) {
        Str key = map_key_at(out, i);
        if (!strvec_contains_str(&generic_names, key)) {
            map_put(filtered, key, map_value_at(out, i));
        }
    }
    return filtered;
}

static TyVec registry_param_types(Registry* reg, NodeVec* params, StrMap* env) {
    TyVec out;
    size_t i;
    vec_init(&out);
    for (i = 0; i < params->len; i++) {
        Node* p = params->data[i];
        Ty* ty = registry_resolve_type(reg, node_get_node(p, "ty"), env);
        if (node_get_bool(p, "is_variadic")) ty = ty_array(ty);
        vec_push(&out, ty);
    }
    return out;
}

static FuncInfo* registry_func_info(Registry* reg, Node* decl, TypeInfo* owner,
                                    StrMap* env) {
    StrMap* gen_env = env != NULL ? strmap_copy(env) : map_new();
    FuncInfo* fi;
    Node* ret_node;
    size_t i;

    for (i = 0; i < decl_generic_params(decl)->len; i++) {
        Str name = decl_generic_params(decl)->data[i].e[0].s;
        map_put(gen_env, name, ty_generic(name));
    }
    ret_node = node_get_node(decl, "ret");
    fi = func_info_new();
    fi->name = node_get_str(decl, "name");
    fi->params = *node_get_nodes(decl, "params");
    fi->param_types = registry_param_types(reg, &fi->params, gen_env);
    fi->ret = ret_node != NULL ? registry_resolve_type(reg, ret_node, gen_env)
                               : VOID;
    fi->generics = *decl_generic_params(decl);
    fi->body = *node_get_nodes(decl, "body");
    fi->owner = owner;
    fi->decl = decl;
    fi->generic_env = gen_env;
    fi->line = decl->line;
    fi->is_operator = node_get_bool(decl, "is_operator");
    fi->operator_fixity = func_fixity(decl);
    return fi;
}

static void registry_resolve_inheritance(Registry* reg, TypeInfo* info) {
    if (info->superclass_name.data != NULL) {
        Str sup_name = info->superclass_name;
        TypeInfo* cur;
        if (!map_has(reg->types, sup_name) && info->parent != NULL) {
            cur = info->parent;
            while (cur != NULL) {
                Str candidate =
                    str_concat(str_concat(cur->name, str_cstr(".")), sup_name);
                if (map_has(reg->types, candidate)) {
                    sup_name = candidate;
                    break;
                }
                cur = cur->parent;
            }
        }
        cur = info->parent;
        while (cur != NULL) {
            Str candidate =
                str_concat(str_concat(cur->name, str_cstr(".")), sup_name);
            if (map_has(reg->protocols, candidate)) {
                sup_name = candidate;
                break;
            }
            cur = cur->parent;
        }
        if (map_has(reg->protocols, sup_name)) {
            vec_push(&info->conformances, sup_name);
        } else if (map_has(reg->types, sup_name)) {
            TypeInfo* target_info = map_get(reg->types, sup_name);
            if (!str_eq_cstr(target_info->kind, "class")) {
                Buf b;
                buf_init(&b);
                buf_puts(&b, "'");
                buf_put_str(&b, sup_name);
                buf_puts(&b, "' is a ");
                buf_put_str(&b, target_info->kind);
                buf_puts(&b, ", not a class");
                registry_error(reg, buf_str(&b), info->decl);
            }
            info->superclass = target_info;
        } else {
            Buf b;
            buf_init(&b);
            buf_puts(&b, "unknown superclass or protocol '");
            buf_put_str(&b, sup_name);
            buf_puts(&b, "'");
            registry_error(reg, buf_str(&b), info->decl);
        }
    }
    {
        StrVec kept;
        size_t i;
        vec_init(&kept);
        for (i = 0; i < info->conformances.len; i++) {
            Str name = info->conformances.data[i];
            TypeInfo* target = map_get(reg->types, name);
            if (target == NULL || str_eq_cstr(target->kind, "protocol")) {
                vec_push(&kept, name);
            }
        }
        info->conformances = kept;
    }
    info->is_error = info->is_error || strvec_contains(&info->conformances, "Error");
}

static void registry_add_extension(Registry* reg, Node* decl) {
    Node* target = node_get_node(decl, "target");
    Str name = str_make(NULL, 0);
    int named_target = 0;
    NodeVec* conformances;
    ExtensionInfo* ext;
    StrMap* env;
    NodeVec* members;
    size_t i;

    if (target != NULL) {
        if (target->kind == NK_NAMED_TYPE) {
            name = node_get_str(target, "name");
            named_target = 1;
        } else if (target->kind == NK_ARRAY_TYPE) {
            name = str_cstr("Array");
        } else if (target->kind == NK_DICT_TYPE) {
            name = str_cstr("Dictionary");
        }
    }
    if (name.data == NULL) {
        registry_error(reg, str_cstr("unsupported extension target"), decl);
    }
    conformances = decl_conformances(decl);
    for (i = 0; i < conformances->len; i++) {
        Node* conformance = conformances->data[i];
        if (conformance->kind == NK_NAMED_TYPE) {
            registry_validate_conformance(reg, node_get_str(conformance, "name"),
                                          decl);
        }
    }
    ext = map_get(reg->extensions, name);
    if (ext == NULL) {
        ext = extension_info_new();
        ext->target_name = name;
        map_put(reg->extensions, name, ext);
    }
    env = map_new();
    if (named_target) {
        TypeInfo* info = map_get(reg->types, name);
        if (info != NULL) {
            env = type_info_generic_env(info);
        } else if (str_eq_cstr(name, "Array")) {
            map_put(env, str_cstr("Element"), ty_generic(str_cstr("T")));
        } else if (str_eq_cstr(name, "Dictionary")) {
            map_put(env, str_cstr("Key"), ty_generic(str_cstr("K")));
            map_put(env, str_cstr("Value"), ty_generic(str_cstr("V")));
        } else if (str_eq_cstr(name, "Set")) {
            map_put(env, str_cstr("Element"), ty_generic(str_cstr("T")));
        }
    }
    members = decl_members(decl);
    for (i = 0; i < members->len; i++) {
        Node* member = members->data[i];
        StrVec* mods;
        int is_static;
        Str bad = str_make(NULL, 0);
        registry_validate_attributes(reg, member);
        mods = decl_modifiers(member);
        if ((member->kind == NK_VAR_DECL || member->kind == NK_SUBSCRIPT_DECL) &&
            first_unsupported_modifier(mods, &bad)) {
            Buf b;
            buf_init(&b);
            buf_puts(&b, "'");
            buf_put_str(&b, bad);
            buf_puts(&b, "' properties are not supported by Swim yet");
            registry_error(reg, buf_str(&b), member);
        }
        if (member->kind == NK_VAR_DECL) {
            NodeVec* accessors = node_get_nodes(member, "accessors");
            size_t j;
            for (j = 0; j < accessors->len; j++) {
                Str kind = accessor_kind(accessors->data[j]);
                if (str_eq_cstr(kind, "willSet") || str_eq_cstr(kind, "didSet")) {
                    registry_error(
                        reg,
                        str_cstr("property observers are not allowed in "
                                 "extensions (stored properties cannot be added "
                                 "by an extension)"),
                        member);
                }
            }
        }
        if (member->kind == NK_DEINIT_DECL) {
            registry_error(reg,
                           str_cstr("deinit is only allowed in class "
                                    "declarations, not in extensions"),
                           member);
        }
        is_static =
            modifiers_have(mods, "static") || modifiers_have(mods, "class");
        if (member->kind == NK_FUNC_DECL) {
            FuncInfo* fi = registry_func_info(reg, member, NULL, env);
            if (fi->is_operator) {
                Str key = str_concat(
                    str_concat(ty_str_or(fi->operator_fixity, "infix"),
                               str_cstr(" ")),
                    fi->name);
                is_static = 1;
                vec_push(map_funcvec(reg->operators, key), fi);
            }
            fi->is_static = is_static;
            fi->is_mutating = modifiers_have(mods, "mutating");
            fi->is_method = !is_static;
            if (is_static) {
                vec_push(map_funcvec(ext->static_funcs, fi->name), fi);
            } else {
                vec_push(map_funcvec(ext->methods, fi->name), fi);
            }
        } else if (member->kind == NK_VAR_DECL) {
            Node* ty_node = node_get_node(member, "ty");
            Ty* ty = ty_node != NULL ? registry_resolve_type(reg, ty_node, env)
                                     : UNKNOWN;
            if (node_get_nodes(member, "accessors")->len > 0) {
                ComputedProp* cp = computed_prop_new();
                cp->name = node_get_str(member, "name");
                cp->ty = ty;
                cp->owner = NULL;
                cp->accessors = *node_get_nodes(member, "accessors");
                cp->is_static = is_static;
                cp->decl = member;
                map_put(ext->computed, cp->name, cp);
            } else {
                registry_error(
                    reg,
                    str_cstr("stored properties are not allowed in extensions"),
                    member);
            }
        } else if (member->kind == NK_SUBSCRIPT_DECL) {
            NodeVec* accessors = node_get_nodes(member, "accessors");
            SubscriptInfo* si;
            if (accessors->len == 0) {
                registry_error(reg, str_cstr("expected subscript accessors"),
                               member);
            }
            si = subscript_info_new();
            si->params = *node_get_nodes(member, "params");
            si->param_types = registry_param_types(reg, &si->params, env);
            si->ret =
                registry_resolve_type(reg, node_get_node(member, "ret"), env);
            si->accessors = *accessors;
            si->is_static = is_static;
            si->decl = member;
            vec_push(&ext->subscripts, si);
        } else if (member->kind == NK_INIT_DECL) {
            FuncInfo* fi = func_info_new();
            fi->name = str_cstr("init");
            fi->params = *node_get_nodes(member, "params");
            fi->param_types = registry_param_types(reg, &fi->params, env);
            fi->ret = UNKNOWN;
            fi->body = *node_get_nodes(member, "body");
            fi->is_init = 1;
            fi->failable = node_get_bool(member, "failable");
            fi->failable_mode = init_failable_mode(member);
            fi->decl = member;
            fi->generic_env = env;
            fi->line = member->line;
            vec_push(&ext->inits, fi);
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Type resolution                                                           */
/* ------------------------------------------------------------------------- */

static const struct {
    const char* swift;
    const char* kind;
} PRIM_KINDS[] = {
    {"Int", "int"},       {"Int8", "int8"},     {"Int16", "int16"},
    {"Int32", "int32"},   {"Int64", "int64"},   {"UInt", "uint"},
    {"UInt8", "uint8"},   {"UInt16", "uint16"}, {"UInt32", "uint32"},
    {"UInt64", "uint64"}, {"Double", "float"},  {"Float", "float32"},
    {"Float80", "float64"}, {"Bool", "bool"},   {"String", "string"},
    {"Character", "char"}, {"Void", "void"},
};

static const char* prim_kind_for(const char* swift_name) {
    size_t i;
    for (i = 0; i < ARRAY_LEN(PRIM_KINDS); i++) {
        if (strcmp(swift_name, PRIM_KINDS[i].swift) == 0) {
            return PRIM_KINDS[i].kind;
        }
    }
    return NULL;
}

/* Cache for `resolve_type` on the several synthetic NamedType nodes built by
 * the module (superclass/alias resolution): the node is created once and
 * reused, so its `name` Str has a stable lifetime. */
static Node* named_type_stub(Str name) {
    Node* node = node_new(NK_NAMED_TYPE, 0, 0);
    node_set_str(node, "name", name);
    return node;
}

Ty* registry_resolve_type(Registry* reg, Node* node, StrMap* env) {
    if (node == NULL) return UNKNOWN;
    if (env == NULL) env = map_new();
    if (node->kind == NK_NAMED_TYPE) {
        Str name = node_get_str(node, "name");
        const char* prim;
        Ty* mapped = map_get(env, name);
        NodeVec* args = node_get_nodes(node, "args");
        size_t i;
        if (mapped != NULL) return mapped;
        prim = prim_kind_for(str_z(name));
        if (prim != NULL) return ty_prim_cstr(prim);
        if (str_eq_cstr(name, "Optional") ||
            str_eq_cstr(name, "ImplicitlyUnwrappedOptional")) {
            args = node_get_nodes(node, "args");
            if (args->len > 0) {
                return ty_optional(registry_resolve_type(reg, args->data[0], env));
            }
            return ty_optional(UNKNOWN);
        }
        if (str_eq_cstr(name, "Array")) {
            args = node_get_nodes(node, "args");
            if (args->len > 0) {
                return ty_array(registry_resolve_type(reg, args->data[0], env));
            }
            return ty_array(UNKNOWN);
        }
        if (str_eq_cstr(name, "Dictionary")) {
            args = node_get_nodes(node, "args");
            if (args->len >= 2) {
                return ty_dict(registry_resolve_type(reg, args->data[0], env),
                               registry_resolve_type(reg, args->data[1], env));
            }
            return ty_dict(UNKNOWN, UNKNOWN);
        }
        if (str_eq_cstr(name, "Set")) {
            args = node_get_nodes(node, "args");
            if (args->len > 0) {
                return ty_set(registry_resolve_type(reg, args->data[0], env));
            }
            return ty_set(UNKNOWN);
        }
        if (str_eq_cstr(name, "Any")) return ANY;
        if (str_eq_cstr(name, "AnyObject")) return ty_named0(str_cstr("RootObj"));
        if (str_eq_cstr(name, "Never")) return VOID;
        if (str_eq_cstr(name, "Self")) return UNKNOWN;
        if (map_has(reg->aliases, name)) {
            Node* alias = map_get(reg->aliases, name);
            TupleVec* alias_generics = decl_generic_params(alias);
            args = node_get_nodes(node, "args");
            if (alias_generics->len > 0 && args->len > 0) {
                StrMap* alias_env = map_new();
                size_t n = alias_generics->len < args->len ? alias_generics->len
                                                           : args->len;
                for (i = 0; i < n; i++) {
                    map_put(alias_env, alias_generics->data[i].e[0].s,
                            registry_resolve_type(reg, args->data[i], env));
                }
                return registry_resolve_type(
                    reg, node_get_node(alias, "ty"), alias_env);
            }
            return registry_resolve_type(reg, node_get_node(alias, "ty"), env);
        }
        {
            Ty** types = aalloc((args->len ? args->len : 1) * sizeof *types);
            for (i = 0; i < args->len; i++) {
                types[i] = registry_resolve_type(reg, args->data[i], env);
            }
            return ty_named(name, types, args->len);
        }
    }
    if (node->kind == NK_OPTIONAL_TYPE) {
        return ty_optional(
            registry_resolve_type(reg, node_get_node(node, "inner"), env));
    }
    if (node->kind == NK_ARRAY_TYPE) {
        return ty_array(
            registry_resolve_type(reg, node_get_node(node, "elem"), env));
    }
    if (node->kind == NK_DICT_TYPE) {
        return ty_dict(
            registry_resolve_type(reg, node_get_node(node, "key"), env),
            registry_resolve_type(reg, node_get_node(node, "value"), env));
    }
    if (node->kind == NK_TUPLE_TYPE) {
        TupleVec* elements = tuple_type_elements(node);
        Ty** types = aalloc((elements->len ? elements->len : 1) * sizeof *types);
        Str* labels =
            aalloc((elements->len ? elements->len : 1) * sizeof *labels);
        int has_label = 0;
        size_t i;
        for (i = 0; i < elements->len; i++) {
            Tuple* element = &elements->data[i];
            Str label = str_make(NULL, 0);
            if (element->e[0].kind == TE_STR) label = element->e[0].s;
            if (label.len > 0) has_label = 1;
            labels[i] = label;
            types[i] = registry_resolve_type(reg, element->e[1].n, env);
        }
        return ty_tuple(types, elements->len, has_label ? labels : NULL,
                        has_label ? elements->len : 0);
    }
    if (node->kind == NK_FUNC_TYPE) {
        NodeVec* params = node_get_nodes(node, "params");
        Ty** types = aalloc((params->len ? params->len : 1) * sizeof *types);
        size_t i;
        for (i = 0; i < params->len; i++) {
            types[i] = registry_resolve_type(reg, params->data[i], env);
        }
        return ty_func(types, params->len,
                       registry_resolve_type(reg, node_get_node(node, "ret"),
                                             env));
    }
    if (node->kind == NK_INOUT_TYPE) {
        return registry_resolve_type(reg, node_get_node(node, "inner"), env);
    }
    return UNKNOWN;
}

/* ------------------------------------------------------------------------- */
/* Lookups                                                                   */
/* ------------------------------------------------------------------------- */

TypeInfo* registry_type_info(Registry* reg, Ty* ty) {
    if (ty == NULL || !ty_is_named(ty)) return NULL;
    return map_get(reg->types, ty->name);
}

StrMap* registry_type_args_env(Registry* reg, Ty* ty) {
    StrMap* mapping = map_new();
    TypeInfo* info = registry_type_info(reg, ty);
    size_t i;
    if (info == NULL || !type_info_is_generic(info)) return mapping;
    for (i = 0; i < info->generic_params.len && i < ty->args.len; i++) {
        map_put(mapping, info->generic_params.data[i].e[0].s, ty->args.data[i]);
    }
    return mapping;
}

Ty* registry_field_type(Registry* reg, Ty* ty, Str name) {
    TypeInfo* info = registry_type_info(reg, ty);
    StrMap* env;
    TypeInfo* cur;
    if (info == NULL) return NULL;
    env = registry_type_args_env(reg, ty);
    cur = info;
    while (cur != NULL) {
        size_t i;
        for (i = 0; i < cur->fields.len; i++) {
            FieldInfo* f = cur->fields.data[i];
            if (str_eq(f->name, name)) return substitute(f->ty, env);
        }
        cur = cur->superclass;
    }
    return NULL;
}

FieldInfo* registry_field_info(Registry* reg, Ty* ty, Str name) {
    TypeInfo* info = registry_type_info(reg, ty);
    TypeInfo* cur;
    if (info == NULL) return NULL;
    cur = info;
    while (cur != NULL) {
        FieldInfo* f = type_info_field(cur, name);
        if (f != NULL) return f;
        cur = cur->superclass;
    }
    return NULL;
}

ComputedProp* registry_computed_prop(Registry* reg, Ty* ty, Str name) {
    TypeInfo* info = registry_type_info(reg, ty);
    StrMap* env;
    TypeInfo* cur;
    if (info == NULL) return NULL;
    env = registry_type_args_env(reg, ty);
    cur = info;
    while (cur != NULL) {
        ComputedProp* cp = map_get(cur->computed, name);
        if (cp != NULL) {
            ComputedProp* out = computed_prop_new();
            out->name = cp->name;
            out->ty = substitute(cp->ty, env);
            out->accessors = cp->accessors;
            out->owner = cur;
            out->is_static = cp->is_static;
            out->decl = cp->decl;
            return out;
        }
        {
            ExtensionInfo* ext = map_get(reg->extensions, cur->name);
            if (ext != NULL) {
                ComputedProp* ecp = map_get(ext->computed, name);
                if (ecp != NULL) {
                    ComputedProp* out = computed_prop_new();
                    out->name = ecp->name;
                    out->ty = ecp->ty;
                    out->accessors = ecp->accessors;
                    out->owner = cur;
                    out->is_static = ecp->is_static;
                    out->decl = ecp->decl;
                    return out;
                }
            }
        }
        cur = cur->superclass;
    }
    return NULL;
}

static const char* registry_prim_key(Ty* ty) {
    if (ty == NULL) return NULL;
    if (str_eq_cstr(ty->kind, "string")) return "String";
    if (str_eq_cstr(ty->kind, "int")) return "Int";
    if (str_eq_cstr(ty->kind, "float")) return "Double";
    if (str_eq_cstr(ty->kind, "bool")) return "Bool";
    if (str_eq_cstr(ty->kind, "char")) return "Character";
    if (str_eq_cstr(ty->kind, "array")) return "Array";
    if (str_eq_cstr(ty->kind, "dict")) return "Dictionary";
    return NULL;
}

static FuncInfo* registry_specialize(Registry* reg, FuncInfo* fi, StrMap* env) {
    FuncInfo* out;
    size_t i;
    (void)reg;
    if (env == NULL || map_len(env) == 0) return fi;
    out = func_info_new();
    out->name = fi->name;
    out->params = fi->params;
    for (i = 0; i < fi->param_types.len; i++) {
        vec_push(&out->param_types, substitute(fi->param_types.data[i], env));
    }
    out->ret = substitute(fi->ret, env);
    out->generics = fi->generics;
    out->body = fi->body;
    out->owner = fi->owner;
    out->is_method = fi->is_method;
    out->is_static = fi->is_static;
    out->is_mutating = fi->is_mutating;
    out->is_init = fi->is_init;
    out->failable = fi->failable;
    out->failable_mode = fi->failable_mode;
    out->is_operator = fi->is_operator;
    out->operator_fixity = fi->operator_fixity;
    out->throws = fi->throws;
    out->decl = fi->decl;
    out->generic_env = fi->generic_env;
    out->line = fi->line;
    return out;
}

FuncVec registry_find_methods(Registry* reg, Ty* ty, Str name) {
    FuncVec out;
    TypeInfo* info;
    size_t i;
    vec_init(&out);
    info = registry_type_info(reg, ty);
    if (info != NULL) {
        StrMap* env = registry_type_args_env(reg, ty);
        TypeInfo* cur = info;
        while (cur != NULL) {
            FuncVec* funcs = map_get(cur->methods, name);
            if (funcs != NULL) {
                for (i = 0; i < funcs->len; i++) {
                    vec_push(&out, registry_specialize(reg, funcs->data[i], env));
                }
            }
            cur = cur->superclass;
        }
    }
    {
        ExtensionInfo* ext =
            map_get(reg->extensions, ty_is_named(ty) ? ty->name : ty->kind);
        if (ext != NULL) {
            FuncVec* funcs = map_get(ext->methods, name);
            if (funcs != NULL) {
                StrMap* empty = map_new();
                for (i = 0; i < funcs->len; i++) {
                    vec_push(&out,
                             registry_specialize(reg, funcs->data[i], empty));
                }
            }
        }
    }
    {
        const char* prim_key = registry_prim_key(ty);
        int skip = 0;
        if (prim_key != NULL && ty_is_named(ty) &&
            str_eq_cstr(ty->name, prim_key)) {
            skip = 1;
        }
        if (prim_key != NULL && !skip) {
            ExtensionInfo* ext = map_get(reg->extensions, str_cstr(prim_key));
            if (ext != NULL) {
                FuncVec* funcs = map_get(ext->methods, name);
                if (funcs != NULL) {
                    for (i = 0; i < funcs->len; i++) vec_push(&out, funcs->data[i]);
                }
            }
        }
    }
    if (info != NULL) {
        StrVec confs = type_info_all_conformances(info);
        for (i = 0; i < confs.len; i++) {
            ExtensionInfo* ext = map_get(reg->extensions, confs.data[i]);
            if (ext != NULL) {
                FuncVec* funcs = map_get(ext->methods, name);
                if (funcs != NULL) {
                    size_t j;
                    for (j = 0; j < funcs->len; j++) {
                        vec_push(&out, funcs->data[j]);
                    }
                }
            }
        }
    }
    return out;
}

FuncVec registry_find_static_methods(Registry* reg, Ty* ty, Str name) {
    FuncVec out;
    TypeInfo* info;
    size_t i;
    vec_init(&out);
    info = registry_type_info(reg, ty);
    if (info != NULL) {
        StrMap* env = registry_type_args_env(reg, ty);
        FuncVec* funcs = map_get(info->static_funcs, name);
        if (funcs != NULL) {
            for (i = 0; i < funcs->len; i++) {
                vec_push(&out, registry_specialize(reg, funcs->data[i], env));
            }
        }
    }
    {
        Str ext_key = str_make(NULL, 0);
        if (ty_is_named(ty)) {
            ext_key = ty->name;
        } else {
            const char* prim_key = registry_prim_key(ty);
            if (prim_key != NULL) ext_key = str_cstr(prim_key);
        }
        if (ext_key.data != NULL) {
            ExtensionInfo* ext = map_get(reg->extensions, ext_key);
            if (ext != NULL) {
                FuncVec* funcs = map_get(ext->static_funcs, name);
                if (funcs != NULL) {
                    for (i = 0; i < funcs->len; i++) vec_push(&out, funcs->data[i]);
                }
            }
        }
    }
    return out;
}

static Str operator_key(Str fixity, Str symbol) {
    return str_concat(str_concat(fixity, str_cstr(" ")), symbol);
}

FuncVec registry_find_operators(Registry* reg, Str fixity, Str symbol) {
    return funcvec_of(map_get(reg->operators, operator_key(fixity, symbol)));
}

FuncVec registry_find_functions(Registry* reg, Str name) {
    return funcvec_of(map_get(reg->global_funcs, name));
}

FuncVec registry_find_inits(Registry* reg, Ty* ty) {
    FuncVec out;
    TypeInfo* info = registry_type_info(reg, ty);
    StrMap* env;
    size_t i;
    vec_init(&out);
    if (info == NULL) return out;
    env = registry_type_args_env(reg, ty);
    for (i = 0; i < info->inits.len; i++) {
        vec_push(&out, registry_specialize(reg, info->inits.data[i], env));
    }
    {
        ExtensionInfo* ext = map_get(reg->extensions, info->name);
        if (ext != NULL) {
            for (i = 0; i < ext->inits.len; i++) vec_push(&out, ext->inits.data[i]);
        }
    }
    return out;
}

int registry_has_synthesized_memberwise_init(Registry* reg, TypeInfo* info) {
    (void)reg;
    return info != NULL && str_eq_cstr(info->kind, "struct") &&
           info->inits.len == 0;
}

static SubscriptInfo* registry_specialize_subscript(Registry* reg,
                                                    SubscriptInfo* si,
                                                    StrMap* env) {
    SubscriptInfo* out;
    size_t i;
    (void)reg;
    if (env == NULL || map_len(env) == 0) return si;
    out = subscript_info_new();
    out->params = si->params;
    for (i = 0; i < si->param_types.len; i++) {
        vec_push(&out->param_types, substitute(si->param_types.data[i], env));
    }
    out->ret = substitute(si->ret, env);
    out->accessors = si->accessors;
    out->owner = si->owner;
    out->is_static = si->is_static;
    out->decl = si->decl;
    out->nim_get = si->nim_get;
    out->nim_set = si->nim_set;
    return out;
}

SubscriptVec registry_find_subscripts(Registry* reg, Ty* ty) {
    SubscriptVec out;
    TypeInfo* info = registry_type_info(reg, ty);
    StrMap* env = map_new();
    Str ext_key = str_make(NULL, 0);
    size_t i;
    vec_init(&out);
    if (info != NULL) {
        env = registry_type_args_env(reg, ty);
        for (i = 0; i < info->subscripts.len; i++) {
            vec_push(&out, registry_specialize_subscript(
                               reg, info->subscripts.data[i], env));
        }
        ext_key = info->name;
    } else {
        const char* prim_key = registry_prim_key(ty);
        if (prim_key != NULL) ext_key = str_cstr(prim_key);
    }
    if (ext_key.data != NULL) {
        ExtensionInfo* ext = map_get(reg->extensions, ext_key);
        if (ext != NULL) {
            for (i = 0; i < ext->subscripts.len; i++) {
                vec_push(&out, registry_specialize_subscript(
                                   reg, ext->subscripts.data[i], env));
            }
        }
    }
    return out;
}

int registry_is_error_type(Registry* reg, Ty* ty) {
    TypeInfo* info = registry_type_info(reg, ty);
    if (info == NULL) return 0;
    return info->is_error || strvec_contains(&info->conformances, "Error");
}

Ty* registry_resolve_type_str(Registry* reg, Str name, StrMap* env) {
    return registry_resolve_type(reg, named_type_stub(name), env);
}
/* ------------------------------------------------------------------------- */
/* Canonical registry dump (historical registry-dump harness format)          */
/* ------------------------------------------------------------------------- */
/* One record per line on stdout, fields separated by single spaces, strings
 * escaped byte-wise (printable ASCII verbatim except backslash, everything
 * else as \xHH uppercase).  `dump_registry` sorts each record group, so the
 * C side builds the lines first and sorts them with the same (byte-wise)
 * ordering; reference sorts the escaped text, which the ASCII-only escaping makes
 * a plain `strcmp`. */

typedef VEC(char*) LineVec;

typedef struct KeyLine {
    char* key;
    char* line;
} KeyLine;
typedef VEC(KeyLine) KeyLineVec;

static char* buf_cstr(Buf* b) { return (char*)buf_str(b).data; }

static Str escape_str(Str s) {
    Buf b;
    size_t i;
    buf_init(&b);
    for (i = 0; i < s.len; i++) {
        unsigned char byte = (unsigned char)s.data[i];
        if (byte >= 0x20 && byte <= 0x7E && byte != 0x5C) {
            buf_putc(&b, byte);
        } else {
            buf_printf(&b, "\\x%02X", (unsigned)byte);
        }
    }
    return buf_str(&b);
}

static void put_escaped(Buf* b, Str s) { buf_put_str(b, escape_str(s)); }

static Str render_ty(Ty* ty) { return escape_str(ty_to_str(ty)); }

static void put_opt_ty(Buf* b, Ty* ty) {
    if (ty == NULL) {
        buf_putc(b, '-');
    } else {
        buf_put_str(b, render_ty(ty));
    }
}

static void put_rendered_list(Buf* b, StrVec* items) {
    size_t i;
    if (items->len == 0) {
        buf_putc(b, '-');
        return;
    }
    for (i = 0; i < items->len; i++) {
        if (i > 0) buf_putc(b, ',');
        buf_put_str(b, items->data[i]);
    }
}

static void put_bool_field(Buf* b, const char* name, int value) {
    buf_printf(b, " %s=%s", name, value ? "1" : "0");
}

static void put_int_field(Buf* b, const char* name, long long value) {
    buf_printf(b, " %s=%lld", name, value);
}

static void put_conformance_list(Buf* b, StrVec* conformances) {
    StrVec items;
    size_t i;
    vec_init(&items);
    for (i = 0; i < conformances->len; i++) {
        vec_push(&items, escape_str(conformances->data[i]));
    }
    put_rendered_list(b, &items);
}

static void put_generic_params(Buf* b, TupleVec* params) {
    size_t i;
    if (params->len == 0) {
        buf_putc(b, '-');
        return;
    }
    for (i = 0; i < params->len; i++) {
        Tuple* param = &params->data[i];
        if (i > 0) buf_putc(b, ',');
        put_escaped(b, param->e[0].s);
        buf_putc(b, ':');
        if (param->e[1].kind == TE_STRS && param->e[1].strs.len > 0) {
            size_t j;
            for (j = 0; j < param->e[1].strs.len; j++) {
                if (j > 0) buf_putc(b, '&');
                put_escaped(b, param->e[1].strs.data[j]);
            }
        } else {
            buf_putc(b, '-');
        }
    }
}

static void put_labels(Buf* b, NodeVec* params) {
    size_t i;
    if (params->len == 0) {
        buf_putc(b, '-');
        return;
    }
    for (i = 0; i < params->len; i++) {
        Str label = param_label(params->data[i]);
        if (i > 0) buf_putc(b, ',');
        if (label.data == NULL) {
            buf_putc(b, '_');
        } else {
            put_escaped(b, label);
        }
    }
}

static void put_ty_list(Buf* b, TyVec* tys) {
    StrVec items;
    size_t i;
    vec_init(&items);
    for (i = 0; i < tys->len; i++) {
        vec_push(&items, render_ty(tys->data[i]));
    }
    put_rendered_list(b, &items);
}

static char* type_line(TypeInfo* info) {
    Buf b;
    buf_init(&b);
    buf_puts(&b, "TYPE ");
    put_escaped(&b, info->name);
    buf_puts(&b, " kind=");
    buf_put_str(&b, info->kind);
    buf_puts(&b, " super=");
    if (info->superclass != NULL) {
        put_escaped(&b, info->superclass->name);
    } else {
        buf_putc(&b, '-');
    }
    buf_puts(&b, " conforms=");
    put_conformance_list(&b, &info->conformances);
    buf_puts(&b, " generic=");
    put_generic_params(&b, &info->generic_params);
    return buf_cstr(&b);
}

static char* field_line(Str type_name, FieldInfo* f) {
    Buf b;
    buf_init(&b);
    buf_puts(&b, "FIELD ");
    put_escaped(&b, type_name);
    buf_putc(&b, ' ');
    put_escaped(&b, f->name);
    buf_puts(&b, " ty=");
    buf_put_str(&b, render_ty(f->ty));
    put_bool_field(&b, "let", f->is_let);
    put_bool_field(&b, "static", f->is_static);
    put_bool_field(&b, "weak", f->weak);
    put_bool_field(&b, "unowned", f->unowned);
    put_bool_field(&b, "observed", field_info_is_observed(f));
    put_int_field(&b, "order", f->order);
    return buf_cstr(&b);
}

static char* method_line(Str type_name, FuncInfo* fi) {
    Buf b;
    buf_init(&b);
    buf_puts(&b, "METHOD ");
    put_escaped(&b, type_name);
    buf_putc(&b, ' ');
    put_escaped(&b, fi->name);
    buf_puts(&b, " labels=");
    put_labels(&b, &fi->params);
    buf_puts(&b, " params=");
    put_ty_list(&b, &fi->param_types);
    buf_puts(&b, " ret=");
    buf_put_str(&b, render_ty(fi->ret));
    put_bool_field(&b, "static", fi->is_static);
    put_bool_field(&b, "mutating", fi->is_mutating);
    put_bool_field(&b, "init", fi->is_init);
    put_bool_field(&b, "failable", fi->failable);
    put_bool_field(&b, "throws", fi->throws);
    return buf_cstr(&b);
}

static char* prop_line(Str type_name, Str name, ComputedProp* cp) {
    Buf b;
    buf_init(&b);
    buf_puts(&b, "PROP ");
    put_escaped(&b, type_name);
    buf_putc(&b, ' ');
    put_escaped(&b, name);
    buf_puts(&b, " ty=");
    buf_put_str(&b, render_ty(cp->ty));
    put_bool_field(&b, "static", cp->is_static);
    return buf_cstr(&b);
}

static char* subscript_line(Str type_name, SubscriptInfo* si) {
    Buf b;
    buf_init(&b);
    buf_puts(&b, "SUBSCRIPT ");
    put_escaped(&b, type_name);
    buf_puts(&b, " params=");
    put_ty_list(&b, &si->param_types);
    buf_puts(&b, " ret=");
    buf_put_str(&b, render_ty(si->ret));
    put_bool_field(&b, "static", si->is_static);
    put_bool_field(&b, "setter", subscript_info_has_setter(si));
    return buf_cstr(&b);
}

/* reference `render_expr_text` for an enum raw value expression. */
static void put_expr_text(Buf* b, Node* n) {
    if (n->kind == NK_INT_LIT) {
        buf_puts(b, "IntLit:");
        put_escaped(b, node_get_str(n, "text"));
    } else if (n->kind == NK_FLOAT_LIT) {
        buf_puts(b, "FloatLit:");
        put_escaped(b, node_get_str(n, "text"));
    } else if (n->kind == NK_STRING_LIT) {
        Buf text;
        TupleVec* parts = string_lit_parts(n);
        size_t i;
        buf_init(&text);
        for (i = 0; i < parts->len; i++) {
            Tuple* part = &parts->data[i];
            if (part->e[0].kind == TE_STR &&
                str_eq_cstr(part->e[0].s, "text")) {
                buf_put_str(&text, part->e[1].s);
            }
        }
        buf_puts(b, "StringLit:");
        put_escaped(b, buf_str(&text));
    } else if (n->kind == NK_BOOL_LIT) {
        buf_puts(b, "BoolLit:");
        buf_putc(b, node_get_bool(n, "value") ? '1' : '0');
    } else if (n->kind == NK_IDENT) {
        buf_puts(b, "Ident:");
        put_escaped(b, node_get_str(n, "name"));
    } else {
        buf_puts(b, node_kind_name(n));
        buf_putc(b, ':');
    }
}

static void put_raw(Buf* b, EnumRawValue* raw) {
    switch (raw->kind) {
    case ENUM_RAW_NONE:
        buf_putc(b, '-');
        break;
    case ENUM_RAW_INT:
        buf_printf(b, "int:%lld", (long long)raw->int_value);
        break;
    case ENUM_RAW_STRING:
        buf_puts(b, "str:");
        put_escaped(b, raw->string_value);
        break;
    case ENUM_RAW_EXPR:
        buf_puts(b, "expr:");
        put_expr_text(b, raw->expr);
        break;
    }
}

static char* case_line(Str type_name, EnumCaseInfo* ci) {
    Buf b;
    StrVec items;
    size_t i;
    buf_init(&b);
    vec_init(&items);
    for (i = 0; i < ci->assoc.len; i++) {
        Buf item;
        buf_init(&item);
        put_escaped(&item, ci->assoc.data[i].name);
        buf_putc(&item, ':');
        buf_put_str(&item, render_ty(ci->assoc.data[i].ty));
        vec_push(&items, buf_str(&item));
    }
    buf_puts(&b, "CASE ");
    put_escaped(&b, type_name);
    buf_putc(&b, ' ');
    put_escaped(&b, ci->name);
    buf_puts(&b, " assoc=");
    put_rendered_list(&b, &items);
    buf_puts(&b, " raw=");
    put_raw(&b, &ci->raw_value);
    put_bool_field(&b, "has_assoc", ci->has_assoc);
    return buf_cstr(&b);
}

static int cmp_line_ptr(const void* pa, const void* pb) {
    char* const* a = pa;
    char* const* b = pb;
    return strcmp(*a, *b);
}

static int cmp_key_line(const void* pa, const void* pb) {
    const KeyLine* a = pa;
    const KeyLine* b = pb;
    int c = strcmp(a->key, b->key);
    if (c != 0) return c;
    return strcmp(a->line, b->line);
}

static void sort_line_vec(LineVec* v) {
    if (v->len > 1) qsort(v->data, v->len, sizeof *v->data, cmp_line_ptr);
}

static void sort_key_line_vec(KeyLineVec* v) {
    if (v->len > 1) qsort(v->data, v->len, sizeof *v->data, cmp_key_line);
}

static int cmp_str_ptr(const void* pa, const void* pb) {
    const Str* a = pa;
    const Str* b = pb;
    return str_cmp(*a, *b);
}

static void sort_str_vec(StrVec* v) {
    if (v->len > 1) qsort(v->data, v->len, sizeof *v->data, cmp_str_ptr);
}

static StrVec sorted_map_keys(StrMap* m) {
    StrVec out;
    size_t i;
    vec_init(&out);
    for (i = 0; i < map_len(m); i++) vec_push(&out, map_key_at(m, i));
    sort_str_vec(&out);
    return out;
}

static void append_sorted(LineVec* out, LineVec* tmp) {
    size_t i;
    sort_line_vec(tmp);
    for (i = 0; i < tmp->len; i++) vec_push(out, tmp->data[i]);
}

/* `field_records`: stored fields (instance + static) keyed by `order`, so the
 * sort is by `("%08d " % order, line)` exactly like the reference implementation. */
static void field_records(Str type_name, TypeInfo* info, LineVec* out) {
    KeyLineVec keyed;
    size_t i;
    vec_init(&keyed);
    for (i = 0; i < info->fields.len; i++) {
        FieldInfo* f = info->fields.data[i];
        char* line = field_line(type_name, f);
        KeyLine kl;
        Buf key;
        buf_init(&key);
        buf_printf(&key, "%08d ", f->order);
        buf_puts(&key, line);
        kl.key = buf_cstr(&key);
        kl.line = line;
        vec_push(&keyed, kl);
    }
    for (i = 0; i < map_len(info->static_vars); i++) {
        StaticVarInfo* sv = map_value_at(info->static_vars, i);
        if (!sv->is_computed) {
            FieldInfo* f = sv->field;
            char* line = field_line(type_name, f);
            KeyLine kl;
            Buf key;
            buf_init(&key);
            buf_printf(&key, "%08d ", f->order);
            buf_puts(&key, line);
            kl.key = buf_cstr(&key);
            kl.line = line;
            vec_push(&keyed, kl);
        }
    }
    sort_key_line_vec(&keyed);
    for (i = 0; i < keyed.len; i++) vec_push(out, keyed.data[i].line);
}

static void method_records(Str type_name, TypeInfo* info, LineVec* out) {
    LineVec tmp;
    size_t i;
    vec_init(&tmp);
    {
        StrMap* groups[2];
        int g;
        groups[0] = info->methods;
        groups[1] = info->static_funcs;
        for (g = 0; g < 2; g++) {
            for (i = 0; i < map_len(groups[g]); i++) {
                FuncVec* funcs = map_value_at(groups[g], i);
                size_t j;
                for (j = 0; j < funcs->len; j++) {
                    vec_push(&tmp, method_line(type_name, funcs->data[j]));
                }
            }
        }
    }
    for (i = 0; i < info->inits.len; i++) {
        vec_push(&tmp, method_line(type_name, info->inits.data[i]));
    }
    append_sorted(out, &tmp);
}

static void prop_records(Str type_name, TypeInfo* info, LineVec* out) {
    LineVec tmp;
    size_t i;
    vec_init(&tmp);
    for (i = 0; i < map_len(info->computed); i++) {
        Str name = map_key_at(info->computed, i);
        vec_push(&tmp, prop_line(type_name, name, map_value_at(info->computed, i)));
    }
    for (i = 0; i < map_len(info->static_vars); i++) {
        StaticVarInfo* sv = map_value_at(info->static_vars, i);
        if (sv->is_computed) {
            vec_push(&tmp,
                     prop_line(type_name, map_key_at(info->static_vars, i),
                               sv->computed));
        }
    }
    append_sorted(out, &tmp);
}

static void subscript_records(Str type_name, TypeInfo* info, LineVec* out) {
    LineVec tmp;
    size_t i;
    vec_init(&tmp);
    for (i = 0; i < info->subscripts.len; i++) {
        vec_push(&tmp, subscript_line(type_name, info->subscripts.data[i]));
    }
    append_sorted(out, &tmp);
}

static void case_records(Str type_name, TypeInfo* info, LineVec* out) {
    LineVec tmp;
    size_t i;
    vec_init(&tmp);
    for (i = 0; i < info->enum_cases.len; i++) {
        vec_push(&tmp, case_line(type_name, info->enum_cases.data[i]));
    }
    append_sorted(out, &tmp);
}

static void put_env(Buf* b, StrMap* env) {
    size_t i;
    if (map_len(env) == 0) {
        buf_putc(b, '-');
        return;
    }
    for (i = 0; i < map_len(env); i++) {
        if (i > 0) buf_putc(b, ',');
        put_escaped(b, map_key_at(env, i));
        buf_putc(b, '=');
        buf_put_str(b, render_ty(map_value_at(env, i)));
    }
}

static void put_funcs_summary(Buf* b, FuncVec* funcs) {
    size_t i;
    buf_printf(b, " n=%zu rets=", funcs->len);
    if (funcs->len == 0) {
        buf_putc(b, '-');
        return;
    }
    for (i = 0; i < funcs->len; i++) {
        if (i > 0) buf_putc(b, ',');
        buf_put_str(b, render_ty(funcs->data[i]->ret));
    }
}

static void put_subscripts_summary(Buf* b, SubscriptVec* subs) {
    size_t i;
    buf_printf(b, " n=%zu rets=", subs->len);
    if (subs->len == 0) {
        buf_putc(b, '-');
        return;
    }
    for (i = 0; i < subs->len; i++) {
        if (i > 0) buf_putc(b, ',');
        buf_put_str(b, render_ty(subs->data[i]->ret));
    }
}

/* Unique names of all extension members (reference: set(...) then sorted). */
static StrVec extension_member_names(StrMap* extensions, int statics) {
    StrVec out;
    size_t i;
    vec_init(&out);
    for (i = 0; i < map_len(extensions); i++) {
        ExtensionInfo* ext = map_value_at(extensions, i);
        StrMap* group = statics ? ext->static_funcs : ext->methods;
        size_t j;
        for (j = 0; j < map_len(group); j++) {
            Str name = map_key_at(group, j);
            if (!strvec_contains_str(&out, name)) vec_push(&out, name);
        }
    }
    sort_str_vec(&out);
    return out;
}

/* reference `sorted({f.name for f in info.fields})`. */
static StrVec sorted_field_names(FieldVec* fields) {
    StrVec out;
    size_t i;
    vec_init(&out);
    for (i = 0; i < fields->len; i++) {
        Str name = fields->data[i]->name;
        if (!strvec_contains_str(&out, name)) vec_push(&out, name);
    }
    sort_str_vec(&out);
    return out;
}

static Ty* primitive_ty(const char* tag) {
    if (strcmp(tag, "int") == 0) return INT;
    if (strcmp(tag, "array") == 0) return ty_array(INT);
    if (strcmp(tag, "dict") == 0) return ty_dict(STRING, INT);
    die(0, 0, "internal: unknown primitive probe");
    return UNKNOWN;
}

static LineVec probe_lines(Registry* reg) {
    LineVec out;
    StrVec type_names;
    StrVec ext_methods;
    StrVec ext_statics;
    size_t i;

    vec_init(&out);
    ext_methods = extension_member_names(reg->extensions, 0);
    ext_statics = extension_member_names(reg->extensions, 1);
    type_names = sorted_map_keys(reg->types);

    for (i = 0; i < type_names.len; i++) {
        Str type_name = type_names.data[i];
        TypeInfo* info = map_get(reg->types, type_name);
        size_t nparams = info->generic_params.len;
        Ty** gargs = aalloc((nparams ? nparams : 1) * sizeof *gargs);
        Ty* named_ty;
        StrMap* env;
        StrMap* genv;
        FuncVec inits;
        SubscriptVec subs;
        StrVec field_names;
        StrVec method_names;
        StrVec static_names;
        StrVec prop_names;
        size_t j;
        Buf b;

        for (j = 0; j < nparams; j++) gargs[j] = INT;
        named_ty = ty_named(type_name, gargs, nparams);
        env = registry_type_args_env(reg, named_ty);

        buf_init(&b);
        buf_puts(&b, "PROBE type_args ");
        put_escaped(&b, type_name);
        buf_puts(&b, " env=");
        put_env(&b, env);
        vec_push(&out, buf_cstr(&b));

        buf_init(&b);
        buf_puts(&b, "PROBE ancestors ");
        put_escaped(&b, type_name);
        buf_puts(&b, " chain=");
        {
            TypeInfoVec chain = type_info_ancestors(info);
            size_t c;
            if (chain.len == 0) buf_putc(&b, '-');
            for (c = 0; c < chain.len; c++) {
                if (c > 0) buf_putc(&b, ',');
                put_escaped(&b, chain.data[c]->name);
            }
        }
        vec_push(&out, buf_cstr(&b));

        genv = type_info_generic_env(info);
        buf_init(&b);
        buf_puts(&b, "PROBE generic_env ");
        put_escaped(&b, type_name);
        buf_puts(&b, " env=");
        put_env(&b, genv);
        vec_push(&out, buf_cstr(&b));

        buf_init(&b);
        buf_puts(&b, "PROBE memberwise ");
        put_escaped(&b, type_name);
        buf_putc(&b, ' ');
        buf_putc(&b, registry_has_synthesized_memberwise_init(reg, info) ? '1'
                                                                        : '0');
        vec_push(&out, buf_cstr(&b));

        buf_init(&b);
        buf_puts(&b, "PROBE is_error ");
        put_escaped(&b, type_name);
        buf_putc(&b, ' ');
        buf_putc(&b, registry_is_error_type(reg, named_ty) ? '1' : '0');
        vec_push(&out, buf_cstr(&b));

        inits = registry_find_inits(reg, named_ty);
        buf_init(&b);
        buf_puts(&b, "PROBE find_inits ");
        put_escaped(&b, type_name);
        put_funcs_summary(&b, &inits);
        vec_push(&out, buf_cstr(&b));

        subs = registry_find_subscripts(reg, named_ty);
        buf_init(&b);
        buf_puts(&b, "PROBE find_subscripts ");
        put_escaped(&b, type_name);
        put_subscripts_summary(&b, &subs);
        vec_push(&out, buf_cstr(&b));

        field_names = sorted_field_names(&info->fields);
        for (j = 0; j < field_names.len; j++) {
            buf_init(&b);
            buf_puts(&b, "PROBE field_type ");
            put_escaped(&b, type_name);
            buf_putc(&b, ' ');
            put_escaped(&b, field_names.data[j]);
            buf_puts(&b, " ty=");
            put_opt_ty(&b, registry_field_type(reg, named_ty, field_names.data[j]));
            vec_push(&out, buf_cstr(&b));
        }

        method_names = sorted_map_keys(info->methods);
        for (j = 0; j < method_names.len; j++) {
            FuncVec found = registry_find_methods(reg, named_ty,
                                                  method_names.data[j]);
            buf_init(&b);
            buf_puts(&b, "PROBE find_methods ");
            put_escaped(&b, type_name);
            buf_putc(&b, ' ');
            put_escaped(&b, method_names.data[j]);
            put_funcs_summary(&b, &found);
            vec_push(&out, buf_cstr(&b));
        }

        static_names = sorted_map_keys(info->static_funcs);
        for (j = 0; j < static_names.len; j++) {
            FuncVec found = registry_find_static_methods(
                reg, named_ty, static_names.data[j]);
            buf_init(&b);
            buf_puts(&b, "PROBE find_static_methods ");
            put_escaped(&b, type_name);
            buf_putc(&b, ' ');
            put_escaped(&b, static_names.data[j]);
            put_funcs_summary(&b, &found);
            vec_push(&out, buf_cstr(&b));
        }

        for (j = 0; j < ext_methods.len; j++) {
            FuncVec found =
                registry_find_methods(reg, named_ty, ext_methods.data[j]);
            buf_init(&b);
            buf_puts(&b, "PROBE ext_find_methods ");
            put_escaped(&b, type_name);
            buf_putc(&b, ' ');
            put_escaped(&b, ext_methods.data[j]);
            put_funcs_summary(&b, &found);
            vec_push(&out, buf_cstr(&b));
        }

        for (j = 0; j < ext_statics.len; j++) {
            FuncVec found =
                registry_find_static_methods(reg, named_ty, ext_statics.data[j]);
            buf_init(&b);
            buf_puts(&b, "PROBE ext_find_static_methods ");
            put_escaped(&b, type_name);
            buf_putc(&b, ' ');
            put_escaped(&b, ext_statics.data[j]);
            put_funcs_summary(&b, &found);
            vec_push(&out, buf_cstr(&b));
        }

        prop_names = sorted_map_keys(info->computed);
        for (j = 0; j < prop_names.len; j++) {
            ComputedProp* cp =
                registry_computed_prop(reg, named_ty, prop_names.data[j]);
            buf_init(&b);
            buf_puts(&b, "PROBE computed_prop ");
            put_escaped(&b, type_name);
            buf_putc(&b, ' ');
            put_escaped(&b, prop_names.data[j]);
            buf_puts(&b, " ty=");
            put_opt_ty(&b, cp != NULL ? cp->ty : NULL);
            vec_push(&out, buf_cstr(&b));
        }
    }

    {
        StrVec names = sorted_map_keys(reg->global_funcs);
        for (i = 0; i < names.len; i++) {
            FuncVec found = registry_find_functions(reg, names.data[i]);
            Buf b;
            buf_init(&b);
            buf_puts(&b, "PROBE find_functions ");
            put_escaped(&b, names.data[i]);
            put_funcs_summary(&b, &found);
            vec_push(&out, buf_cstr(&b));
        }
    }
    {
        StrVec keys = sorted_map_keys(reg->operators);
        for (i = 0; i < keys.len; i++) {
            Str key = keys.data[i];
            size_t sp = 0;
            Str fixity;
            Str symbol;
            FuncVec found;
            Buf b;
            while (sp < key.len && key.data[sp] != ' ') sp++;
            fixity = str_slice(key, 0, sp);
            symbol = sp < key.len ? str_slice(key, sp + 1, key.len)
                                  : str_make(NULL, 0);
            found = registry_find_operators(reg, fixity, symbol);
            buf_init(&b);
            buf_puts(&b, "PROBE find_operators ");
            put_escaped(&b, fixity);
            buf_putc(&b, ' ');
            put_escaped(&b, symbol);
            put_funcs_summary(&b, &found);
            vec_push(&out, buf_cstr(&b));
        }
    }
    {
        Buf b;
        buf_init(&b);
        buf_puts(&b, "PROBE main_type name=");
        if (reg->main_type.data != NULL) {
            put_escaped(&b, reg->main_type);
        } else {
            buf_putc(&b, '-');
        }
        vec_push(&out, buf_cstr(&b));
    }
    {
        static const char* const probes[][2] = {
            {"int", "doubled"},
            {"int", "zero"},
            {"array", "second"},
            {"dict", "keys_sorted"},
        };
        size_t p;
        for (p = 0; p < ARRAY_LEN(probes); p++) {
            Ty* prim = primitive_ty(probes[p][0]);
            Str member = str_cstr(probes[p][1]);
            FuncVec found = registry_find_methods(reg, prim, member);
            FuncVec statics = registry_find_static_methods(reg, prim, member);
            Buf b;
            buf_init(&b);
            buf_puts(&b, "PROBE find_methods prim=");
            buf_puts(&b, probes[p][0]);
            buf_putc(&b, ' ');
            put_escaped(&b, member);
            put_funcs_summary(&b, &found);
            vec_push(&out, buf_cstr(&b));

            buf_init(&b);
            buf_puts(&b, "PROBE find_static_methods prim=");
            buf_puts(&b, probes[p][0]);
            buf_putc(&b, ' ');
            put_escaped(&b, member);
            put_funcs_summary(&b, &statics);
            vec_push(&out, buf_cstr(&b));
        }
    }
    sort_line_vec(&out);
    return out;
}

void registry_dump(Registry* reg) {
    LineVec lines;
    StrVec type_names;
    size_t i;

    vec_init(&lines);
    type_names = sorted_map_keys(reg->types);

    {
        LineVec type_lines;
        vec_init(&type_lines);
        for (i = 0; i < type_names.len; i++) {
            vec_push(&type_lines,
                     type_line(map_get(reg->types, type_names.data[i])));
        }
        append_sorted(&lines, &type_lines);
    }
    for (i = 0; i < type_names.len; i++) {
        Str type_name = type_names.data[i];
        TypeInfo* info = map_get(reg->types, type_name);
        field_records(type_name, info, &lines);
        method_records(type_name, info, &lines);
        prop_records(type_name, info, &lines);
        subscript_records(type_name, info, &lines);
        case_records(type_name, info, &lines);
    }
    {
        LineVec tmp;
        vec_init(&tmp);
        for (i = 0; i < map_len(reg->global_funcs); i++) {
            Str name = map_key_at(reg->global_funcs, i);
            FuncVec* funcs = map_value_at(reg->global_funcs, i);
            size_t j;
            for (j = 0; j < funcs->len; j++) {
                FuncInfo* fi = funcs->data[j];
                Buf b;
                buf_init(&b);
                buf_puts(&b, "GLOBALFN ");
                put_escaped(&b, name);
                buf_puts(&b, " labels=");
                put_labels(&b, &fi->params);
                buf_puts(&b, " ret=");
                buf_put_str(&b, render_ty(fi->ret));
                buf_puts(&b, " params=");
                put_ty_list(&b, &fi->param_types);
                put_bool_field(&b, "throws", fi->throws);
                vec_push(&tmp, buf_cstr(&b));
            }
        }
        append_sorted(&lines, &tmp);
    }
    {
        LineVec tmp;
        vec_init(&tmp);
        for (i = 0; i < map_len(reg->global_vars); i++) {
            Str name = map_key_at(reg->global_vars, i);
            Node* decl = map_value_at(reg->global_vars, i);
            Buf b;
            buf_init(&b);
            buf_puts(&b, "GLOBALVAR ");
            put_escaped(&b, name);
            buf_puts(&b, " ty=");
            buf_put_str(&b, render_ty(registry_resolve_type(
                              reg, node_get_node(decl, "ty"), map_new())));
            vec_push(&tmp, buf_cstr(&b));
        }
        append_sorted(&lines, &tmp);
    }
    {
        LineVec tmp;
        vec_init(&tmp);
        for (i = 0; i < map_len(reg->operators); i++) {
            Str key = map_key_at(reg->operators, i);
            FuncVec* funcs = map_value_at(reg->operators, i);
            size_t sp = 0;
            Str fixity;
            Str symbol;
            size_t j;
            while (sp < key.len && key.data[sp] != ' ') sp++;
            fixity = str_slice(key, 0, sp);
            symbol = sp < key.len ? str_slice(key, sp + 1, key.len)
                                  : str_make(NULL, 0);
            for (j = 0; j < funcs->len; j++) {
                FuncInfo* fi = funcs->data[j];
                Buf b;
                buf_init(&b);
                buf_puts(&b, "OPERATOR ");
                put_escaped(&b, fixity);
                buf_putc(&b, ' ');
                put_escaped(&b, symbol);
                buf_puts(&b, " name=");
                put_escaped(&b, fi->name);
                put_bool_field(&b, "static", fi->is_static);
                vec_push(&tmp, buf_cstr(&b));
            }
        }
        append_sorted(&lines, &tmp);
    }
    {
        LineVec tmp;
        vec_init(&tmp);
        for (i = 0; i < map_len(reg->extensions); i++) {
            Str target = map_key_at(reg->extensions, i);
            ExtensionInfo* ext = map_value_at(reg->extensions, i);
            Buf b;
            StrVec names;
            buf_init(&b);
            buf_puts(&b, "EXT ");
            put_escaped(&b, target);
            buf_puts(&b, " methods=");
            names = sorted_map_keys(ext->methods);
            {
                StrVec items;
                size_t j;
                vec_init(&items);
                for (j = 0; j < names.len; j++) {
                    vec_push(&items, escape_str(names.data[j]));
                }
                put_rendered_list(&b, &items);
            }
            buf_puts(&b, " static=");
            names = sorted_map_keys(ext->static_funcs);
            {
                StrVec items;
                size_t j;
                vec_init(&items);
                for (j = 0; j < names.len; j++) {
                    vec_push(&items, escape_str(names.data[j]));
                }
                put_rendered_list(&b, &items);
            }
            buf_puts(&b, " props=");
            names = sorted_map_keys(ext->computed);
            {
                StrVec items;
                size_t j;
                vec_init(&items);
                for (j = 0; j < names.len; j++) {
                    vec_push(&items, escape_str(names.data[j]));
                }
                put_rendered_list(&b, &items);
            }
            buf_printf(&b, " inits=%zu subscripts=%zu", ext->inits.len,
                       ext->subscripts.len);
            vec_push(&tmp, buf_cstr(&b));
        }
        append_sorted(&lines, &tmp);
    }
    {
        LineVec tmp;
        vec_init(&tmp);
        for (i = 0; i < map_len(reg->aliases); i++) {
            Str name = map_key_at(reg->aliases, i);
            Node* alias = map_value_at(reg->aliases, i);
            Buf b;
            buf_init(&b);
            buf_puts(&b, "ALIAS ");
            put_escaped(&b, name);
            buf_puts(&b, " ty=");
            buf_put_str(&b, render_ty(registry_resolve_type(
                              reg, node_get_node(alias, "ty"), map_new())));
            vec_push(&tmp, buf_cstr(&b));
        }
        append_sorted(&lines, &tmp);
    }
    {
        LineVec probes = probe_lines(reg);
        for (i = 0; i < probes.len; i++) vec_push(&lines, probes.data[i]);
    }
    for (i = 0; i < lines.len; i++) {
        fputs(lines.data[i], stdout);
        fputc('\n', stdout);
    }
}

Registry* build_registry(Node* module, const char* filename) {
    Registry* reg = registry_new(module, filename);
    registry_build(reg);
    return reg;
}
