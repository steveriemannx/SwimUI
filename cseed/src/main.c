/* cseed -- the hand-written C bootstrap seed compiler for Swim.
 *
 * Usage:
 *   cseed lexdump <file.sw>          print the canonical token dump
 *   cseed astdump <file.sw>          print the canonical AST dump
 *   cseed typedump <file.sw>         print the canonical registry dump
 *   cseed emit <file.sw>             print the generated C
 *   cseed build <file.sw> -o <out>   build an executable
 *
 * See docs/cseed.md.  Milestones C1/C2 implement `lexdump` and `astdump`, C3
 * adds `typedump`, C4 adds `emit`, C5 adds `build`.
 */
#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif
/* glibc hides the POSIX declarations of mkstemp()/fdopen() under -std=c11
 * (strict ANSI) unless a feature macro is requested. */
#if !defined(_WIN32) && !defined(_DEFAULT_SOURCE)
#define _DEFAULT_SOURCE 1
#endif

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ast.h"
#include "codegen.h"
#include "dump.h"
#include "lexer.h"
#include "modules.h"
#include "parser.h"
#include "proc.h"
#include "types.h"
#include "util.h"

static int usage(void) {
    fprintf(stderr,
            "usage: cseed lexdump|astdump|typedump|emit <file.sw>\n"
            "       cseed build <file.sw> -o <out>\n");
    return 2;
}

/* Read a whole file as bytes.  Returns 0 on failure. */
static int read_file(const char* path, Str* out) {
    FILE* f = fopen(path, "rb");
    long size;
    char* data;
    if (!f) return 0;
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return 0;
    }
    size = ftell(f);
    if (size < 0) {
        fclose(f);
        return 0;
    }
    if (fseek(f, 0, SEEK_SET) != 0) {
        fclose(f);
        return 0;
    }
    data = aalloc((size_t)size + 1);
    if (size > 0 && fread(data, 1, (size_t)size, f) != (size_t)size) {
        fclose(f);
        return 0;
    }
    fclose(f);
    data[size] = '\0';
    *out = str_make(data, (size_t)size);
    return 1;
}

/* `cseed lexdump <file.sw>`: preprocess, tokenize, print the canonical dump.
 * A lexer error prints the `E` record (and exits 0) so the differ can compare
 * error behaviour; usage/IO errors exit 2. */
static int cmd_lexdump(const char* path) {
    Str src;
    ErrCtx* err;
    TokenVec toks;

    if (!read_file(path, &src)) {
        fprintf(stderr, "cseed: cannot read %s\n", path);
        return 2;
    }
    err = err_new();
    if (setjmp(err->jmp) != 0) {
        dump_error(err->line, err->col, str_cstr(err->message));
        return 0;
    }
    toks = tokenize(src, path, err);
    dump_tokens(&toks);
    return 0;
}

/* `cseed astdump <file.sw>`: read, preprocess + lex, parse, print the canonical
 * AST dump.  A lexer/parser error prints the `E` record (and exits 0), like
 * `lexdump` and like the reference implementation's `SwimError` handling. */
static int cmd_astdump(const char* path) {
    Str src;
    ErrCtx* err;
    Node* module;

    if (!read_file(path, &src)) {
        fprintf(stderr, "cseed: cannot read %s\n", path);
        return 2;
    }
    err = err_new();
    if (setjmp(err->jmp) != 0) {
        dump_error(err->line, err->col, str_cstr(err->message));
        return 0;
    }
    module = parse_source(src, path, err);
    ast_dump(module);
    return 0;
}

/* `cseed typedump <file.sw>`: read, preprocess + lex, parse, build the registry
 * and print the canonical registry dump (the same text as the reference implementation's
 * `dump_registry`).  A lexer/parser error prints the `E` record (and exits 0),
 * like `lexdump`/`astdump`.  Registry errors are internal seed errors (`die`),
 * because the seed's input is valid by construction. */
static int cmd_typedump(const char* path) {
    Str src;
    ErrCtx* err;
    Node* module;
    Registry* reg;

    if (!read_file(path, &src)) {
        fprintf(stderr, "cseed: cannot read %s\n", path);
        return 2;
    }
    err = err_new();
    if (setjmp(err->jmp) != 0) {
        dump_error(err->line, err->col, str_cstr(err->message));
        return 0;
    }
    module = parse_source(src, path, err);
    reg = build_registry(module, path);
    registry_dump(reg);
    return 0;
}

/* `cseed emit <file.sw>`: resolve imports, parse the merged module, build the
 * registry, generate the C source and write it to stdout verbatim.  Like the
 * reference CLI (`print(result.source, end="")`) there is no extra trailing
 * newline: the generated text already ends with exactly one `\n`.
 *
 * A lexer/parser/module error prints an `error:` diagnostic and exits 1;
 * registry/codegen errors are internal seed errors (`die`), because the seed's
 * input is valid by construction. */
static int cmd_emit(const char* path) {
    ErrCtx* err;
    Project* project;
    Registry* reg;
    Str c_source;

    err = err_new();
    if (setjmp(err->jmp) != 0) {
        fprintf(stderr, "error: %s\n", err->message);
        return 1;
    }
    project = load_project(path, err);
    reg = build_registry(project->module, path);
    c_source = generate(project->module, reg, path);
    if (c_source.len != 0 && fwrite(c_source.data, 1, c_source.len, stdout) !=
                                  c_source.len) {
        fprintf(stderr, "cseed: cannot write the generated C to stdout\n");
        return 2;
    }
    if (fflush(stdout) != 0) {
        fprintf(stderr, "cseed: cannot write the generated C to stdout\n");
        return 2;
    }
    return 0;
}

/* ---------------------------------------------------------------------------
 * C5: `cseed build <file.sw> -o <out>` -- compile a Swim program to an
 * executable.  The seed emits C, then invokes the system C compiler with the
 * Swim runtime (`runtime/swimrt_*.c`), exactly like the reference CLI does.
 *
 * The compiler is $SWIM_CC when set, else `cl` on Windows and `cc` elsewhere.
 * Its options are MSVC (`cl.exe` / `clang-cl`) or GCC/Clang style, decided from
 * the driver's name; there is no shell, so $SWIM_CC must name one program
 * (flags belong in the argument list, not the variable).
 * ------------------------------------------------------------------------- */

/* Locate the Swim runtime directory: $SWIM_RUNTIME, then ./runtime, then
 * <dir of the seed binary>/../runtime. */
static const char* find_runtime_dir(const char* argv0) {
    static char buf[CSEED_PATH_MAX];
    const char* env = getenv("SWIM_RUNTIME");
    if (env != NULL && env[0] != '\0') return env;
    if (cseed_file_exists("runtime/swimrt_core.c")) return "runtime";
    if (argv0 != NULL) {
        char exe[CSEED_PATH_MAX];
        char* slash;
        snprintf(exe, sizeof exe, "%s", argv0);
        slash = (char*)cseed_path_last_sep(exe);
        if (slash != NULL) {
            size_t n;
            *slash = '\0';
            n = strlen(exe);
            if (n + sizeof "/../runtime" <= sizeof buf) {
                memcpy(buf, exe, n);
                memcpy(buf + n, "/../runtime", sizeof "/../runtime");
                if (cseed_file_exists(buf)) return buf;
            }
        }
    }
    return NULL;
}

/* 1 when the compiler driver takes MSVC (cl.exe) options.  $SWIM_CC may be a
 * full path and may end in ".exe".  Note "clang" must not match "cl". */
static int compiler_is_msvc(const char* cc) {
    const char* base = cseed_path_last_sep(cc);
    char name[32];
    size_t i = 0;
    size_t n;
    base = base != NULL ? base + 1 : cc;
    while (base[i] != '\0' && i + 1 < sizeof name) {
        char c = base[i];
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        name[i] = c;
        i++;
    }
    name[i] = '\0';
    n = strlen(name);
    if (n > 4 && strcmp(name + n - 4, ".exe") == 0) name[n - 4] = '\0';
    return strcmp(name, "cl") == 0 || strcmp(name, "clang-cl") == 0;
}

static const char* const RUNTIME_SOURCES[] = {
    "swimrt_core.c", "swimrt_collections.c", "swimrt_call.c",
    "swimrt_builtin.c", "swimrt_error.c", "swimrt_system.c", NULL,
};

/* Create a temporary C file for the generated source and return it open for
 * writing; `path` receives the file name.  POSIX uses mkstemp(); Windows uses
 * the CRT's _mktemp_s (TMP, then TEMP, then the current directory) plus fopen.
 * The name must end in ".c": compilers pick the language from the extension,
 * and mkstemp()/_mktemp_s() require the X run at the very end, so the POSIX
 * branch renames the fresh file to add the suffix. */
static FILE* temp_c_file(char* path, size_t cap) {
#if defined(_WIN32)
    const char* dir = getenv("TMP");
    size_t n;
    FILE* f;
    if (dir == NULL || dir[0] == '\0') dir = getenv("TEMP");
    if (dir == NULL || dir[0] == '\0') dir = ".";
    snprintf(path, cap, "%s/cseedXXXXXX", dir);
    if (strlen(path) + 3 > cap) return NULL; /* room for ".c" and the NUL */
#if defined(_MSC_VER)
    if (_mktemp_s(path, strlen(path) + 1) != 0) return NULL;
#else
    if (_mktemp(path) == NULL) return NULL; /* MinGW-w64 CRT */
#endif
    n = strlen(path);
    memcpy(path + n, ".c", 3);
    f = fopen(path, "wb");
    return f;
#else
    const char* dir = getenv("TMPDIR");
    char cfile[CSEED_PATH_MAX];
    int fd;
    FILE* f;
    if (dir == NULL || dir[0] == '\0') dir = "/tmp";
    snprintf(path, cap, "%s/cseed-XXXXXX", dir);
    fd = mkstemp(path);
    if (fd < 0) return NULL;
    snprintf(cfile, sizeof cfile, "%s.c", path);
    if (rename(path, cfile) != 0) {
        close(fd);
        remove(path);
        return NULL;
    }
    snprintf(path, cap, "%s", cfile);
    f = fdopen(fd, "wb");
    if (f == NULL) close(fd);
    return f;
#endif
}

static int cmd_build(const char* path, const char* out_arg, const char* argv0) {
    ErrCtx* err;
    Project* project;
    Registry* reg;
    Str c_source;
    const char* rt = find_runtime_dir(argv0);
    const char* cc = getenv("SWIM_CC");
    char tmpfile[CSEED_PATH_MAX];
    char out[CSEED_PATH_MAX];
    char* args[32];
    int nargs = 0;
    int msvc;
    FILE* f;
    int status;
    size_t i;

    if (rt == NULL) {
        fprintf(stderr, "cseed: cannot locate the Swim runtime "
                        "(set SWIM_RUNTIME)\n");
        return 2;
    }
#if defined(_WIN32)
    if (cc == NULL || cc[0] == '\0') cc = "cl";
#else
    if (cc == NULL || cc[0] == '\0') cc = "cc";
#endif
    msvc = compiler_is_msvc(cc);

    /* Default output name: <stem> in the current directory (reference CLI). */
    if (out_arg != NULL) {
        snprintf(out, sizeof out, "%s", out_arg);
    } else {
        const char* slash = cseed_path_last_sep(path);
        const char* base = slash != NULL ? slash + 1 : path;
        const char* dot = strrchr(base, '.');
        size_t n = dot != NULL ? (size_t)(dot - base) : strlen(base);
        if (n == 0 || n >= sizeof out) {
            fprintf(stderr, "cseed: cannot derive an output name from '%s'\n",
                    path);
            return 2;
        }
        memcpy(out, base, n);
        out[n] = '\0';
    }

    err = err_new();
    if (setjmp(err->jmp) != 0) {
        fprintf(stderr, "error: %s\n", err->message);
        return 1;
    }
    project = load_project(path, err);
    reg = build_registry(project->module, path);
    c_source = generate(project->module, reg, path);

    /* Write the generated C to a temporary file next to the build. */
    f = temp_c_file(tmpfile, sizeof tmpfile);
    if (f == NULL) {
        fprintf(stderr, "cseed: cannot create a temporary file: %s\n",
                strerror(errno));
        return 2;
    }
    if (c_source.len > 0 &&
        fwrite(c_source.data, 1, c_source.len, f) != c_source.len) {
        fclose(f);
        fprintf(stderr, "cseed: cannot write the generated C\n");
        return 2;
    }
    fclose(f);

    /* Assemble the C compiler argument vector (no shell, no quoting). */
    args[nargs++] = (char*)cc;
    if (msvc) {
        args[nargs++] = "/nologo";
        args[nargs++] = "/std:c11";
        args[nargs++] = "/O2";
        args[nargs++] = "/D_CRT_SECURE_NO_WARNINGS";
        args[nargs++] = "/I";
        args[nargs++] = (char*)rt;
    } else {
        args[nargs++] = "-std=c11";
        args[nargs++] = "-O2";
        args[nargs++] = "-I";
        args[nargs++] = (char*)rt;
    }
    args[nargs++] = tmpfile;
    for (i = 0; RUNTIME_SOURCES[i] != NULL; i++) {
        char src[CSEED_PATH_MAX];
        cseed_path_join(src, sizeof src, rt, RUNTIME_SOURCES[i]);
        args[nargs++] = astrdup(src);
    }
    if (msvc) {
        Buf fe;
        buf_init(&fe);
        buf_printf(&fe, "/Fe:%s", out);
        args[nargs++] = (char*)buf_str(&fe).data;
    } else {
        args[nargs++] = "-lm";
        args[nargs++] = "-o";
        args[nargs++] = out;
    }
    args[nargs] = NULL;

    status = cseed_run_process(cc, args);
    if (status != 0) {
        fprintf(stderr, "cseed: C compiler failed (generated C kept at %s)\n",
                tmpfile);
        return 1;
    }
    if (getenv("SWIM_KEEP_C") == NULL) cseed_file_remove(tmpfile);
    return 0;
}

int main(int argc, char** argv) {
    if (argc < 2) return usage();
    if (strcmp(argv[1], "lexdump") == 0) {
        if (argc < 3) {
            fprintf(stderr, "usage: cseed lexdump <file.sw>\n");
            return 2;
        }
        return cmd_lexdump(argv[2]);
    }
    if (strcmp(argv[1], "astdump") == 0) {
        if (argc < 3) {
            fprintf(stderr, "usage: cseed astdump <file.sw>\n");
            return 2;
        }
        return cmd_astdump(argv[2]);
    }
    if (strcmp(argv[1], "typedump") == 0) {
        if (argc < 3) {
            fprintf(stderr, "usage: cseed typedump <file.sw>\n");
            return 2;
        }
        return cmd_typedump(argv[2]);
    }
    if (strcmp(argv[1], "emit") == 0) {
        if (argc < 3) {
            fprintf(stderr, "usage: cseed emit <file.sw>\n");
            return 2;
        }
        return cmd_emit(argv[2]);
    }
    if (strcmp(argv[1], "build") == 0) {
        const char* out = NULL;
        int i;
        for (i = 3; i < argc; i++) {
            if (strcmp(argv[i], "-o") == 0 || strcmp(argv[i], "--output") == 0) {
                if (i + 1 >= argc) {
                    fprintf(stderr, "cseed build: -o requires a path\n");
                    return 2;
                }
                out = argv[++i];
            } else {
                fprintf(stderr, "cseed build: unknown option '%s'\n",
                        argv[i]);
                return 2;
            }
        }
        return cmd_build(argv[2], out, argv[0]);
    }
    fprintf(stderr, "cseed: unknown command '%s'\n", argv[1]);
    return usage();
}
