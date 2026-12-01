/* swimrt_system.c -- OS integration for the Swim runtime.
 *
 * The compiler is written in Swim and needs to touch the outside world:
 * read/write source and generated C files, walk import directories, inspect
 * the environment, run the C compiler and see the command line.  These
 * builtins are intentionally small wrappers with a POSIX layer and a Win32
 * layer; both expose exactly the same behaviour.
 *
 * Everything here is exposed as free functions in Swim source:
 *
 *   readFile(_ path: String) -> String?
 *   writeFile(_ path: String, contents: String) -> Bool
 *   fileExists(_ path: String) -> Bool
 *   isDirectory(_ path: String) -> Bool
 *   listDirectory(_ path: String) -> [String]?
 *   createDirectory(_ path: String) -> Bool
 *   removePath(_ path: String) -> Bool
 *   getEnv(_ name: String) -> String?
 *   setEnv(_ name: String, value: String) -> Bool
 *   commandLineArguments() -> [String]
 *   currentDirectory() -> String
 *   temporaryDirectory() -> String
 *   runCommand(_ executable: String, arguments: [String]) -> (Int, String)
 *   writeStderr(_ text: String) -> Void
 *   hostOS() -> String
 *   hostArch() -> String
 */
/* glibc hides POSIX declarations (setenv, fileno, ...) behind feature-test
 * macros; request POSIX.1-2008 before the first system header. */
#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#include "swimrt_internal.h"

#include <errno.h>
#include <limits.h>

#if defined(_WIN32)
#include <windows.h>
#include <direct.h>
#include <io.h>
#define SWIM_PATH_MAX MAX_PATH
#else
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(PATH_MAX)
#define SWIM_PATH_MAX PATH_MAX
#else
#define SWIM_PATH_MAX 4096
#endif
#endif

/* ================================================================== */
/* helpers                                                             */
/* ================================================================== */
static const char* sys_data(SwimValue v) {
    v = SwimDeref(v);
    if (v == NULL || v->type->kind != SWIM_KIND_STRING) return NULL;
    return ((SwimStringObj*)v)->data;
}

static int64_t sys_strlen(SwimValue v) {
    v = SwimDeref(v);
    if (v == NULL || v->type->kind != SWIM_KIND_STRING) return 0;
    return ((SwimStringObj*)v)->len;
}

/* Copy a Swim string into a NUL-terminated malloc buffer. */
static char* sys_dup(SwimValue v) {
    const char* d = sys_data(v);
    int64_t n = sys_strlen(v);
    char* out = (char*)malloc((size_t)n + 1);
    if (out == NULL) {
        fprintf(stderr, "swim: out of memory\n");
        exit(1);
    }
    if (n) memcpy(out, d, (size_t)n);
    out[n] = '\0';
    return out;
}

/* Position of a labelled argument in a call, or -1. */
static int sys_arg_index(const char* labels, const char* label, int argc) {
    if (!labels) return -1;
    char buf[512];
    strncpy(buf, labels, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    char* p = buf;
    int idx = 0;
    while (p && idx < argc) {
        char* comma = strchr(p, ',');
        if (comma) *comma = '\0';
        if (strcmp(p, label) == 0) return idx;
        if (!comma) break;
        p = comma + 1;
        idx++;
    }
    return -1;
}

/* Fetch argument `label`, falling back to positional `pos`. */
static int sys_arg(const char* labels, const char* label, int argc, int pos) {
    int idx = sys_arg_index(labels, label, argc);
    if (idx >= 0 && idx < argc) return idx;
    if (pos >= 0 && pos < argc) return pos;
    return -1;
}

static SwimValue sys_make_string(const char* text, int64_t len) {
    return SwimString(text, len);
}

static SwimValue sys_string_array(char** items, int64_t n) {
    SwimValue arr = SwimArrayNew(&SwimType_String);
    for (int64_t i = 0; i < n; i++) {
        SwimValue s = SwimCStr(items[i]);
        SwimArrayAppendValue(arr, s);
        SwimRelease(s);
        free(items[i]);
    }
    free(items);
    return arr;
}

/* Append a directory entry name to a growing char* vector (shared by the
 * POSIX and Win32 directory walkers). */
static void sys_names_push(char*** items, int64_t* n, int64_t* cap,
                           const char* name) {
    if (*n >= *cap) {
        int64_t nc = *cap ? *cap * 2 : 16;
        char** grown = (char**)realloc(*items, (size_t)nc * sizeof(char*));
        if (grown == NULL) {
            fprintf(stderr, "swim: out of memory\n");
            exit(1);
        }
        *items = grown;
        *cap = nc;
    }
    {
        size_t len = strlen(name);
        (*items)[*n] = (char*)malloc(len + 1);
        if ((*items)[*n] == NULL) {
            fprintf(stderr, "swim: out of memory\n");
            exit(1);
        }
        memcpy((*items)[*n], name, len + 1);
    }
    (*n)++;
}

/* ================================================================== */
/* files                                                               */
/* ================================================================== */
static SwimValue sys_read_file(SwimValue pathv) {
    char* path = sys_dup(pathv);
    FILE* f = fopen(path, "rb");
    if (f == NULL) {
        free(path);
        return SwimNone();
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        free(path);
        return SwimNone();
    }
    long size = ftell(f);
    if (size < 0) {
        fclose(f);
        free(path);
        return SwimNone();
    }
    rewind(f);
    char* buf = (char*)malloc((size_t)size + 1);
    if (buf == NULL) {
        fclose(f);
        free(path);
        fprintf(stderr, "swim: out of memory\n");
        exit(1);
    }
    size_t got = size > 0 ? fread(buf, 1, (size_t)size, f) : 0;
    fclose(f);
    free(path);
    SwimValue out = sys_make_string(buf, (int64_t)got);
    free(buf);
    SwimValue some = SwimSome(out);
    SwimRelease(out);
    return some;
}

static SwimValue sys_write_file(SwimValue pathv, SwimValue contents) {
    char* path = sys_dup(pathv);
    const char* data = sys_data(contents);
    int64_t len = sys_strlen(contents);
    FILE* f = fopen(path, "wb");
    if (f == NULL) {
        free(path);
        return SwimBool(false);
    }
    int ok = 1;
    if (len > 0 && fwrite(data, 1, (size_t)len, f) != (size_t)len) ok = 0;
    if (fclose(f) != 0) ok = 0;
    free(path);
    return SwimBool(ok);
}

static SwimValue sys_file_exists(SwimValue pathv) {
    char* path = sys_dup(pathv);
#if defined(_WIN32)
    int ok = GetFileAttributesA(path) != INVALID_FILE_ATTRIBUTES;
#else
    struct stat st;
    int ok = stat(path, &st) == 0;
#endif
    free(path);
    return SwimBool(ok);
}

static SwimValue sys_is_directory(SwimValue pathv) {
    char* path = sys_dup(pathv);
#if defined(_WIN32)
    DWORD attrs = GetFileAttributesA(path);
    int ok = attrs != INVALID_FILE_ATTRIBUTES &&
             (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
#else
    struct stat st;
    int ok = stat(path, &st) == 0 && S_ISDIR(st.st_mode);
#endif
    free(path);
    return SwimBool(ok);
}

static SwimValue sys_list_directory(SwimValue pathv) {
    char* path = sys_dup(pathv);
#if defined(_WIN32)
    size_t plen = strlen(path);
    char* pattern;
    HANDLE h;
    WIN32_FIND_DATAA fd;
    int64_t cap = 16;
    int64_t n = 0;
    char** items;
    if (plen == 0) {
        free(path);
        return SwimNone();
    }
    pattern = (char*)malloc(plen + 3);
    if (pattern == NULL) {
        free(path);
        fprintf(stderr, "swim: out of memory\n");
        exit(1);
    }
    memcpy(pattern, path, plen);
    if (pattern[plen - 1] != '\\' && pattern[plen - 1] != '/')
        pattern[plen++] = '\\';
    pattern[plen++] = '*';
    pattern[plen] = '\0';
    free(path);
    h = FindFirstFileA(pattern, &fd);
    free(pattern);
    if (h == INVALID_HANDLE_VALUE) return SwimNone();
    items = (char**)malloc((size_t)cap * sizeof(char*));
    if (items == NULL) {
        FindClose(h);
        fprintf(stderr, "swim: out of memory\n");
        exit(1);
    }
    do {
        const char* name = fd.cFileName;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        sys_names_push(&items, &n, &cap, name);
    } while (FindNextFileA(h, &fd));
    FindClose(h);
    {
        SwimValue arr = sys_string_array(items, n);
        SwimValue some = SwimSome(arr);
        SwimRelease(arr);
        return some;
    }
#else
    DIR* dir = opendir(path);
    int64_t cap = 16;
    int64_t n = 0;
    char** items;
    struct dirent* ent;
    free(path);
    if (dir == NULL) return SwimNone();
    items = (char**)malloc((size_t)cap * sizeof(char*));
    if (items == NULL) {
        closedir(dir);
        fprintf(stderr, "swim: out of memory\n");
        exit(1);
    }
    while ((ent = readdir(dir)) != NULL) {
        const char* name = ent->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        sys_names_push(&items, &n, &cap, name);
    }
    closedir(dir);
    {
        SwimValue arr = sys_string_array(items, n);
        SwimValue some = SwimSome(arr);
        SwimRelease(arr);
        return some;
    }
#endif
}

#if defined(_WIN32)
static int sys_dir_exists(const char* path) {
    DWORD attrs = GetFileAttributesA(path);
    return attrs != INVALID_FILE_ATTRIBUTES &&
           (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

/* mkdir -p, aware of drive ("C:") and UNC ("\\\\server\\share") prefixes. */
static int sys_mkdir_p(const char* path) {
    char buf[SWIM_PATH_MAX];
    size_t len = strlen(path);
    size_t start = 0;
    if (len == 0 || len >= sizeof(buf)) return 0;
    memcpy(buf, path, len + 1);
    for (size_t i = 0; i < len; i++)
        if (buf[i] == '/') buf[i] = '\\';
    /* Drop trailing separators ("dir\\" -> "dir"), but keep "C:\\" and "\\\\". */
    while (len > 1 && buf[len - 1] == '\\') {
        if (len == 3 && buf[1] == ':') break;
        if (len == 2 && buf[0] == '\\' && buf[1] == '\\') break;
        buf[--len] = '\0';
    }
    if (len >= 2 && buf[1] == ':') {
        start = 2; /* keep the drive prefix */
    } else if (len >= 2 && buf[0] == '\\' && buf[1] == '\\') {
        /* Skip the \\server\share prefix; it must already exist. */
        size_t i = 2;
        int parts = 0;
        while (buf[i] != '\0' && parts < 2) {
            while (buf[i] != '\0' && buf[i] != '\\') i++;
            if (buf[i] == '\\') {
                i++;
                parts++;
            }
        }
        start = i;
    }
    for (size_t i = start + 1; i < len; i++) {
        if (buf[i] != '\\') continue;
        buf[i] = '\0';
        if (!sys_dir_exists(buf)) {
            if (_mkdir(buf) != 0 && errno != EEXIST) {
                buf[i] = '\\';
                return 0;
            }
        }
        buf[i] = '\\';
    }
    if (sys_dir_exists(buf)) return 1;
    return _mkdir(buf) == 0 || errno == EEXIST;
}
#else
/* mkdir -p */
static int sys_mkdir_p(const char* path) {
    char buf[SWIM_PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(buf)) return 0;
    memcpy(buf, path, len + 1);
    for (size_t i = 1; i < len; i++) {
        if (buf[i] != '/') continue;
        buf[i] = '\0';
        if (mkdir(buf, 0777) != 0 && errno != EEXIST) return 0;
        buf[i] = '/';
    }
    if (mkdir(buf, 0777) != 0) return errno == EEXIST;
    return 1;
}
#endif

static SwimValue sys_create_directory(SwimValue pathv) {
    char* path = sys_dup(pathv);
    int ok = sys_mkdir_p(path);
    free(path);
    return SwimBool(ok);
}

static SwimValue sys_remove_path(SwimValue pathv) {
    char* path = sys_dup(pathv);
#if defined(_WIN32)
    int ok = DeleteFileA(path) != 0;
    if (!ok) ok = RemoveDirectoryA(path) != 0;
#else
    int ok = remove(path) == 0;
#endif
    free(path);
    return SwimBool(ok);
}

/* ================================================================== */
/* environment                                                         */
/* ================================================================== */
static SwimValue sys_get_env(SwimValue namev) {
    char* name = sys_dup(namev);
    const char* value = getenv(name);
    free(name);
    if (value == NULL) return SwimNone();
    SwimValue s = SwimCStr(value);
    SwimValue out = SwimSome(s);
    SwimRelease(s);
    return out;
}

static SwimValue sys_set_env(SwimValue namev, SwimValue valuev) {
    char* name = sys_dup(namev);
    char* value = sys_dup(valuev);
#if defined(_WIN32)
    int ok = _putenv_s(name, value) == 0;
#else
    int ok = setenv(name, value, 1) == 0;
#endif
    free(name);
    free(value);
    return SwimBool(ok);
}

static SwimValue sys_current_directory(void) {
    char buf[SWIM_PATH_MAX];
#if defined(_WIN32)
    if (_getcwd(buf, (int)sizeof(buf)) == NULL) return SwimCStr(".");
#else
    if (getcwd(buf, sizeof(buf)) == NULL) return SwimCStr(".");
#endif
    return SwimCStr(buf);
}

static SwimValue sys_temporary_directory(void) {
#if defined(_WIN32)
    const char* tmp = getenv("TEMP");
    if (tmp == NULL || tmp[0] == '\0') tmp = getenv("TMP");
    if (tmp == NULL || tmp[0] == '\0') tmp = ".";
#else
    const char* tmp = getenv("TMPDIR");
    if (tmp == NULL || tmp[0] == '\0') tmp = "/tmp";
#endif
    return SwimCStr(tmp);
}

static SwimValue sys_command_line_arguments(void) {
    int argc = SwimProgramArgc();
    char** argv = SwimProgramArgv();
    SwimValue arr = SwimArrayNew(&SwimType_String);
    for (int i = 0; i < argc; i++) {
        SwimValue s = SwimCStr(argv[i] ? argv[i] : "");
        SwimArrayAppendValue(arr, s);
        SwimRelease(s);
    }
    return arr;
}

/* ================================================================== */
/* platform                                                            */
/* ================================================================== */
/* Host OS and architecture are compile-time facts: never call uname(2). */
static SwimValue sys_host_os(void) {
#if defined(_WIN32)
    return SwimCStr("Windows");
#elif defined(__APPLE__)
    return SwimCStr("macOS");
#elif defined(__linux__)
    return SwimCStr("Linux");
#elif defined(__FreeBSD__)
    return SwimCStr("FreeBSD");
#else
    return SwimCStr("Unknown");
#endif
}

static SwimValue sys_host_arch(void) {
#if defined(__aarch64__) || defined(_M_ARM64)
    return SwimCStr("arm64");
#elif defined(__x86_64__) || defined(_M_X64)
    return SwimCStr("x86_64");
#elif defined(__i386__) || defined(_M_IX86)
    return SwimCStr("x86");
#elif defined(__arm__) || defined(_M_ARM)
    return SwimCStr("arm");
#else
    return SwimCStr("unknown");
#endif
}

/* ================================================================== */
/* processes                                                           */
/* ================================================================== */
#if defined(_WIN32)
/* Quote one argument exactly the way the MSVC CRT parses argv.  The caller
 * guarantees that `dst` has room: two output bytes per input byte plus the
 * surrounding quotes is the worst case. */
static char* sys_quote_arg(char* dst, const char* arg) {
    int need_quote = (*arg == '\0' || strpbrk(arg, " \t\"") != NULL);
    if (need_quote) *dst++ = '"';
    while (*arg) {
        size_t backslashes = 0;
        while (*arg == '\\') {
            arg++;
            backslashes++;
        }
        if (*arg == '\0') {
            size_t count = need_quote ? backslashes * 2 : backslashes;
            for (size_t i = 0; i < count; i++) *dst++ = '\\';
        } else if (*arg == '"') {
            for (size_t i = 0; i < backslashes * 2 + 1; i++) *dst++ = '\\';
            *dst++ = '"';
            arg++;
        } else {
            for (size_t i = 0; i < backslashes; i++) *dst++ = '\\';
            *dst++ = *arg++;
        }
    }
    if (need_quote) *dst++ = '"';
    return dst;
}

static char* sys_read_capture(const char* path, int64_t* outlen) {
    FILE* f = fopen(path, "rb");
    long size;
    char* buf;
    size_t got;
    *outlen = 0;
    if (f == NULL) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return NULL;
    }
    size = ftell(f);
    if (size <= 0) {
        fclose(f);
        return NULL;
    }
    rewind(f);
    buf = (char*)malloc((size_t)size);
    if (buf == NULL) {
        fclose(f);
        fprintf(stderr, "swim: out of memory\n");
        exit(1);
    }
    got = fread(buf, 1, (size_t)size, f);
    fclose(f);
    *outlen = (int64_t)got;
    return buf;
}
#endif

static SwimValue sys_run_command(SwimValue exev, SwimValue argsv) {
    char* exe = sys_dup(exev);
    int nargs = 1;
    SwimValue args = SwimDeref(argsv);
    if (args != NULL && args->type->kind == SWIM_KIND_ARRAY)
        nargs += (int)((SwimArrayObj*)args)->n;
    char** vec = (char**)calloc((size_t)nargs + 1, sizeof(char*));
    if (vec == NULL) {
        free(exe);
        fprintf(stderr, "swim: out of memory\n");
        exit(1);
    }
    vec[0] = exe;
    if (args != NULL && args->type->kind == SWIM_KIND_ARRAY) {
        SwimArrayObj* a = (SwimArrayObj*)args;
        for (int64_t i = 0; i < a->n; i++) vec[i + 1] = sys_dup(a->items[i]);
    }

    int status = 127;
    char* output = NULL;
    int64_t outlen = 0;

#if defined(_WIN32)
    {
        size_t cmdlen = 1;
        char* cmd;
        STARTUPINFOA si;
        PROCESS_INFORMATION pi;
        char tempdir[MAX_PATH];
        char tempfile[MAX_PATH];

        for (int i = 0; i < nargs; i++) cmdlen += strlen(vec[i]) * 2 + 4;
        cmd = (char*)malloc(cmdlen);
        if (cmd == NULL) {
            fprintf(stderr, "swim: out of memory\n");
            exit(1);
        }
        {
            char* p = cmd;
            for (int i = 0; i < nargs; i++) {
                if (i) *p++ = ' ';
                p = sys_quote_arg(p, vec[i]);
            }
            *p = '\0';
        }

        ZeroMemory(&si, sizeof(si));
        si.cb = sizeof(si);
        if (GetTempPathA((DWORD)MAX_PATH, tempdir) == 0 ||
            GetTempFileNameA(tempdir, "swm", 0, tempfile) == 0) {
            fprintf(stderr, "swim: cannot create capture file\n");
        } else {
            SECURITY_ATTRIBUTES sa;
            HANDLE hcap;
            sa.nLength = sizeof(sa);
            sa.lpSecurityDescriptor = NULL;
            sa.bInheritHandle = TRUE;
            hcap = CreateFileA(tempfile, GENERIC_READ | GENERIC_WRITE,
                               FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                               CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
            if (hcap == INVALID_HANDLE_VALUE) {
                fprintf(stderr, "swim: cannot create capture file\n");
                DeleteFileA(tempfile);
            } else {
                si.dwFlags = STARTF_USESTDHANDLES;
                si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
                si.hStdOutput = hcap;
                si.hStdError = hcap;
                ZeroMemory(&pi, sizeof(pi));
                if (CreateProcessA(NULL, cmd, NULL, NULL, TRUE, 0, NULL, NULL,
                                   &si, &pi)) {
                    WaitForSingleObject(pi.hProcess, INFINITE);
                    {
                        DWORD code = 127;
                        if (GetExitCodeProcess(pi.hProcess, &code))
                            status = (int)code;
                    }
                    CloseHandle(pi.hProcess);
                    CloseHandle(pi.hThread);
                } else {
                    fprintf(stderr, "swim: cannot execute '%s'\n", vec[0]);
                }
                CloseHandle(hcap);
                output = sys_read_capture(tempfile, &outlen);
                DeleteFileA(tempfile);
            }
        }
        free(cmd);
    }
#else
    /* Capture both stdout and stderr in an unlinked temp file. */
    FILE* cap = tmpfile();
    if (cap == NULL) {
        fprintf(stderr, "swim: cannot create capture file\n");
    } else {
        fflush(NULL);
        pid_t pid = fork();
        if (pid == 0) {
            int fd = fileno(cap);
            dup2(fd, STDOUT_FILENO);
            dup2(fd, STDERR_FILENO);
            execvp(vec[0], vec);
            fprintf(stderr, "swim: cannot execute '%s': %s\n", vec[0],
                    strerror(errno));
            _exit(127);
        } else if (pid < 0) {
            fprintf(stderr, "swim: fork failed: %s\n", strerror(errno));
        } else {
            int wstatus = 0;
            while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {
            }
            if (WIFEXITED(wstatus)) status = WEXITSTATUS(wstatus);
            else if (WIFSIGNALED(wstatus)) status = 128 + WTERMSIG(wstatus);
            if (fseek(cap, 0, SEEK_END) == 0) {
                long size = ftell(cap);
                if (size > 0) {
                    rewind(cap);
                    output = (char*)malloc((size_t)size);
                    if (output != NULL)
                        outlen = (int64_t)fread(output, 1, (size_t)size, cap);
                }
            }
        }
        fclose(cap);
    }
#endif

    for (int i = 0; i < nargs; i++) free(vec[i]);
    free(vec);

    SwimValue outstr = output != NULL
                           ? sys_make_string(output, outlen)
                           : sys_make_string("", 0);
    free(output);
    SwimValue items[2];
    items[0] = SwimInt(status);
    items[1] = outstr;
    SwimValue tuple = SwimTupleFrom(2, items);
    SwimRelease(outstr);
    return tuple;
}

static SwimValue sys_write_stderr(SwimValue text) {
    fflush(stdout);
    const char* data = sys_data(text);
    int64_t len = sys_strlen(text);
    if (len > 0) fwrite(data, 1, (size_t)len, stderr);
    fflush(stderr);
    return SwimVoid();
}

/* ================================================================== */
/* dispatch                                                            */
/* ================================================================== */
SwimValue SwimSystemBuiltinCall(const char* name, const char* labels, int argc,
                                SwimValue* argv, int* handled) {
    *handled = 1;
    int ipath = sys_arg(labels, "path", argc, 0);
    if (strcmp(name, "readFile") == 0) {
        if (ipath < 0) SwimFatalFmt("readFile expects a path");
        return sys_read_file(argv[ipath]);
    }
    if (strcmp(name, "writeFile") == 0) {
        int icont = sys_arg(labels, "contents", argc, 1);
        if (ipath < 0 || icont < 0)
            SwimFatalFmt("writeFile expects a path and contents");
        return sys_write_file(argv[ipath], argv[icont]);
    }
    if (strcmp(name, "fileExists") == 0) {
        if (ipath < 0) SwimFatalFmt("fileExists expects a path");
        return sys_file_exists(argv[ipath]);
    }
    if (strcmp(name, "isDirectory") == 0) {
        if (ipath < 0) SwimFatalFmt("isDirectory expects a path");
        return sys_is_directory(argv[ipath]);
    }
    if (strcmp(name, "listDirectory") == 0) {
        if (ipath < 0) SwimFatalFmt("listDirectory expects a path");
        return sys_list_directory(argv[ipath]);
    }
    if (strcmp(name, "createDirectory") == 0) {
        if (ipath < 0) SwimFatalFmt("createDirectory expects a path");
        return sys_create_directory(argv[ipath]);
    }
    if (strcmp(name, "removePath") == 0) {
        if (ipath < 0) SwimFatalFmt("removePath expects a path");
        return sys_remove_path(argv[ipath]);
    }
    if (strcmp(name, "getEnv") == 0) {
        int iname = sys_arg(labels, "name", argc, 0);
        if (iname < 0) SwimFatalFmt("getEnv expects a name");
        return sys_get_env(argv[iname]);
    }
    if (strcmp(name, "setEnv") == 0) {
        int iname = sys_arg(labels, "name", argc, 0);
        int ivalue = sys_arg(labels, "value", argc, 1);
        if (iname < 0 || ivalue < 0)
            SwimFatalFmt("setEnv expects a name and a value");
        return sys_set_env(argv[iname], argv[ivalue]);
    }
    if (strcmp(name, "commandLineArguments") == 0) {
        return sys_command_line_arguments();
    }
    if (strcmp(name, "currentDirectory") == 0) {
        return sys_current_directory();
    }
    if (strcmp(name, "temporaryDirectory") == 0) {
        return sys_temporary_directory();
    }
    if (strcmp(name, "runCommand") == 0) {
        int iexe = sys_arg(labels, "executable", argc, 0);
        int iargs = sys_arg(labels, "arguments", argc, 1);
        if (iexe < 0) SwimFatalFmt("runCommand expects an executable");
        if (iargs >= 0) return sys_run_command(argv[iexe], argv[iargs]);
        SwimValue empty = SwimArrayNew(NULL);
        SwimValue out = sys_run_command(argv[iexe], empty);
        SwimRelease(empty);
        return out;
    }
    if (strcmp(name, "hostOS") == 0) return sys_host_os();
    if (strcmp(name, "hostArch") == 0) return sys_host_arch();
    if (strcmp(name, "writeStderr") == 0) {
        int itext = sys_arg(labels, "text", argc, 0);
        if (itext < 0) itext = argc - 1;
        if (itext < 0) SwimFatalFmt("writeStderr expects text");
        return sys_write_stderr(argv[itext]);
    }
    *handled = 0;
    return SwimVoid();
}
