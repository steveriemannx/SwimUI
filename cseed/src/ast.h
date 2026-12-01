/* ast.h -- the generic AST node model and canonical dumper.
 *
 * Mirrors `src/swim/ast.sw`: instead of one C struct per dataclass the
 * seed has a single `Node` with a kind tag, `line`/`col`, a node id and a small
 * set of *generic* field slots grouped by value shape:
 *
 *   strs[]      strings                  (name, text, op, kind, ...)
 *   optstrs[]   nullable strings         (label, fixity, superclass, ...)
 *   bools[]     booleans                 (is_let, optional, has_parens, ...)
 *   nodes[]     child nodes              (base, expr, ret, ...)
 *   lists[]     node lists               (params, body, members, ...)
 *   slists[]    string lists             (conformances, names, ...)
 *   tlists[]    tuple lists              (generic_params, bindings, pairs, ...)
 *
 * Which field name lands in which slot (and in which order it is dumped) is
 * described by a per-kind schema table (`ast.c`); the canonical dump walks that
 * table and prints the *reference* field names in *dataclass field order* so
 * `tests/bootstrap/cseed_parser_diff.sh` can compare the two trees byte for
 * byte.  `line`/`col` go in the header and `id` is never dumped.
 *
 * Fields are set by name (`node_set_str(n, "name", s)`); a name that does not
 * exist on that kind, or a value of the wrong shape, is an internal error
 * (`die`), which keeps typos from silently producing an equal-looking dump.
 *
 * Memory is arena/leak style: nodes are never freed (docs/cseed.md).
 */
#ifndef CSEED_AST_H
#define CSEED_AST_H

#include "util.h"

/* Node kinds: one per dataclass in src/swim/ast.sw (the abstract bases
 * Node/TypeNode/Expr/Pattern/Stmt/Decl/CondBinding... are listed too so the
 * schema table is complete, but the parser never instantiates them). */
typedef enum {
    NK_NODE,
    NK_TYPE_NODE,
    NK_NAMED_TYPE,
    NK_ARRAY_TYPE,
    NK_DICT_TYPE,
    NK_OPTIONAL_TYPE,
    NK_TUPLE_TYPE,
    NK_FUNC_TYPE,
    NK_INOUT_TYPE,
    NK_EXPR,
    NK_INT_LIT,
    NK_FLOAT_LIT,
    NK_BOOL_LIT,
    NK_STRING_LIT,
    NK_NIL_LIT,
    NK_MAGIC_LIT,
    NK_IDENT,
    NK_SELF_EXPR,
    NK_SUPER_EXPR,
    NK_MEMBER_EXPR,
    NK_CALL_ARG,
    NK_CALL_EXPR,
    NK_SUBSCRIPT_EXPR,
    NK_BINARY_EXPR,
    NK_UNARY_EXPR,
    NK_TERNARY_EXPR,
    NK_FORCE_EXPR,
    NK_CLOSURE_PARAM,
    NK_CLOSURE_EXPR,
    NK_ARRAY_LIT,
    NK_DICT_LIT,
    NK_TUPLE_LIT,
    NK_CAST_EXPR,
    NK_TYPE_CHECK_EXPR,
    NK_TRY_EXPR,
    NK_GENERIC_REF_EXPR,
    NK_CASE_REF_EXPR,
    NK_ASSIGN_EXPR,
    NK_PATTERN,
    NK_WILDCARD_PATTERN,
    NK_LITERAL_PATTERN,
    NK_RANGE_PATTERN,
    NK_IS_PATTERN,
    NK_BINDING_PATTERN,
    NK_ENUM_CASE_PATTERN,
    NK_COND_BINDING,
    NK_COND_EXPR,
    NK_CASE_COND,
    NK_STMT,
    NK_EXPR_STMT,
    NK_VAR_STMT,
    NK_IF_STMT,
    NK_GUARD_STMT,
    NK_WHILE_STMT,
    NK_REPEAT_STMT,
    NK_FOR_STMT,
    NK_CASE_CLAUSE,
    NK_SWITCH_STMT,
    NK_RETURN_STMT,
    NK_BREAK_STMT,
    NK_CONTINUE_STMT,
    NK_FALLTHROUGH_STMT,
    NK_THROW_STMT,
    NK_DEFER_STMT,
    NK_DO_STMT,
    NK_CATCH_CLAUSE,
    NK_LABELED_STMT,
    NK_DECL,
    NK_PARAM,
    NK_IMPORT_DECL,
    NK_TYPE_ALIAS_DECL,
    NK_FUNC_DECL,
    NK_OPERATOR_DECL,
    NK_PRECEDENCE_GROUP_DECL,
    NK_POSTFIX_EXPR,
    NK_INIT_DECL,
    NK_DEINIT_DECL,
    NK_ACCESSOR_DECL,
    NK_VAR_DECL,
    NK_SUBSCRIPT_DECL,
    NK_ENUM_CASE,
    NK_STRUCT_DECL,
    NK_CLASS_DECL,
    NK_ENUM_DECL,
    NK_PROTOCOL_DECL,
    NK_EXTENSION_DECL,
    NK_MODULE,
    NK_COUNT
} NodeKind;

/* Generic slot counts (largest number of same-shaped fields on any one kind;
 * see the schema table in ast.c). */
#define AST_STR_SLOTS 3
#define AST_OPTSTR_SLOTS 2
#define AST_BOOL_SLOTS 4
#define AST_NODE_SLOTS 4
#define AST_LIST_SLOTS 4

typedef struct Node Node;

typedef VEC(Node*) NodeVec;

/* ---- tuples (the reference implementation's fixed-shape tuples in AST payloads) ---------------
 *
 *   ("text", s) / ("expr", expr)      StringLit.parts
 *   (name, [constraints])             *Decl.generic_params
 *   (label, TypeNode)                 TupleType.elements, TupleLit.items
 *   (key, value)                      DictLit.pairs
 *   (label, binding, kind)            EnumCasePattern.bindings
 */
#define TE_NULL 0
#define TE_STR 1
#define TE_NODE 2
#define TE_STRS 3

typedef struct TupleElem {
    unsigned char kind;
    Str s;       /* TE_STR */
    Node* n;     /* TE_NODE */
    StrVec strs; /* TE_STRS */
} TupleElem;

typedef struct Tuple {
    TupleElem e[3];
    int n;
} Tuple;

typedef VEC(Tuple) TupleVec;

struct Node {
    NodeKind kind;
    int line;
    int col;
    long id; /* the reference implementation's id(node); never dumped (C3/C4 may need it) */
    Str strs[AST_STR_SLOTS];
    Str optstrs[AST_OPTSTR_SLOTS]; /* empty `data` = None */
    int bools[AST_BOOL_SLOTS];
    Node* nodes[AST_NODE_SLOTS];
    NodeVec lists[AST_LIST_SLOTS];
    StrVec slists[AST_LIST_SLOTS];
    TupleVec tlists[AST_LIST_SLOTS];
};

/* ------------------------------------------------------------------ nodes -- */

Node* node_new(NodeKind kind, int line, int col);
const char* node_kind_name(const Node* n);

/* Field setters/getters; `field` is the reference dataclass field name. */
void node_set_str(Node* n, const char* field, Str v);
void node_set_opt_str(Node* n, const char* field, Str v);
void node_set_null_str(Node* n, const char* field);
void node_set_bool(Node* n, const char* field, int v);
void node_set_node(Node* n, const char* field, Node* v);
void node_set_nodes(Node* n, const char* field, NodeVec v);
void node_set_strs(Node* n, const char* field, StrVec v);
void node_set_tuples(Node* n, const char* field, TupleVec v);

/* Append helpers for the list-shaped fields (parse_block & friends). */
void node_add_node(Node* n, const char* field, Node* v);
void node_add_str(Node* n, const char* field, Str v);
void node_add_tuple(Node* n, const char* field, Tuple t);

Node* node_get_node(Node* n, const char* field);
int node_get_bool(Node* n, const char* field);
Str node_get_str(Node* n, const char* field);
/* `data == NULL` when the field is the reference implementation's None. */
Str node_get_opt_str(Node* n, const char* field);
NodeVec* node_get_nodes(Node* n, const char* field);
StrVec* node_get_strs(Node* n, const char* field);
TupleVec* node_get_tuples(Node* n, const char* field);

/* ---------------------------------------------------------------- tuples -- */

Tuple tuple_ss(Str a, Str b);                          /* (a, b) */
Tuple tuple_sn(Str a, Node* b);                        /* (a, node) */
Tuple tuple_osn(int has_a, Str a, Node* b);            /* (a|None, node) */
Tuple tuple_nn(Node* a, Node* b);                      /* (node, node) */
Tuple tuple_oos(int has_a, Str a, int has_b, Str b,
                Str c);                                /* (a|None, b|None, c) */
Tuple tuple_s_strs(Str a, StrVec b);                   /* (a, [str]) */

/* ------------------------------------------------------------ canonical dump
 *
 * Prints the reference-oracle dump (`tests/bootstrap/cseed_parser_diff.sh`'s
 * `dump_node`) to stdout: `Kind(line=N, col=C,\n  field=..., ...)`, two spaces
 * per nesting level, strings byte-escaped with `\xHH` for anything outside
 * 0x20..0x7E (backslash is `\x5C`, `"` stays verbatim), `null`, `true`/`false`,
 * `[a, b]` lists with one item per line and `(a, b)` tuples.  A trailing
 * newline ends the record. */
void ast_dump(Node* root);

#endif /* CSEED_AST_H */
