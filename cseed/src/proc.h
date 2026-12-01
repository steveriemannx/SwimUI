/* proc.h -- the seed's portable operating-system layer.
 *
 * Everything the seed needs from outside the C standard library lives here, so
 * that the platform #ifdefs stay in one place:
 *
 *   - child processes (`cseed_run_process`): POSIX fork/execvp/waitpid and
 *     Win32 CreateProcessA with CRT-compatible argument quoting.  There is
 *     never a shell, so arguments are passed verbatim on every platform;
 *   - path/file primitives used by module resolution and `cseed build`:
 *     stat/access/unlink/getcwd, realpath and absolute-path detection.
 *
 * POSIX behaviour is unchanged: the POSIX branches are the original calls.
 * MSVC has `_stat`/`_access`/`_unlink`/`_getcwd` and `_fullpath` instead of
 * `stat`/`access`/`unlink`/`getcwd`/`realpath`, and no <unistd.h>.
 */
#ifndef CSEED_PROC_H
#define CSEED_PROC_H

#include <limits.h>
#include <stddef.h>

#if defined(_WIN32)
#include <direct.h>   /* _getcwd */
#include <io.h>       /* _access, _unlink */
#include <sys/stat.h> /* struct _stat */
#include <sys/types.h>
#else
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h> /* access, unlink, getcwd */
#endif

/* Longest path the seed builds in a fixed buffer.  MSVC's <limits.h> has no
 * PATH_MAX (only _MAX_PATH, which is too small for _fullpath); glibc hides
 * POSIX's PATH_MAX under -std=c11 unless a feature macro is requested, so the
 * POSIX branch also has a fallback. */
#if defined(_WIN32)
#define CSEED_PATH_MAX 4096
#else
#ifndef PATH_MAX
#define PATH_MAX 4096
#endif
#define CSEED_PATH_MAX PATH_MAX
#endif

/* The separator of the `SWIM_PATH` search-path list. */
#if defined(_WIN32)
#define CSEED_PATH_LIST_SEP ';'
#else
#define CSEED_PATH_LIST_SEP ':'
#endif

/* True for characters that separate path components.  Windows accepts both
 * '/' and '\\' (the Win32 APIs and cl.exe handle either); POSIX keeps '/'. */
#if defined(_WIN32)
#define CSEED_IS_SEP(c) ((c) == '/' || (c) == '\\')
#else
#define CSEED_IS_SEP(c) ((c) == '/')
#endif

/* Run `exe` with the NULL-terminated argument vector `argv` (argv[0], when
 * present, is the program name the child sees), inheriting stdin/stdout/stderr,
 * and wait for it to finish.  No shell is involved.
 *
 * Returns the child's exit status (0 on success), or -1 when the process could
 * not be started or was terminated by a signal. */
int cseed_run_process(const char* exe, char* const argv[]);

/* 1 when `path` exists and is readable. */
int cseed_file_exists(const char* path);

/* 1 when `path` names a regular file (not a directory). */
int cseed_is_regular_file(const char* path);

/* 1 when `path` is absolute: a leading '/' (both platforms), a drive root
 * ("C:\dir", "C:/dir") or a UNC path ("\\server\share") on Windows. */
int cseed_path_is_absolute(const char* path);

/* malloc'd canonical absolute path when the file exists, else NULL.  The
 * caller frees() it.  POSIX realpath(); Windows _fullpath(). */
char* cseed_path_real(const char* path);

/* 1 when the current working directory was stored NUL-terminated in `buf`. */
int cseed_current_dir(char* buf, size_t cap);

/* Remove a file.  Returns 0 on success, -1 on failure. */
int cseed_file_remove(const char* path);

/* Pointer to the last path separator in `path`, or NULL. */
const char* cseed_path_last_sep(const char* path);

/* Write "base/name" into `out` without doubling a separator (or adding one
 * when `base` is empty).  A '/' is used on both platforms: Win32 accepts it and
 * it keeps the seed's diagnostics byte-stable. */
void cseed_path_join(char* out, size_t cap, const char* base, const char* name);

#endif /* CSEED_PROC_H */
