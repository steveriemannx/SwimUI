/* types.h -- the Swim type model and the type registry.
 *
 * Port of `src/swim/types.sw` (the reference model), cross-checked with the
 * verified Swim port `src/swim/types.sw`.  Same struct/function names in
 * snake_case so the three sources can be read side by side.
 *
 * Adaptations to C (see docs/cseed.md and the notes in types.c):
 *
 *   - `Ty` is arena-allocated and treated as immutable after construction;
 *     pointers are shared freely.  the reference implementation's frozen dataclass equality becomes
 *     `types_equal`, and the canonical `ty_to_str` rendering doubles as the
 *     dictionary key (`ty_key`).
 *   - reference `dict`s become insertion-ordered `StrMap`s: `Registry.types`,
 *     `aliases`, `global_funcs`, `global_vars`, `extensions`, `protocols`,
 *     `TypeInfo.methods`/`computed`/`static_funcs`/`static_vars`/`nested`, the
 *     generic environments, and `Registry.operators` (keyed by the canonical
 *     `fixity + " " + symbol` instead of a tuple).
 *   - reference sets become insertion-ordered vectors (`StrVec`); `all_conformances`
 *     de-duplicates in first-seen order like `src/swim/types.sw`.
 *   - reference `None` for an optional string is an empty `Str` with `data == NULL`
 *     (test with `ty_str_none`).  Absent pointers are `NULL`.
 *   - `TypeInfo.static_vars` values are `FieldInfo` *or* `ComputedProp` in
 *     reference; the C map stores a tagged `StaticVarInfo` (the `StaticVarInfo`
 *     base of `src/swim/types.sw`).
 *   - `EnumCaseInfo.raw_value` is `int | str | Expr | None`; `EnumRawValue`
 *     tags the four cases.
 *   - `TypeInfo._superclass_name` (created with `setattr` in the reference implementation) is the
 *     declared field `superclass_name`.
 *   - The diagnostic `hint` argument of `Registry.error` has no call site in
 *     the reference source and is not carried over; an invalid module is an
 *     internal seed error (`die`), because the seed only accepts valid input.
 */
#ifndef CSEED_TYPES_H
#define CSEED_TYPES_H

#include <stddef.h>
#include <stdint.h>

#include "ast.h"
#include "util.h"

/* ------------------------------------------------------------------- Ty --- */

typedef struct Ty Ty;
typedef VEC(Ty*) TyVec;

/* the reference implementation's `Ty`: `kind` is a primitive/container tag or a type kind name;
 * `name` is set for named/generic types; `args` holds element types (array,
 * dict, set, optional, range) or the element types of a tuple; `labels` is
 * parallel to `args` for tuples; function types keep their params and return
 * type in explicit fields (`src/swim/types.sw` makes the same split). */
struct Ty {
    Str kind;
    Str name;
    TyVec args;
    TyVec params; /* kind == "func" */
    Ty* ret;      /* kind == "func" */
    StrVec labels;
};

/* The reference module-level singletons.  They are static storage, never freed. */
extern Ty* const UNKNOWN;
extern Ty* const VOID;
extern Ty* const INT;
extern Ty* const FLOAT;
extern Ty* const BOOL;
extern Ty* const STRING;
extern Ty* const CHAR;
extern Ty* const ANY;

Ty* ty_prim(Str kind);          /* Ty.prim */
Ty* ty_prim_cstr(const char* kind);
Ty* ty_named(Str name, Ty** args, size_t nargs); /* Ty.named */
Ty* ty_named0(Str name);
Ty* ty_generic(Str name);
Ty* ty_array(Ty* elem);
Ty* ty_dict(Ty* key, Ty* value);
Ty* ty_set(Ty* elem);
Ty* ty_optional(Ty* inner);
Ty* ty_tuple(Ty** types, size_t ntypes, Str* labels, size_t nlabels);
Ty* ty_func(Ty** params, size_t nparams, Ty* ret);
Ty* ty_range(Ty* elem);

/* the reference implementation's `Ty.elem` / `.key` / `.value` / `.inner` / `.ret` / `.params`. */
Ty* ty_elem(Ty* ty);
Ty* ty_dict_key(Ty* ty);
Ty* ty_value(Ty* ty);
Ty* ty_inner(Ty* ty);
Ty* ty_ret(Ty* ty);
TyVec ty_params(Ty* ty);

int ty_is_optional(Ty* ty);
int ty_is_void(Ty* ty);
int ty_is_int(Ty* ty);
int ty_is_float(Ty* ty);
int ty_is_named(Ty* ty);
/* `ty->kind == kind`. */
int ty_is(Ty* ty, const char* kind);

Str ty_to_str(Ty* ty); /* canonical reference rendering */
Str ty_key(Ty* ty);    /* == ty_to_str: the canonical dictionary key */
Ty* unwrap_optional(Ty* ty);
Ty* make_optional(Ty* ty);
Ty* substitute(Ty* ty, StrMap* mapping);
int types_equal(Ty* a, Ty* b);
int ty_str_none(Str s); /* reference `s is None` for optional strings */
Str ty_str_or(Str s, const char* fallback); /* reference `s or fallback` */

/* ------------------------------------------------------------ model types -- */

typedef struct FieldInfo FieldInfo;
typedef struct ComputedProp ComputedProp;
typedef struct SubscriptInfo SubscriptInfo;
typedef struct FuncInfo FuncInfo;
typedef struct EnumCaseInfo EnumCaseInfo;
typedef struct ExtensionInfo ExtensionInfo;
typedef struct Registry Registry;

typedef VEC(FieldInfo*) FieldVec;
typedef VEC(FuncInfo*) FuncVec;
typedef VEC(SubscriptInfo*) SubscriptVec;
typedef VEC(EnumCaseInfo*) EnumCaseVec;
typedef struct TypeInfo TypeInfo;
typedef VEC(TypeInfo*) TypeInfoVec;

/* `TypeInfo.static_vars` holds a stored property (`FieldInfo`) or a computed
 * property (`ComputedProp`); `is_computed` is the downcast tag. */
typedef struct StaticVarInfo {
    int is_computed;
    Ty* ty;
    FieldInfo* field;       /* is_computed == 0 */
    ComputedProp* computed; /* is_computed == 1 */
} StaticVarInfo;
typedef VEC(StaticVarInfo*) StaticVarVec;

/* FieldInfo (reference `default` is a C keyword: `default_expr`). */
struct FieldInfo {
    Str name;
    Ty* ty;
    int is_let;
    Node* default_expr;
    TypeInfo* owner;
    int order;
    int is_static;
    int line;
    NodeVec observers; /* willSet/didSet accessor declarations */
    int weak;
    int unowned;
};

/* SubscriptInfo. */
struct SubscriptInfo {
    NodeVec params;
    TyVec param_types;
    Ty* ret;
    NodeVec accessors;
    TypeInfo* owner;
    int is_static;
    Node* decl;
    Str nim_get; /* generated proc names for static subscripts */
    Str nim_set;
};

/* FuncInfo (reference `throws` is a C++ keyword; keep the name). */
struct FuncInfo {
    Str name;
    NodeVec params;
    TyVec param_types;
    Ty* ret;
    TupleVec generics; /* list[(name, constraints)] from the AST */
    NodeVec body;
    TypeInfo* owner; /* NULL for free functions */
    int is_method;
    int is_static;
    int is_mutating;
    int is_init;
    int failable;
    Str failable_mode;   /* NULL data = reference None */
    int is_operator;
    Str operator_fixity; /* NULL data = reference None */
    int throws;
    Node* decl;
    StrMap* generic_env;
    int line;
};

/* ComputedProp. */
struct ComputedProp {
    Str name;
    Ty* ty;
    NodeVec accessors;
    TypeInfo* owner;
    int is_static;
    Node* decl;
};

/* Enum case associated value: reference `(field_name, Ty)`. */
typedef struct EnumCaseAssoc {
    Str name;
    Ty* ty;
} EnumCaseAssoc;
typedef VEC(EnumCaseAssoc) EnumCaseAssocVec;

/* reference `EnumCaseInfo.raw_value` is `int | str | Expr | None`. */
typedef enum {
    ENUM_RAW_NONE = 0,
    ENUM_RAW_INT,
    ENUM_RAW_STRING,
    ENUM_RAW_EXPR
} EnumRawKind;

typedef struct EnumRawValue {
    EnumRawKind kind;
    int64_t int_value;
    Str string_value;
    Node* expr;
} EnumRawValue;

/* EnumCaseInfo. */
struct EnumCaseInfo {
    Str name;
    EnumCaseAssocVec assoc;
    EnumRawValue raw_value;
    int64_t ordinal;
    int has_assoc;
    Node* decl;
    TypeInfo* owner;
};

/* TypeInfo. */
struct TypeInfo {
    Str kind; /* 'struct' | 'class' | 'enum' | 'protocol' */
    Str name;
    Str nim_name;
    TupleVec generic_params; /* list[(name, constraints)] */
    FieldVec fields;
    StrMap* methods;      /* name -> FuncVec* */
    FuncVec inits;
    StrMap* computed;     /* name -> ComputedProp* */
    SubscriptVec subscripts;
    StrMap* static_funcs; /* name -> FuncVec* */
    StrMap* static_vars;  /* name -> StaticVarInfo* */
    StrVec conformances;
    TypeInfo* superclass; /* NULL = reference None */
    Ty* raw_type;         /* NULL = reference None */
    EnumCaseVec enum_cases;
    int is_error;
    Node* decl;
    int is_builtin;
    TypeInfo* parent;
    StrMap* nested; /* leaf name -> TypeInfo* */
    Node* deinit;
    Str superclass_name; /* the reference implementation's dynamic `_superclass_name`; NULL = None */
};

/* ExtensionInfo. */
struct ExtensionInfo {
    Str target_name;
    StrMap* methods;      /* name -> FuncVec* */
    StrMap* static_funcs; /* name -> FuncVec* */
    StrMap* computed;     /* name -> ComputedProp* */
    FuncVec inits;
    SubscriptVec subscripts;
};

/* ---------------------------------------------------------------- Registry -- */

struct Registry {
    Node* module;
    Str filename;
    StrMap* types;        /* name -> TypeInfo* */
    StrMap* aliases;      /* name -> TypeAliasDecl node */
    StrMap* global_funcs; /* name -> FuncVec* */
    StrMap* operators;    /* "fixity symbol" -> FuncVec* */
    StrMap* global_vars;  /* name -> VarDecl node */
    StrMap* extensions;   /* target -> ExtensionInfo* */
    StrMap* protocols;    /* name -> TypeInfo* */
    Str main_type;        /* NULL data = reference None */
};

/* the reference implementation's `build_registry(module, filename)`: construct and build. */
Registry* build_registry(Node* module, const char* filename);

/* ------------------------------------------------------ TypeInfo helpers --- */

int type_info_is_generic(TypeInfo* info);
StrMap* type_info_generic_env(TypeInfo* info);
TypeInfoVec type_info_ancestors(TypeInfo* info);
int field_info_is_observed(FieldInfo* f);
int subscript_info_has_setter(SubscriptInfo* si);
FieldInfo* type_info_field(TypeInfo* info, Str name);
FuncVec type_info_method(TypeInfo* info, Str name);
EnumCaseInfo* type_info_enum_case(TypeInfo* info, Str name);
StrVec type_info_all_conformances(TypeInfo* info); /* first-seen order */

/* ------------------------------------------------------ Registry methods --- */

void registry_error(Registry* reg, Str msg, Node* node);
void registry_validate_attributes(Registry* reg, Node* node);
void registry_validate_conformance(Registry* reg, Str name, Node* node);

Ty* registry_resolve_type(Registry* reg, Node* node, StrMap* env);
TypeInfo* registry_type_info(Registry* reg, Ty* ty);
StrMap* registry_type_args_env(Registry* reg, Ty* ty);
Ty* registry_field_type(Registry* reg, Ty* ty, Str name);
FieldInfo* registry_field_info(Registry* reg, Ty* ty, Str name);
ComputedProp* registry_computed_prop(Registry* reg, Ty* ty, Str name);
FuncVec registry_find_methods(Registry* reg, Ty* ty, Str name);
FuncVec registry_find_static_methods(Registry* reg, Ty* ty, Str name);
FuncVec registry_find_operators(Registry* reg, Str fixity, Str symbol);
FuncVec registry_find_functions(Registry* reg, Str name);
FuncVec registry_find_inits(Registry* reg, Ty* ty);
SubscriptVec registry_find_subscripts(Registry* reg, Ty* ty);
int registry_has_synthesized_memberwise_init(Registry* reg, TypeInfo* info);
int registry_is_error_type(Registry* reg, Ty* ty);
Ty* registry_resolve_type_str(Registry* reg, Str name, StrMap* env);

/* The canonical registry dump (same text as `dump_registry` in
 * tests/bootstrap/cseed_codegen_diff.sh); used by `cseed typedump`. */
void registry_dump(Registry* reg);

#endif /* CSEED_TYPES_H */
