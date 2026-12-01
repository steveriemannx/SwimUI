/* ast.c -- generic AST node storage, per-kind schema, canonical dumper.
 *
 * The schema tables below are a direct transcription of
 * `src/swim/ast.sw`: one row per dataclass, fields in dataclass order
 * with the inherited `line`/`col` omitted (they live in the dump header).
 * Note the reference "type annotation lies" that the dump exposes: the six
 * conformance/superclass slots (`StructDecl.conformances`,
 * `ClassDecl.conformances`, `EnumDecl.conformances`,
 * `ProtocolDecl.inherits`, `ExtensionDecl.conformances` and
 * `ClassDecl.superclass`) actually hold `TypeNode`s at parse time -- the
 * parser assigns the result of `parse_inheritance_list()`, which is a list of
 * types -- so they are FT_NODES / FT_NODE here, not string lists and not
 * `null`-only.  `src/swim/ast.sw` documents the same discrepancy (see its
 * Parsed*Decl note there).
 */
#include "ast.h"

#include <stdio.h>
#include <string.h>

/* Field value shapes. */
#define FT_STR 0
#define FT_OPTSTR 1
#define FT_BOOL 2
#define FT_NODE 3
#define FT_NODES 4
#define FT_STRS 5
#define FT_TUPS 6

typedef struct FieldSpec {
    const char* name;
    unsigned char type;
    unsigned char slot; /* assigned by ast_init */
} FieldSpec;

typedef struct KindSchema {
    NodeKind kind;
    const char* name;
    FieldSpec* fields;
    int nfields;
} KindSchema;

#define FS(name_, type_) {name_, type_, 0}
#define SCHEMA(kind_, name_, arr_)                                           \
    {kind_, name_, arr_, (int)(sizeof(arr_) / sizeof((arr_)[0]))}
#define SCHEMA_EMPTY(kind_, name_) {kind_, name_, NULL, 0}

/* ------------------------------------------------------------------------- */
/* Schema tables (src/swim/ast.sw field order)                        */
/* ------------------------------------------------------------------------- */

static FieldSpec f_NamedType[] = {FS("name", FT_STR), FS("args", FT_NODES)};
static FieldSpec f_ArrayType[] = {FS("elem", FT_NODE)};
static FieldSpec f_DictType[] = {FS("key", FT_NODE), FS("value", FT_NODE)};
static FieldSpec f_OptionalType[] = {FS("inner", FT_NODE)};
static FieldSpec f_TupleType[] = {FS("elements", FT_TUPS)};
static FieldSpec f_FuncType[] = {FS("params", FT_NODES), FS("ret", FT_NODE)};
static FieldSpec f_InoutType[] = {FS("inner", FT_NODE)};

static FieldSpec f_IntLit[] = {FS("text", FT_STR)};
static FieldSpec f_FloatLit[] = {FS("text", FT_STR)};
static FieldSpec f_BoolLit[] = {FS("value", FT_BOOL)};
static FieldSpec f_StringLit[] = {FS("parts", FT_TUPS)};
static FieldSpec f_MagicLit[] = {FS("kind", FT_STR)};
static FieldSpec f_Ident[] = {FS("name", FT_STR)};
static FieldSpec f_MemberExpr[] = {FS("base", FT_NODE), FS("name", FT_STR),
                                   FS("optional", FT_BOOL)};
static FieldSpec f_CallArg[] = {FS("label", FT_OPTSTR), FS("expr", FT_NODE)};
static FieldSpec f_CallExpr[] = {
    FS("callee", FT_NODE), FS("args", FT_NODES),
    FS("trailing_closure", FT_NODE), FS("generic_args", FT_NODES)};
static FieldSpec f_SubscriptExpr[] = {FS("base", FT_NODE), FS("args", FT_NODES),
                                      FS("optional", FT_BOOL)};
static FieldSpec f_BinaryExpr[] = {FS("op", FT_STR), FS("left", FT_NODE),
                                   FS("right", FT_NODE)};
static FieldSpec f_UnaryExpr[] = {FS("op", FT_STR), FS("operand", FT_NODE)};
static FieldSpec f_TernaryExpr[] = {FS("cond", FT_NODE),
                                    FS("then_expr", FT_NODE),
                                    FS("else_expr", FT_NODE)};
static FieldSpec f_ForceExpr[] = {FS("operand", FT_NODE)};
static FieldSpec f_ClosureParam[] = {FS("name", FT_STR), FS("ty", FT_NODE)};
static FieldSpec f_ClosureExpr[] = {
    FS("params", FT_NODES),          FS("ret_type", FT_NODE),
    FS("body", FT_NODES),            FS("implicit_return", FT_BOOL),
    FS("uses_implicit_params", FT_BOOL), FS("has_signature", FT_BOOL)};
static FieldSpec f_ArrayLit[] = {FS("items", FT_NODES)};
static FieldSpec f_DictLit[] = {FS("pairs", FT_TUPS)};
static FieldSpec f_TupleLit[] = {FS("items", FT_TUPS)};
static FieldSpec f_CastExpr[] = {FS("expr", FT_NODE), FS("ty", FT_NODE),
                                 FS("mode", FT_STR)};
static FieldSpec f_TypeCheckExpr[] = {FS("expr", FT_NODE), FS("ty", FT_NODE)};
static FieldSpec f_TryExpr[] = {FS("mode", FT_STR), FS("expr", FT_NODE)};
static FieldSpec f_GenericRefExpr[] = {FS("name", FT_STR),
                                       FS("args", FT_NODES)};
static FieldSpec f_CaseRefExpr[] = {FS("name", FT_STR), FS("args", FT_NODES)};
static FieldSpec f_AssignExpr[] = {FS("target", FT_NODE), FS("op", FT_STR),
                                   FS("value", FT_NODE)};

static FieldSpec f_LiteralPattern[] = {FS("expr", FT_NODE)};
static FieldSpec f_RangePattern[] = {FS("low", FT_NODE), FS("high", FT_NODE),
                                     FS("closed", FT_BOOL)};
static FieldSpec f_IsPattern[] = {FS("ty", FT_NODE)};
static FieldSpec f_BindingPattern[] = {FS("kind", FT_STR), FS("name", FT_STR),
                                       FS("optional_unwrap", FT_BOOL)};
static FieldSpec f_EnumCasePattern[] = {
    FS("case_name", FT_STR), FS("bindings", FT_TUPS), FS("has_parens", FT_BOOL),
    FS("optional_unwrap", FT_BOOL)};

static FieldSpec f_CondBinding[] = {FS("kind", FT_STR), FS("name", FT_STR),
                                    FS("expr", FT_NODE)};
static FieldSpec f_CondExpr[] = {FS("expr", FT_NODE)};
static FieldSpec f_CaseCond[] = {FS("pattern", FT_NODE), FS("expr", FT_NODE)};

static FieldSpec f_ExprStmt[] = {FS("expr", FT_NODE)};
static FieldSpec f_VarStmt[] = {FS("name", FT_STR), FS("is_let", FT_BOOL),
                                FS("ty", FT_NODE), FS("init", FT_NODE),
                                FS("names", FT_STRS)};
static FieldSpec f_IfStmt[] = {FS("conditions", FT_NODES),
                               FS("then_body", FT_NODES),
                               FS("else_body", FT_NODES)};
static FieldSpec f_GuardStmt[] = {FS("conditions", FT_NODES),
                                  FS("else_body", FT_NODES)};
static FieldSpec f_WhileStmt[] = {FS("conditions", FT_NODES),
                                  FS("body", FT_NODES)};
static FieldSpec f_RepeatStmt[] = {FS("body", FT_NODES),
                                   FS("condition", FT_NODE)};
static FieldSpec f_ForStmt[] = {FS("names", FT_STRS), FS("iterable", FT_NODE),
                                FS("where_cond", FT_NODE), FS("body", FT_NODES),
                                FS("pattern", FT_NODE)};
static FieldSpec f_CaseClause[] = {FS("patterns", FT_NODES),
                                   FS("where_cond", FT_NODE),
                                   FS("body", FT_NODES),
                                   FS("is_default", FT_BOOL)};
static FieldSpec f_SwitchStmt[] = {FS("subject", FT_NODE),
                                   FS("cases", FT_NODES)};
static FieldSpec f_ReturnStmt[] = {FS("expr", FT_NODE)};
static FieldSpec f_BreakStmt[] = {FS("label", FT_OPTSTR)};
static FieldSpec f_ContinueStmt[] = {FS("label", FT_OPTSTR)};
static FieldSpec f_ThrowStmt[] = {FS("expr", FT_NODE)};
static FieldSpec f_DeferStmt[] = {FS("body", FT_NODES)};
static FieldSpec f_DoStmt[] = {FS("body", FT_NODES), FS("catches", FT_NODES)};
static FieldSpec f_CatchClause[] = {FS("patterns", FT_NODES),
                                    FS("name", FT_OPTSTR), FS("body", FT_NODES),
                                    FS("is_default", FT_BOOL)};
static FieldSpec f_LabeledStmt[] = {FS("label", FT_STR), FS("stmt", FT_NODE)};

static FieldSpec f_Decl[] = {FS("modifiers", FT_STRS),
                             FS("attributes", FT_STRS)};
static FieldSpec f_Param[] = {
    FS("label", FT_OPTSTR), FS("name", FT_STR),   FS("ty", FT_NODE),
    FS("default", FT_NODE), FS("is_inout", FT_BOOL), FS("is_variadic", FT_BOOL)};
static FieldSpec f_ImportDecl[] = {FS("modifiers", FT_STRS),
                                   FS("attributes", FT_STRS),
                                   FS("path", FT_STR)};
static FieldSpec f_TypeAliasDecl[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("name", FT_STR),
    FS("generic_params", FT_TUPS), FS("ty", FT_NODE)};
static FieldSpec f_FuncDecl[] = {
    FS("modifiers", FT_STRS),      FS("attributes", FT_STRS),
    FS("name", FT_STR),            FS("generic_params", FT_TUPS),
    FS("params", FT_NODES),        FS("ret", FT_NODE),
    FS("body", FT_NODES),          FS("owner", FT_NODE),
    FS("is_operator", FT_BOOL),    FS("fixity", FT_OPTSTR)};
static FieldSpec f_OperatorDecl[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("fixity", FT_STR),
    FS("symbol", FT_STR),     FS("precedence_group", FT_OPTSTR)};
static FieldSpec f_PrecedenceGroupDecl[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("name", FT_STR),
    FS("associativity", FT_STR), FS("higher_than", FT_STRS),
    FS("lower_than", FT_STRS), FS("assignment", FT_BOOL)};
static FieldSpec f_PostfixExpr[] = {FS("op", FT_STR), FS("operand", FT_NODE)};
static FieldSpec f_InitDecl[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("params", FT_NODES),
    FS("body", FT_NODES),     FS("failable", FT_BOOL),
    FS("failable_mode", FT_OPTSTR), FS("owner", FT_NODE)};
static FieldSpec f_DeinitDecl[] = {FS("modifiers", FT_STRS),
                                   FS("attributes", FT_STRS),
                                   FS("body", FT_NODES), FS("owner", FT_NODE)};
static FieldSpec f_AccessorDecl[] = {FS("kind", FT_STR), FS("body", FT_NODES),
                                     FS("param", FT_OPTSTR)};
static FieldSpec f_VarDecl[] = {
    FS("modifiers", FT_STRS),      FS("attributes", FT_STRS),
    FS("name", FT_STR),            FS("is_let", FT_BOOL),
    FS("ty", FT_NODE),             FS("init", FT_NODE),
    FS("accessors", FT_NODES),     FS("property_observers", FT_NODES),
    FS("owner", FT_NODE)};
static FieldSpec f_SubscriptDecl[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("params", FT_NODES),
    FS("ret", FT_NODE),       FS("accessors", FT_NODES), FS("owner", FT_NODE)};
static FieldSpec f_EnumCase[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("name", FT_STR),
    FS("assoc_params", FT_NODES), FS("raw_value", FT_NODE)};
static FieldSpec f_StructDecl[] = {
    FS("modifiers", FT_STRS),   FS("attributes", FT_STRS), FS("name", FT_STR),
    FS("generic_params", FT_TUPS), FS("conformances", FT_NODES),
    FS("members", FT_NODES),    FS("is_extension", FT_BOOL)};
static FieldSpec f_ClassDecl[] = {
    FS("modifiers", FT_STRS),   FS("attributes", FT_STRS), FS("name", FT_STR),
    FS("generic_params", FT_TUPS), FS("superclass", FT_NODE),
    FS("conformances", FT_NODES), FS("members", FT_NODES)};
static FieldSpec f_EnumDecl[] = {
    FS("modifiers", FT_STRS),   FS("attributes", FT_STRS), FS("name", FT_STR),
    FS("generic_params", FT_TUPS), FS("raw_type", FT_NODE),
    FS("conformances", FT_NODES), FS("cases", FT_NODES),
    FS("members", FT_NODES)};
static FieldSpec f_ProtocolDecl[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("name", FT_STR),
    FS("inherits", FT_NODES), FS("members", FT_NODES)};
static FieldSpec f_ExtensionDecl[] = {
    FS("modifiers", FT_STRS), FS("attributes", FT_STRS), FS("target", FT_NODE),
    FS("conformances", FT_NODES), FS("members", FT_NODES)};
static FieldSpec f_Module[] = {FS("decls", FT_NODES),
                               FS("statements", FT_NODES),
                               FS("top_items", FT_NODES),
                               FS("filename", FT_STR)};

static KindSchema g_schemas[] = {
    SCHEMA_EMPTY(NK_NODE, "Node"),
    SCHEMA_EMPTY(NK_TYPE_NODE, "TypeNode"),
    SCHEMA(NK_NAMED_TYPE, "NamedType", f_NamedType),
    SCHEMA(NK_ARRAY_TYPE, "ArrayType", f_ArrayType),
    SCHEMA(NK_DICT_TYPE, "DictType", f_DictType),
    SCHEMA(NK_OPTIONAL_TYPE, "OptionalType", f_OptionalType),
    SCHEMA(NK_TUPLE_TYPE, "TupleType", f_TupleType),
    SCHEMA(NK_FUNC_TYPE, "FuncType", f_FuncType),
    SCHEMA(NK_INOUT_TYPE, "InoutType", f_InoutType),
    SCHEMA_EMPTY(NK_EXPR, "Expr"),
    SCHEMA(NK_INT_LIT, "IntLit", f_IntLit),
    SCHEMA(NK_FLOAT_LIT, "FloatLit", f_FloatLit),
    SCHEMA(NK_BOOL_LIT, "BoolLit", f_BoolLit),
    SCHEMA(NK_STRING_LIT, "StringLit", f_StringLit),
    SCHEMA_EMPTY(NK_NIL_LIT, "NilLit"),
    SCHEMA(NK_MAGIC_LIT, "MagicLit", f_MagicLit),
    SCHEMA(NK_IDENT, "Ident", f_Ident),
    SCHEMA_EMPTY(NK_SELF_EXPR, "SelfExpr"),
    SCHEMA_EMPTY(NK_SUPER_EXPR, "SuperExpr"),
    SCHEMA(NK_MEMBER_EXPR, "MemberExpr", f_MemberExpr),
    SCHEMA(NK_CALL_ARG, "CallArg", f_CallArg),
    SCHEMA(NK_CALL_EXPR, "CallExpr", f_CallExpr),
    SCHEMA(NK_SUBSCRIPT_EXPR, "SubscriptExpr", f_SubscriptExpr),
    SCHEMA(NK_BINARY_EXPR, "BinaryExpr", f_BinaryExpr),
    SCHEMA(NK_UNARY_EXPR, "UnaryExpr", f_UnaryExpr),
    SCHEMA(NK_TERNARY_EXPR, "TernaryExpr", f_TernaryExpr),
    SCHEMA(NK_FORCE_EXPR, "ForceExpr", f_ForceExpr),
    SCHEMA(NK_CLOSURE_PARAM, "ClosureParam", f_ClosureParam),
    SCHEMA(NK_CLOSURE_EXPR, "ClosureExpr", f_ClosureExpr),
    SCHEMA(NK_ARRAY_LIT, "ArrayLit", f_ArrayLit),
    SCHEMA(NK_DICT_LIT, "DictLit", f_DictLit),
    SCHEMA(NK_TUPLE_LIT, "TupleLit", f_TupleLit),
    SCHEMA(NK_CAST_EXPR, "CastExpr", f_CastExpr),
    SCHEMA(NK_TYPE_CHECK_EXPR, "TypeCheckExpr", f_TypeCheckExpr),
    SCHEMA(NK_TRY_EXPR, "TryExpr", f_TryExpr),
    SCHEMA(NK_GENERIC_REF_EXPR, "GenericRefExpr", f_GenericRefExpr),
    SCHEMA(NK_CASE_REF_EXPR, "CaseRefExpr", f_CaseRefExpr),
    SCHEMA(NK_ASSIGN_EXPR, "AssignExpr", f_AssignExpr),
    SCHEMA_EMPTY(NK_PATTERN, "Pattern"),
    SCHEMA_EMPTY(NK_WILDCARD_PATTERN, "WildcardPattern"),
    SCHEMA(NK_LITERAL_PATTERN, "LiteralPattern", f_LiteralPattern),
    SCHEMA(NK_RANGE_PATTERN, "RangePattern", f_RangePattern),
    SCHEMA(NK_IS_PATTERN, "IsPattern", f_IsPattern),
    SCHEMA(NK_BINDING_PATTERN, "BindingPattern", f_BindingPattern),
    SCHEMA(NK_ENUM_CASE_PATTERN, "EnumCasePattern", f_EnumCasePattern),
    SCHEMA(NK_COND_BINDING, "CondBinding", f_CondBinding),
    SCHEMA(NK_COND_EXPR, "CondExpr", f_CondExpr),
    SCHEMA(NK_CASE_COND, "CaseCond", f_CaseCond),
    SCHEMA_EMPTY(NK_STMT, "Stmt"),
    SCHEMA(NK_EXPR_STMT, "ExprStmt", f_ExprStmt),
    SCHEMA(NK_VAR_STMT, "VarStmt", f_VarStmt),
    SCHEMA(NK_IF_STMT, "IfStmt", f_IfStmt),
    SCHEMA(NK_GUARD_STMT, "GuardStmt", f_GuardStmt),
    SCHEMA(NK_WHILE_STMT, "WhileStmt", f_WhileStmt),
    SCHEMA(NK_REPEAT_STMT, "RepeatStmt", f_RepeatStmt),
    SCHEMA(NK_FOR_STMT, "ForStmt", f_ForStmt),
    SCHEMA(NK_CASE_CLAUSE, "CaseClause", f_CaseClause),
    SCHEMA(NK_SWITCH_STMT, "SwitchStmt", f_SwitchStmt),
    SCHEMA(NK_RETURN_STMT, "ReturnStmt", f_ReturnStmt),
    SCHEMA(NK_BREAK_STMT, "BreakStmt", f_BreakStmt),
    SCHEMA(NK_CONTINUE_STMT, "ContinueStmt", f_ContinueStmt),
    SCHEMA_EMPTY(NK_FALLTHROUGH_STMT, "FallthroughStmt"),
    SCHEMA(NK_THROW_STMT, "ThrowStmt", f_ThrowStmt),
    SCHEMA(NK_DEFER_STMT, "DeferStmt", f_DeferStmt),
    SCHEMA(NK_DO_STMT, "DoStmt", f_DoStmt),
    SCHEMA(NK_CATCH_CLAUSE, "CatchClause", f_CatchClause),
    SCHEMA(NK_LABELED_STMT, "LabeledStmt", f_LabeledStmt),
    SCHEMA(NK_DECL, "Decl", f_Decl),
    SCHEMA(NK_PARAM, "Param", f_Param),
    SCHEMA(NK_IMPORT_DECL, "ImportDecl", f_ImportDecl),
    SCHEMA(NK_TYPE_ALIAS_DECL, "TypeAliasDecl", f_TypeAliasDecl),
    SCHEMA(NK_FUNC_DECL, "FuncDecl", f_FuncDecl),
    SCHEMA(NK_OPERATOR_DECL, "OperatorDecl", f_OperatorDecl),
    SCHEMA(NK_PRECEDENCE_GROUP_DECL, "PrecedenceGroupDecl",
           f_PrecedenceGroupDecl),
    SCHEMA(NK_POSTFIX_EXPR, "PostfixExpr", f_PostfixExpr),
    SCHEMA(NK_INIT_DECL, "InitDecl", f_InitDecl),
    SCHEMA(NK_DEINIT_DECL, "DeinitDecl", f_DeinitDecl),
    SCHEMA(NK_ACCESSOR_DECL, "AccessorDecl", f_AccessorDecl),
    SCHEMA(NK_VAR_DECL, "VarDecl", f_VarDecl),
    SCHEMA(NK_SUBSCRIPT_DECL, "SubscriptDecl", f_SubscriptDecl),
    SCHEMA(NK_ENUM_CASE, "EnumCase", f_EnumCase),
    SCHEMA(NK_STRUCT_DECL, "StructDecl", f_StructDecl),
    SCHEMA(NK_CLASS_DECL, "ClassDecl", f_ClassDecl),
    SCHEMA(NK_ENUM_DECL, "EnumDecl", f_EnumDecl),
    SCHEMA(NK_PROTOCOL_DECL, "ProtocolDecl", f_ProtocolDecl),
    SCHEMA(NK_EXTENSION_DECL, "ExtensionDecl", f_ExtensionDecl),
    SCHEMA(NK_MODULE, "Module", f_Module),
};

static KindSchema* g_by_kind[NK_COUNT];
static int g_ast_ready = 0;
static long g_node_id = 0;

/* ------------------------------------------------------------------------- */
/* Init                                                                      */
/* ------------------------------------------------------------------------- */

static void ast_init(void) {
    size_t s;
    if (g_ast_ready) return;
    g_ast_ready = 1;
    for (s = 0; s < sizeof(g_schemas) / sizeof(g_schemas[0]); s++) {
        KindSchema* ks = &g_schemas[s];
        int counters[7] = {0, 0, 0, 0, 0, 0, 0};
        int i;
        if ((int)ks->kind < 0 || ks->kind >= NK_COUNT)
            die(0, 0, "internal: schema kind out of range");
        if (g_by_kind[ks->kind]) die(0, 0, "internal: duplicate AST schema");
        g_by_kind[ks->kind] = ks;
        for (i = 0; i < ks->nfields; i++) {
            FieldSpec* f = &ks->fields[i];
            int slot;
            if (f->type > FT_TUPS) die(0, 0, "internal: bad AST field type");
            slot = counters[f->type]++;
            if (slot > 255) die(0, 0, "internal: AST slot overflow");
            f->slot = (unsigned char)slot;
            switch (f->type) {
            case FT_STR:
                if (slot >= AST_STR_SLOTS) die(0, 0, "internal: too many strs");
                break;
            case FT_OPTSTR:
                if (slot >= AST_OPTSTR_SLOTS)
                    die(0, 0, "internal: too many optstrs");
                break;
            case FT_BOOL:
                if (slot >= AST_BOOL_SLOTS)
                    die(0, 0, "internal: too many bools");
                break;
            case FT_NODE:
                if (slot >= AST_NODE_SLOTS)
                    die(0, 0, "internal: too many child nodes");
                break;
            default:
                if (slot >= AST_LIST_SLOTS)
                    die(0, 0, "internal: too many list fields");
                break;
            }
        }
    }
    for (s = 0; s < (size_t)NK_COUNT; s++) {
        if (!g_by_kind[s]) die(0, 0, "internal: missing AST schema");
    }
}

static KindSchema* schema_of(const Node* n) {
    KindSchema* ks;
    ast_init();
    if ((int)n->kind < 0 || n->kind >= NK_COUNT)
        die(0, 0, "internal: bad AST node kind");
    ks = g_by_kind[n->kind];
    if (!ks) die(0, 0, "internal: missing AST schema");
    return ks;
}

static void ast_field_die(const KindSchema* ks, const char* field,
                         const char* what) {
    char msg[256];
    snprintf(msg, sizeof msg, "internal: %s AST %s.%s", what, ks->name, field);
    die(0, 0, msg);
}

/* Look up `field` on the node's kind; a wrong shape or an unknown name is an
 * internal error (the parser and the schema table have drifted apart). */
static FieldSpec* find_field(const Node* n, const char* field,
                             unsigned char want) {
    KindSchema* ks = schema_of(n);
    int i;
    for (i = 0; i < ks->nfields; i++) {
        if (strcmp(ks->fields[i].name, field) == 0) {
            if (ks->fields[i].type != want) ast_field_die(ks, field, "wrong type:");
            return &ks->fields[i];
        }
    }
    ast_field_die(ks, field, "no such field:");
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Nodes                                                                     */
/* ------------------------------------------------------------------------- */

Node* node_new(NodeKind kind, int line, int col) {
    Node* n;
    int i;
    ast_init();
    if ((int)kind < 0 || kind >= NK_COUNT) die(0, 0, "internal: bad node kind");
    n = aalloc(sizeof *n);
    memset(n, 0, sizeof *n);
    n->kind = kind;
    n->line = line;
    n->col = col;
    n->id = ++g_node_id;
    for (i = 0; i < AST_LIST_SLOTS; i++) {
        vec_init(&n->lists[i]);
        vec_init(&n->slists[i]);
        vec_init(&n->tlists[i]);
    }
    return n;
}

const char* node_kind_name(const Node* n) { return schema_of(n)->name; }

void node_set_str(Node* n, const char* field, Str v) {
    n->strs[find_field(n, field, FT_STR)->slot] = v;
}

void node_set_opt_str(Node* n, const char* field, Str v) {
    if (v.data == NULL)
        die(0, 0, "internal: optional AST string must use node_set_null_str");
    n->optstrs[find_field(n, field, FT_OPTSTR)->slot] = v;
}

void node_set_null_str(Node* n, const char* field) {
    n->optstrs[find_field(n, field, FT_OPTSTR)->slot] = str_make(NULL, 0);
}

void node_set_bool(Node* n, const char* field, int v) {
    n->bools[find_field(n, field, FT_BOOL)->slot] = v;
}

void node_set_node(Node* n, const char* field, Node* v) {
    n->nodes[find_field(n, field, FT_NODE)->slot] = v;
}

void node_set_nodes(Node* n, const char* field, NodeVec v) {
    n->lists[find_field(n, field, FT_NODES)->slot] = v;
}

void node_set_strs(Node* n, const char* field, StrVec v) {
    n->slists[find_field(n, field, FT_STRS)->slot] = v;
}

void node_set_tuples(Node* n, const char* field, TupleVec v) {
    n->tlists[find_field(n, field, FT_TUPS)->slot] = v;
}

void node_add_node(Node* n, const char* field, Node* v) {
    vec_push(&n->lists[find_field(n, field, FT_NODES)->slot], v);
}

void node_add_str(Node* n, const char* field, Str v) {
    vec_push(&n->slists[find_field(n, field, FT_STRS)->slot], v);
}

void node_add_tuple(Node* n, const char* field, Tuple t) {
    vec_push(&n->tlists[find_field(n, field, FT_TUPS)->slot], t);
}

Node* node_get_node(Node* n, const char* field) {
    return n->nodes[find_field(n, field, FT_NODE)->slot];
}

int node_get_bool(Node* n, const char* field) {
    return n->bools[find_field(n, field, FT_BOOL)->slot];
}

Str node_get_str(Node* n, const char* field) {
    return n->strs[find_field(n, field, FT_STR)->slot];
}

Str node_get_opt_str(Node* n, const char* field) {
    return n->optstrs[find_field(n, field, FT_OPTSTR)->slot];
}

NodeVec* node_get_nodes(Node* n, const char* field) {
    return &n->lists[find_field(n, field, FT_NODES)->slot];
}

StrVec* node_get_strs(Node* n, const char* field) {
    return &n->slists[find_field(n, field, FT_STRS)->slot];
}

TupleVec* node_get_tuples(Node* n, const char* field) {
    return &n->tlists[find_field(n, field, FT_TUPS)->slot];
}

/* ------------------------------------------------------------------------- */
/* Tuples                                                                    */
/* ------------------------------------------------------------------------- */

static Tuple tuple_new(void) {
    Tuple t;
    int i;
    memset(&t, 0, sizeof t);
    for (i = 0; i < 3; i++) {
        t.e[i].kind = TE_NULL;
        t.e[i].s = str_make(NULL, 0);
        vec_init(&t.e[i].strs);
    }
    return t;
}

Tuple tuple_ss(Str a, Str b) {
    Tuple t = tuple_new();
    t.n = 2;
    t.e[0].kind = TE_STR;
    t.e[0].s = a;
    t.e[1].kind = TE_STR;
    t.e[1].s = b;
    return t;
}

Tuple tuple_sn(Str a, Node* b) {
    Tuple t = tuple_new();
    t.n = 2;
    t.e[0].kind = TE_STR;
    t.e[0].s = a;
    t.e[1].kind = TE_NODE;
    t.e[1].n = b;
    return t;
}

Tuple tuple_osn(int has_a, Str a, Node* b) {
    Tuple t = tuple_new();
    t.n = 2;
    t.e[0].kind = has_a ? TE_STR : TE_NULL;
    t.e[0].s = a;
    t.e[1].kind = b ? TE_NODE : TE_NULL;
    t.e[1].n = b;
    return t;
}

Tuple tuple_nn(Node* a, Node* b) {
    Tuple t = tuple_new();
    t.n = 2;
    t.e[0].kind = a ? TE_NODE : TE_NULL;
    t.e[0].n = a;
    t.e[1].kind = b ? TE_NODE : TE_NULL;
    t.e[1].n = b;
    return t;
}

Tuple tuple_oos(int has_a, Str a, int has_b, Str b, Str c) {
    Tuple t = tuple_new();
    t.n = 3;
    t.e[0].kind = has_a ? TE_STR : TE_NULL;
    t.e[0].s = a;
    t.e[1].kind = has_b ? TE_STR : TE_NULL;
    t.e[1].s = b;
    t.e[2].kind = TE_STR;
    t.e[2].s = c;
    return t;
}

Tuple tuple_s_strs(Str a, StrVec b) {
    Tuple t = tuple_new();
    t.n = 2;
    t.e[0].kind = TE_STR;
    t.e[0].s = a;
    t.e[1].kind = TE_STRS;
    t.e[1].strs = b;
    return t;
}

/* ------------------------------------------------------------------------- */
/* Canonical dump                                                            */
/* ------------------------------------------------------------------------- */

/* ast_escape: byte-wise, printable ASCII verbatim except backslash
 * (`\x5C`); every other byte becomes `\xHH` with uppercase hex. */
static void out_string(Str s) {
    size_t i;
    putchar('"');
    for (i = 0; i < s.len; i++) {
        unsigned char b = (unsigned char)s.data[i];
        if (b == 0x5C) {
            fputs("\\x5C", stdout);
        } else if (b >= 0x20 && b <= 0x7E) {
            putchar((int)b);
        } else {
            printf("\\x%02X", (unsigned)b);
        }
    }
    putchar('"');
}

static void out_spaces(int n) {
    int i;
    for (i = 0; i < n; i++) putchar(' ');
}

static void dump_node(Node* n, int ind);

static void dump_str_list(const StrVec* v, int ind) {
    size_t i;
    if (v->len == 0) {
        fputs("[]", stdout);
        return;
    }
    putchar('[');
    for (i = 0; i < v->len; i++) {
        if (i) putchar(',');
        putchar('\n');
        out_spaces(ind + 2);
        out_string(v->data[i]);
    }
    putchar('\n');
    out_spaces(ind);
    putchar(']');
}

static void dump_node_list(const NodeVec* v, int ind) {
    size_t i;
    if (v->len == 0) {
        fputs("[]", stdout);
        return;
    }
    putchar('[');
    for (i = 0; i < v->len; i++) {
        if (i) putchar(',');
        putchar('\n');
        out_spaces(ind + 2);
        if (v->data[i])
            dump_node(v->data[i], ind + 2);
        else
            fputs("null", stdout);
    }
    putchar('\n');
    out_spaces(ind);
    putchar(']');
}

static void dump_tuple_elem(const TupleElem* e, int ind) {
    switch (e->kind) {
    case TE_STR:
        out_string(e->s);
        break;
    case TE_NODE:
        if (e->n)
            dump_node(e->n, ind);
        else
            fputs("null", stdout);
        break;
    case TE_STRS:
        dump_str_list(&e->strs, ind);
        break;
    default:
        fputs("null", stdout);
        break;
    }
}

static void dump_tuple(const Tuple* t, int ind) {
    int i;
    putchar('(');
    for (i = 0; i < t->n; i++) {
        if (i) fputs(", ", stdout);
        dump_tuple_elem(&t->e[i], ind + 2);
    }
    putchar(')');
}

static void dump_tuple_list(const TupleVec* v, int ind) {
    size_t i;
    if (v->len == 0) {
        fputs("[]", stdout);
        return;
    }
    putchar('[');
    for (i = 0; i < v->len; i++) {
        if (i) putchar(',');
        putchar('\n');
        out_spaces(ind + 2);
        dump_tuple(&v->data[i], ind + 2);
    }
    putchar('\n');
    out_spaces(ind);
    putchar(']');
}

static void dump_node(Node* n, int ind) {
    KindSchema* ks = schema_of(n);
    int i;
    printf("%s(line=%d, col=%d", ks->name, n->line, n->col);
    for (i = 0; i < ks->nfields; i++) {
        const FieldSpec* f = &ks->fields[i];
        fputs(",\n", stdout);
        out_spaces(ind + 2);
        fputs(f->name, stdout);
        putchar('=');
        switch (f->type) {
        case FT_STR:
            out_string(n->strs[f->slot]);
            break;
        case FT_OPTSTR:
            if (n->optstrs[f->slot].data == NULL)
                fputs("null", stdout);
            else
                out_string(n->optstrs[f->slot]);
            break;
        case FT_BOOL:
            fputs(n->bools[f->slot] ? "true" : "false", stdout);
            break;
        case FT_NODE:
            if (n->nodes[f->slot])
                dump_node(n->nodes[f->slot], ind + 2);
            else
                fputs("null", stdout);
            break;
        case FT_NODES:
            dump_node_list(&n->lists[f->slot], ind + 2);
            break;
        case FT_STRS:
            dump_str_list(&n->slists[f->slot], ind + 2);
            break;
        default:
            dump_tuple_list(&n->tlists[f->slot], ind + 2);
            break;
        }
    }
    putchar(')');
}

void ast_dump(Node* root) {
    ast_init();
    dump_node(root, 0);
    putchar('\n');
}
