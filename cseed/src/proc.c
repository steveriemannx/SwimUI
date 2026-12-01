/* proc.c -- the seed's portable operating-system layer; see proc.h. */
#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif
/* glibc hides realpath() under -std=c11 (strict ANSI) unless a feature macro
 * is requested; POSIX/macOS/FreeBSD declare it unconditionally. */
#if !defined(_WIN32) && !defined(_DEFAULT_SOURCE)
#define _DEFAULT_SOURCE 1
#endif

#include "proc.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "util.h"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <sys/wait.h>
#endif

/* ---------------------------------------------------------------- files --- */

#if defined(_WIN32)
typedef struct _stat CseedStat;
#define CS_STAT(path, st) _stat((path), (st))
#define CS_ISREG(mode) (((mode) & _S_IFMT) == _S_IFREG)
#else
typedef struct stat CseedStat;
#define CS_STAT(path, st) stat((path), (st))
#define CS_ISREG(mode) S_ISREG(mode)
#endif

int cseed_file_exists(const char* path) {
    if (path == NULL || path[0] == '\0') return 0;
#if defined(_WIN32)
    return _access(path, 4) == 0; /* 4 == read permission */
#else
    return access(path, R_OK) == 0;
#endif
}

int cseed_is_regular_file(const char* path) {
    CseedStat st;
    if (path == NULL || path[0] == '\0') return 0;
    if (CS_STAT(path, &st) != 0) return 0;
    return CS_ISREG(st.st_mode) ? 1 : 0;
}

int cseed_current_dir(char* buf, size_t cap) {
    if (buf == NULL || cap == 0) return 0;
#if defined(_WIN32)
    return _getcwd(buf, (int)cap) != NULL;
#else
    return getcwd(buf, cap) != NULL;
#endif
}

int cseed_file_remove(const char* path) {
    if (path == NULL) return -1;
#if defined(_WIN32)
    return _unlink(path);
#else
    return unlink(path);
#endif
}

/* ---------------------------------------------------------------- paths --- */

int cseed_path_is_absolute(const char* path) {
    if (path == NULL || path[0] == '\0') return 0;
#if defined(_WIN32)
    if (CSEED_IS_SEP(path[0])) return 1; /* "/dir", "\dir", "\\server\share" */
    if (((path[0] >= 'A' && path[0] <= 'Z') ||
         (path[0] >= 'a' && path[0] <= 'z')) &&
        path[1] == ':' && CSEED_IS_SEP(path[2]))
        return 1; /* "C:\dir" / "C:/dir" */
    return 0;
#else
    return path[0] == '/';
#endif
}

const char* cseed_path_last_sep(const char* path) {
    const char* last = NULL;
    if (path == NULL) return NULL;
    for (; *path != '\0'; path++)
        if (CSEED_IS_SEP(*path)) last = path;
    return last;
}

void cseed_path_join(char* out, size_t cap, const char* base, const char* name) {
    size_t n;
    if (out == NULL || cap == 0) return;
    if (base == NULL) base = "";
    if (name == NULL) name = "";
    n = strlen(base);
    if (n == 0)
        snprintf(out, cap, "%s", name);
    else if (CSEED_IS_SEP(base[n - 1]))
        snprintf(out, cap, "%s%s", base, name);
    else
        snprintf(out, cap, "%s/%s", base, name);
}

char* cseed_path_real(const char* path) {
    char buf[CSEED_PATH_MAX];
    char* result;
    if (path == NULL || path[0] == '\0') return NULL;
#if defined(_WIN32)
    if (_fullpath(buf, path, sizeof buf) == NULL) return NULL;
#else
    if (realpath(path, buf) == NULL) return NULL;
#endif
    result = (char*)malloc(strlen(buf) + 1);
    if (result == NULL) return NULL;
    strcpy(result, buf);
    return result;
}

/* ------------------------------------------------------------- processes --- */

#if defined(_WIN32)

/* Quote one argument the way the MSVC CRT parses a command line (MS docs,
 * "Parsing C command-line arguments"): backslashes are literal unless they
 * precede a double quote, where each one is doubled; a literal double quote is
 * written as \" -- and backslashes before the closing quote are doubled. */
static void win_quote_arg(Buf* b, const char* arg) {
    if (arg[0] == '\0' || strpbrk(arg, " \t\n\v\"") != NULL) {
        size_t i = 0;
        buf_putc(b, '"');
        while (arg[i] != '\0') {
            size_t backslashes = 0;
            while (arg[i] == '\\') {
                backslashes++;
                i++;
            }
            if (arg[i] == '\0') {
                /* the backslashes precede the closing quote: double them */
                while (backslashes > 0) {
                    buf_putc(b, '\\');
                    buf_putc(b, '\\');
                    backslashes--;
                }
                break;
            }
            while (backslashes > 0) {
                /* literal backslashes are doubled only before a quote */
                buf_putc(b, '\\');
                if (arg[i] == '"') buf_putc(b, '\\');
                backslashes--;
            }
            if (arg[i] == '"') buf_putc(b, '\\'); /* escape the quote itself */
            buf_putc(b, (unsigned char)arg[i]);
            i++;
        }
        buf_putc(b, '"');
    } else {
        buf_puts(b, arg);
    }
}

static int run_process_impl(const char* exe, char* const argv[]) {
    Buf cmd;
    Str line;
    STARTUPINFOA si;
    PROCESS_INFORMATION pi;
    DWORD code = 0;
    int i;

    buf_init(&cmd);
    win_quote_arg(&cmd, argv != NULL && argv[0] != NULL ? argv[0] : exe);
    for (i = 1; argv != NULL && argv[i] != NULL; i++) {
        buf_putc(&cmd, ' ');
        win_quote_arg(&cmd, argv[i]);
    }
    line = buf_str(&cmd); /* NUL-terminates in place */

    memset(&si, 0, sizeof si);
    si.cb = sizeof si;
    memset(&pi, 0, sizeof pi);
    if (!CreateProcessA(NULL, (char*)line.data, NULL, NULL, TRUE, 0, NULL, NULL,
                        &si, &pi)) {
        fprintf(stderr, "cseed: cannot execute '%s' (Win32 error %lu)\n", exe,
                (unsigned long)GetLastError());
        return -1;
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    if (!GetExitCodeProcess(pi.hProcess, &code)) code = (DWORD)-1;
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return (int)code;
}

#else /* POSIX */

static int run_process_impl(const char* exe, char* const argv[]) {
    pid_t pid;
    int status;

    pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        execvp(exe, argv);
        fprintf(stderr, "cseed: cannot execute '%s': %s\n", exe,
                strerror(errno));
        _exit(127);
    }
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -1; /* killed by a signal */
}

#endif /* _WIN32 */

int cseed_run_process(const char* exe, char* const argv[]) {
    if (exe == NULL) return -1;
    fflush(NULL); /* do not let buffered output race the child's output */
    return run_process_impl(exe, argv);
}
