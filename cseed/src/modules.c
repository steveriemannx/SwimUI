/* modules.c -- module resolution and multi-file project loading (milestone C5).
 *
 * Port of `src/swim/modules.sw`, simplified like `src/swim/modules.sw`:
 * merged AST nodes keep their local line numbers (the C backend's output does
 * not depend on them).  See modules.h for the contract.
 */
#include "modules.h"
#include "parser.h"

#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "proc.h"

/* ------------------------------------------------------------------ tables */
static const char* const BUILTIN_MODULES[] = {
    "Foundation", "Swift", "Glibc", "Darwin", "Dispatch", "Math", "Strings",
    "Collections", "Random", "Time", NULL,
};
static const char* const NATIVE_MODULES[] = {"Nimx", NULL};

static void err(int line, int col, ErrCtx* e, const char* fmt, ...) {
    char msg[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    err_raise(e, line, col, "%s", msg);
}

static Str spath(const char* s) {
    Str r;
    r.data = astrdup(s ? s : "");
    r.len = strlen(r.data);
    return r;
}

static Str sbuf(Buf* b) { return buf_str(b); }

/* Append `name` to `base` with a single '/' separator (Win32 accepts '/' too,
 * and keeping it makes the seed's diagnostics byte-stable across platforms). */
static Str path_join(Str base, Str name) {
    Buf b;
    buf_init(&b);
    buf_put_str(&b, base);
    if (!(base.len == 1 && CSEED_IS_SEP(base.data[0])) && base.len > 0) {
        if (!CSEED_IS_SEP(base.data[base.len - 1])) buf_putc(&b, '/');
    } else if (base.len == 0) {
        buf_puts(&b, "./");
    }
    buf_put_str(&b, name);
    return sbuf(&b);
}

/* Directory part of a path ("." when there is no separator, the root for a
 * root).  Windows accepts both '/' and '\\' as separators. */
static Str path_dir(Str p) {
    size_t i = p.len;
    while (i > 0 && !CSEED_IS_SEP(p.data[i - 1])) i--;
    if (i == 0) return spath(".");
    while (i > 1 && CSEED_IS_SEP(p.data[i - 1])) i--;
#if defined(_WIN32)
    if (i == 2 && p.data[1] == ':') {
        /* "C:\dir" -> "C:\" (not the drive-relative "C:") */
        Buf b;
        buf_init(&b);
        buf_putc(&b, (unsigned char)p.data[0]);
        buf_putc(&b, ':');
        buf_putc(&b, '/');
        return sbuf(&b);
    }
#endif
    if (i == 1) return spath("/");
    return str_make(arena_memdup(arena_global(), p.data, i), i);
}

/* Basename (used in duplicate-declaration diagnostics). */
static Str path_name(Str p) {
    size_t i = p.len;
    while (i > 0 && !CSEED_IS_SEP(p.data[i - 1])) i--;
    return str_make(p.data + i, p.len - i);
}

static int path_is_file(Str p) { return cseed_is_regular_file(p.data); }

/* Absolute canonical path when the file exists; otherwise the input unchanged
 * (NUL-terminated by construction). */
static Str path_real(Str p) {
    char* rp = cseed_path_real(p.data);
    if (rp == NULL) return p;
    Str out = spath(rp);
    free(rp);
    return out;
}

static Str path_absolute(Str p) {
    char cwd[CSEED_PATH_MAX];
    if (p.len > 0 && cseed_path_is_absolute(p.data)) return p;
    if (!cseed_current_dir(cwd, sizeof cwd)) return p;
    return path_join(spath(cwd), p);
}

static Str read_file_contents(Str path, ErrCtx* e) {
    FILE* f = fopen(path.data, "rb");
    long n = 0;
    char* buf;
    if (f == NULL) err(0, 0, e, "cannot read module '%s'", path.data);
    if (fseek(f, 0, SEEK_END) != 0 || (n = ftell(f)) < 0) {
        fclose(f);
        err(0, 0, e, "cannot read module '%s'", path.data);
    }
    rewind(f);
    buf = aalloc((size_t)n + 1);
    if (n > 0 && fread(buf, 1, (size_t)n, f) != (size_t)n) {
        fclose(f);
        err(0, 0, e, "cannot read module '%s'", path.data);
    }
    buf[n] = '\0';
    fclose(f);
    return str_make(buf, (size_t)n);
}

static int in_list(const char* const* list, Str name) {
    size_t i;
    for (i = 0; list[i] != NULL; i++)
        if (str_eq_cstr(name, list[i])) return 1;
    return 0;
}

static Str vec_join(StrVec v, const char* sep) {
    Buf b;
    size_t i;
    buf_init(&b);
    for (i = 0; i < v.len; i++) {
        if (i) buf_puts(&b, sep);
        buf_put_str(&b, v.data[i]);
    }
    return sbuf(&b);
}

/* Dotted module name -> relative path ("Foo.Bar" -> "Foo/Bar"). */
Str module_rel_path(Str name) {
    Buf b;
    size_t i;
    buf_init(&b);
    for (i = 0; i < name.len; i++)
        buf_putc(&b, name.data[i] == '.' ? '/' : name.data[i]);
    return sbuf(&b);
}

/* ------------------------------------------------------------------- state */
typedef struct FileRec {
    Str path;
    Str source;
    Node* module;
} FileRec;

typedef VEC(FileRec*) FileVec;

typedef struct DeclLoc {
    Str path;
    int line;
} DeclLoc;

typedef struct Loader {
    Str entry;
    ErrCtx* err;
    StrVec roots;
    StrMap* seen;   /* path -> FileRec* */
    StrVec stack;   /* paths currently being loaded */
    FileVec order;  /* dependency order, entry last */
} Loader;

static void push_root(Loader* l, Str root) {
    size_t i;
    for (i = 0; i < l->roots.len; i++)
        if (str_eq(l->roots.data[i], root)) return;
    vec_push(&l->roots, root);
}

static void init_roots(Loader* l, Str entry) {
    push_root(l, path_dir(entry));
    {
        char cwd[CSEED_PATH_MAX];
        if (cseed_current_dir(cwd, sizeof cwd)) push_root(l, spath(cwd));
    }
    {
        const char* env = getenv("SWIM_PATH");
        if (env != NULL) {
            const char* p = env;
            while (*p != '\0') {
                const char* end = strchr(p, CSEED_PATH_LIST_SEP);
                size_t n = end != NULL ? (size_t)(end - p) : strlen(p);
                if (n > 0) {
                    Str part = str_make(arena_memdup(arena_global(), p, n), n);
                    Str expanded = part;
                    if (part.len >= 1 && part.data[0] == '~') {
                        const char* home = getenv("HOME");
#if defined(_WIN32)
                        if (home == NULL || home[0] == '\0')
                            home = getenv("USERPROFILE");
#endif
                        if (home != NULL) {
                            Str h = spath(home);
                            if (part.len == 1) {
                                expanded = h;
                            } else if (CSEED_IS_SEP(part.data[1])) {
                                expanded = path_join(
                                    h, str_make(part.data + 2, part.len - 2));
                            }
                        }
                    }
                    expanded = path_absolute(expanded);
                    push_root(l, path_real(expanded));
                }
                if (end == NULL) break;
                p = end + 1;
            }
        }
    }
}

static int stack_contains(Loader* l, Str path) {
    size_t i;
    for (i = 0; i < l->stack.len; i++)
        if (str_eq(l->stack.data[i], path)) return 1;
    return 0;
}

static Str searched_locations(Loader* l, Str importer) {
    StrVec places;
    Str dir = path_dir(importer);
    size_t i;
    vec_init(&places);
    vec_push(&places, dir);
    for (i = 0; i < l->roots.len; i++)
        if (!str_eq(l->roots.data[i], dir)) vec_push(&places, l->roots.data[i]);
    return vec_join(places, ", ");
}

/* "Foo" / "Foo.Bar" -> resolved path, or Str with data == NULL. */
static Str resolve_module(Loader* l, Str name, Str importer) {
    Str rel = module_rel_path(name);
    Buf sw;
    Buf mn;
    StrVec bases;
    size_t i;

    buf_init(&sw);
    buf_put_str(&sw, rel);
    buf_puts(&sw, ".sw");
    buf_init(&mn);
    buf_put_str(&mn, rel);
    buf_puts(&mn, "/main.sw");

    vec_init(&bases);
    vec_push(&bases, path_dir(importer));
    for (i = 0; i < l->roots.len; i++) vec_push(&bases, l->roots.data[i]);

    for (i = 0; i < bases.len; i++) {
        Str c1 = path_join(bases.data[i], sbuf(&sw));
        if (path_is_file(c1)) return path_real(c1);
        {
            Str c2 = path_join(bases.data[i], sbuf(&mn));
            if (path_is_file(c2)) return path_real(c2);
        }
    }
    return str_make(NULL, 0);
}

/* ------------------------------------------------------------------- visit */
static void visit(Loader* l, Str path, Node* import_site) {
    Str real = path_real(path);
    FileRec* rec;
    NodeVec* decls;
    size_t i;
    (void)import_site;

    if (map_has(l->seen, real)) return;
    if (stack_contains(l, real)) return; /* import cycle: stop like reference */
    if (!path_is_file(real)) err(0, 0, l->err, "file not found: %s", path.data);

    rec = aalloc(sizeof *rec);
    rec->path = real;
    rec->source = read_file_contents(real, l->err);
    rec->module = parse_source(rec->source, real.data, l->err);
    map_put(l->seen, real, rec);

    decls = node_get_nodes(rec->module, "decls");
    for (i = 0; decls != NULL && i < decls->len; i++) {
        Node* decl = decls->data[i];
        Str name;
        Str target;
        if (decl->kind != NK_IMPORT_DECL) continue;
        name = node_get_str(decl, "path");
        target = resolve_module(l, name, real);
        if (target.data == NULL && in_list(NATIVE_MODULES, name)) {
            err(decl->line, decl->col, l->err,
                "native module '%s' is not supported by the direct C backend "
                "(native modules were retired together with the Nim backend)",
                name.data);
        }
        if (target.data == NULL && in_list(BUILTIN_MODULES, name)) continue;
        if (target.data == NULL) {
            err(decl->line, decl->col, l->err,
                "cannot find module '%s' (no '%s.sw' or '%s/main.sw' in: %s)",
                name.data, name.data, name.data,
                searched_locations(l, real).data);
        }
        vec_push(&l->stack, real);
        visit(l, target, decl);
        vec_pop(&l->stack);
    }

    /* Only the entry file may declare @main. */
    for (i = 0; decls != NULL && i < decls->len; i++) {
        Node* decl = decls->data[i];
        if (decl->kind == NK_STRUCT_DECL) {
            StrVec* attrs = node_get_strs(decl, "attributes");
            size_t j;
            for (j = 0; attrs != NULL && j < attrs->len; j++) {
                if (str_eq_cstr(attrs->data[j], "main") &&
                    !str_eq(real, l->entry)) {
                    err(decl->line, decl->col, l->err,
                        "only the entry file may declare '@main'");
                }
            }
        }
    }

    vec_push(&l->order, rec);
}

/* ------------------------------------------------------------------ keys -- */
static Str type_key(Node* ty);

static void types_join(Buf* b, NodeVec* list, const char* sep) {
    size_t i;
    for (i = 0; list != NULL && i < list->len; i++) {
        if (i) buf_puts(b, sep);
        buf_put_str(b, type_key(list->data[i]));
    }
}

static Str type_key(Node* ty) {
    Buf b;
    if (ty == NULL) return spath("Void");
    buf_init(&b);
    switch (ty->kind) {
    case NK_NAMED_TYPE: {
        Str name = node_get_str(ty, "name");
        NodeVec* args = node_get_nodes(ty, "args");
        buf_put_str(&b, name);
        if (args != NULL && args->len > 0) {
            buf_putc(&b, '<');
            types_join(&b, args, ",");
            buf_putc(&b, '>');
        }
        break;
    }
    case NK_OPTIONAL_TYPE:
        buf_put_str(&b, type_key(node_get_node(ty, "inner")));
        buf_putc(&b, '?');
        break;
    case NK_INOUT_TYPE:
        buf_puts(&b, "inout ");
        buf_put_str(&b, type_key(node_get_node(ty, "inner")));
        break;
    case NK_ARRAY_TYPE:
        buf_putc(&b, '[');
        buf_put_str(&b, type_key(node_get_node(ty, "elem")));
        buf_putc(&b, ']');
        break;
    case NK_DICT_TYPE:
        buf_putc(&b, '[');
        buf_put_str(&b, type_key(node_get_node(ty, "key")));
        buf_putc(&b, ':');
        buf_put_str(&b, type_key(node_get_node(ty, "value")));
        buf_putc(&b, ']');
        break;
    case NK_TUPLE_TYPE: {
        TupleVec* elems = node_get_tuples(ty, "elements");
        size_t i;
        buf_putc(&b, '(');
        for (i = 0; elems != NULL && i < elems->len; i++) {
            Tuple* t = &elems->data[i];
            if (i) buf_putc(&b, ',');
            if (t->e[0].kind == TE_STR) {
                buf_put_str(&b, t->e[0].s);
                buf_putc(&b, ':');
            }
            buf_put_str(&b, type_key(t->e[1].n));
        }
        buf_putc(&b, ')');
        break;
    }
    case NK_FUNC_TYPE: {
        NodeVec* params = node_get_nodes(ty, "params");
        buf_putc(&b, '(');
        types_join(&b, params, ",");
        buf_puts(&b, ")->");
        buf_put_str(&b, type_key(node_get_node(ty, "ret")));
        break;
    }
    default:
        buf_putc(&b, '?');
        break;
    }
    return sbuf(&b);
}

static Str func_key(Node* decl) {
    Buf b;
    Str name = node_get_str(decl, "name");
    TupleVec* generics = node_get_tuples(decl, "generic_params");
    NodeVec* params = node_get_nodes(decl, "params");
    size_t i;
    buf_init(&b);
    buf_put_str(&b, name);
    buf_putc(&b, '<');
    for (i = 0; generics != NULL && i < generics->len; i++) {
        if (i) buf_putc(&b, ',');
        buf_put_str(&b, generics->data[i].e[0].s);
    }
    buf_puts(&b, ">(");
    for (i = 0; params != NULL && i < params->len; i++) {
        if (i) buf_putc(&b, ',');
        buf_put_str(&b, type_key(node_get_node(params->data[i], "ty")));
    }
    buf_puts(&b, ")->");
    buf_put_str(&b, type_key(node_get_node(decl, "ret")));
    return sbuf(&b);
}

/* A declaration that occupies one name in the flat top-level namespace. */
static int is_named_decl(Node* n) {
    switch (n->kind) {
    case NK_STRUCT_DECL:
    case NK_CLASS_DECL:
    case NK_ENUM_DECL:
    case NK_PROTOCOL_DECL:
    case NK_TYPE_ALIAS_DECL:
    case NK_VAR_DECL:
        return 1;
    default:
        return 0;
    }
}

static int is_decl_kind(NodeKind k) {
    switch (k) {
    case NK_DECL:
    case NK_PARAM:
    case NK_IMPORT_DECL:
    case NK_TYPE_ALIAS_DECL:
    case NK_FUNC_DECL:
    case NK_OPERATOR_DECL:
    case NK_PRECEDENCE_GROUP_DECL:
    case NK_INIT_DECL:
    case NK_DEINIT_DECL:
    case NK_ACCESSOR_DECL:
    case NK_VAR_DECL:
    case NK_SUBSCRIPT_DECL:
    case NK_ENUM_CASE:
    case NK_STRUCT_DECL:
    case NK_CLASS_DECL:
    case NK_ENUM_DECL:
    case NK_PROTOCOL_DECL:
    case NK_EXTENSION_DECL:
        return 1;
    default:
        return 0;
    }
}

/* ------------------------------------------------------------------ build */
Project* load_project(const char* entry_path, ErrCtx* e) {
    Loader l;
    Str entry;
    Node* module;
    NodeVec all_decls;
    NodeVec all_stmts;
    NodeVec all_top;
    StrMap* declared;
    StrMap* declared_funcs;
    Project* project;
    size_t i;

    memset(&l, 0, sizeof l);
    l.err = e;
    l.seen = map_new();
    vec_init(&l.stack);
    vec_init(&l.order);
    vec_init(&l.roots);

    entry = spath(entry_path);
    if (!path_is_file(entry)) err(0, 0, e, "file not found: %s", entry_path);
    entry = path_real(entry);
    l.entry = entry;
    init_roots(&l, entry);

    visit(&l, entry, NULL);

    module = node_new(NK_MODULE, 1, 1);
    node_set_str(module, "filename", entry);
    vec_init(&all_decls);
    vec_init(&all_stmts);
    vec_init(&all_top);
    declared = map_new();
    declared_funcs = map_new();

    for (i = 0; i < l.order.len; i++) {
        FileRec* rec = l.order.data[i];
        NodeVec* tops = node_get_nodes(rec->module, "top_items");
        size_t j;
        for (j = 0; tops != NULL && j < tops->len; j++) {
            Node* item = tops->data[j];
            if (item->kind == NK_IMPORT_DECL) continue;
            vec_push(&all_top, item);
            if (is_decl_kind(item->kind)) {
                vec_push(&all_decls, item);
            } else {
                vec_push(&all_stmts, item);
            }
            if (is_named_decl(item)) {
                Str name = node_get_str(item, "name");
                DeclLoc* prev = map_get(declared, name);
                if (prev != NULL) {
                    if (!str_eq(prev->path, rec->path)) {
                        err(item->line, item->col, e,
                            "duplicate top-level declaration '%s' (also "
                            "declared in %s:%d)",
                            name.data, path_name(prev->path).data, prev->line);
                    }
                } else {
                    DeclLoc* loc = aalloc(sizeof *loc);
                    loc->path = rec->path;
                    loc->line = item->line;
                    map_put(declared, name, loc);
                }
            } else if (item->kind == NK_FUNC_DECL) {
                Str key = func_key(item);
                DeclLoc* prev = map_get(declared_funcs, key);
                Str name = node_get_str(item, "name");
                if (prev != NULL) {
                    if (!str_eq(prev->path, rec->path)) {
                        err(item->line, item->col, e,
                            "duplicate function '%s' with the same signature "
                            "(also declared in %s:%d)",
                            name.data, path_name(prev->path).data, prev->line);
                    }
                } else {
                    DeclLoc* loc = aalloc(sizeof *loc);
                    loc->path = rec->path;
                    loc->line = item->line;
                    map_put(declared_funcs, key, loc);
                }
            }
        }
    }

    node_set_nodes(module, "decls", all_decls);
    node_set_nodes(module, "statements", all_stmts);
    node_set_nodes(module, "top_items", all_top);

    project = aalloc(sizeof *project);
    project->entry = entry;
    project->module = module;
    vec_init(&project->paths);
    vec_init(&project->sources);
    for (i = 0; i < l.order.len; i++) {
        vec_push(&project->paths, l.order.data[i]->path);
        vec_push(&project->sources, l.order.data[i]->source);
    }
    return project;
}
