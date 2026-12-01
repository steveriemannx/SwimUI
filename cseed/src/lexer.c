/* lexer.c -- the Swim lexer and #if preprocessor.
 *
 * A faithful port of src/swim/lexer.sw (cross-checked against the verified
 * Swim port src/swim/lexer.sw).  Source text is UTF-8 bytes; `pos` is a byte
 * offset, `line`/`col` count code points like reference, and token values are
 * byte slices (so non-ASCII text is preserved exactly).
 *
 * reference specifics reproduced here:
 *   * `ch in "xyz"` is True when `ch` is the empty string (end of input), which
 *     the reference lexer relies on (peek(1) in slash-star, `peek(1) in "xXbBoO"`,
 *     `peek() in "eE"`); `one_of()` below keeps that quirk;
 *   * `str.isdigit()/isalpha()/isalnum()` on ASCII is exact; for non-ASCII the
 *     classification is the range-table approximation from the Swim port
 *     (docs/cseed.md section 4.7);
 *   * the reference implementation's `_DIRECTIVE_RE` and `_check_version` regexes are hand-written;
 *   * `_ConditionParser`'s ValueError/IndexError-swallowing is a `failed` flag
 *     (the same technique as the Swim port).
 */
#include "lexer.h"

#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif

#include <stdio.h>
#include <string.h>

/* ========================================================================== */
/* UTF-8                                                                      */
/* ========================================================================== */

int utf8_width(unsigned char lead) {
    if (lead < 0x80) return 1;
    if (lead < 0xC0) return 1; /* stray continuation byte: consume one byte */
    if (lead < 0xE0) return 2;
    if (lead < 0xF0) return 3;
    if (lead < 0xF8) return 4;
    return 1;
}

int utf8_decode(Str s, size_t pos) {
    unsigned char b0;
    size_t w, i;
    int cp;
    if (pos >= s.len) return -1;
    b0 = (unsigned char)s.data[pos];
    if (b0 < 0x80) return (int)b0;
    w = (size_t)utf8_width(b0);
    if (w == 1 || pos + w > s.len) return (int)b0;
    if (w == 2) cp = b0 & 0x1F;
    else if (w == 3) cp = b0 & 0x0F;
    else cp = b0 & 0x07;
    for (i = 1; i < w; i++)
        cp = (cp << 6) | ((unsigned char)s.data[pos + i] & 0x3F);
    return cp;
}

size_t utf8_enc(int cp, char out[4]) {
    if (cp < 0 || cp > 0x10FFFF) return 0;
    if (cp <= 0x7F) {
        out[0] = (char)cp;
        return 1;
    }
    if (cp <= 0x7FF) {
        out[0] = (char)(0xC0 | (cp >> 6));
        out[1] = (char)(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp <= 0xFFFF) {
        out[0] = (char)(0xE0 | (cp >> 12));
        out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = (char)(0xF0 | (cp >> 18));
    out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    out[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    out[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
}

int utf8_char_len(Str s) {
    int n = 0;
    size_t i = 0;
    while (i < s.len) {
        unsigned char b = (unsigned char)s.data[i];
        if (b < 0x80) {
            i += 1;
        } else {
            size_t w = (size_t)utf8_width(b);
            if (i + w > s.len) i = s.len;
            else i += w;
        }
        n++;
    }
    return n;
}

Str utf8_slice_from_chars(Str s, size_t start_chars) {
    size_t i = 0, n = 0;
    while (i < s.len && n < start_chars) {
        unsigned char b = (unsigned char)s.data[i];
        if (b < 0x80) {
            i += 1;
        } else {
            size_t w = (size_t)utf8_width(b);
            if (i + w > s.len) i = s.len;
            else i += w;
        }
        n++;
    }
    return str_slice(s, i, s.len);
}

/* Byte length of the code point starting at `pos` (1 when out of range). */
static size_t char_width_at(Str s, size_t pos) {
    unsigned char b;
    if (pos >= s.len) return 1;
    b = (unsigned char)s.data[pos];
    if (b < 0x80) return 1;
    return (size_t)utf8_width(b);
}

/* ========================================================================== */
/* Character classification (reference str / unicodedata approximations)         */
/* ========================================================================== */

static int ascii_alpha(int b) {
    return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z');
}

static int ascii_digit(int b) { return b >= '0' && b <= '9'; }

static int ascii_alnum(int b) { return ascii_alpha(b) || ascii_digit(b); }

/* the reference implementation's str.isspace() for ASCII (and the \x1c-\x1f controls it accepts). */
static int py_space(int b) {
    if (b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\v' ||
        b == '\f')
        return 1;
    return b >= 0x1C && b <= 0x1F;
}

/* Approximation of unicodedata.category(ch) in ("Sm", "So", "Sk"), i.e.
 * the reference implementation's `is_operator_char` beyond ASCII.  Range table copied from the
 * verified Swim port (docs/cseed.md section 4.7). */
static int is_symbol_codepoint(int cp) {
    if (cp == 0x00A6 || cp == 0x00A9 || cp == 0x00AC || cp == 0x00AE) return 1;
    if (cp == 0x00B0 || cp == 0x00B1 || cp == 0x00D7 || cp == 0x00F7) return 1;
    if (cp == 0x2044) return 1;
    if (cp >= 0x2190 && cp <= 0x21FF) return 1;
    if (cp >= 0x2200 && cp <= 0x22FF) return 1;
    if (cp >= 0x2300 && cp <= 0x23FF) return 1;
    if (cp >= 0x2460 && cp <= 0x24FF) return 1;
    if (cp >= 0x2500 && cp <= 0x27BF) return 1;
    if (cp >= 0x2900 && cp <= 0x297F) return 1;
    if (cp >= 0x2A00 && cp <= 0x2AFF) return 1;
    if (cp >= 0x2B00 && cp <= 0x2BFF) return 1;
    if (cp >= 0x1F300 && cp <= 0x1FAFF) return 1;
    return 0;
}

/* Approximation of str.isalpha() for code points above ASCII. */
static int is_letter_codepoint(int cp) {
    if (cp == 0x00AA || cp == 0x00B5 || cp == 0x00BA) return 1;
    if (cp >= 0x00C0 && cp <= 0x00D6) return 1;
    if (cp >= 0x00D8 && cp <= 0x00F6) return 1;
    if (cp >= 0x00F8 && cp <= 0x02C1) return 1;
    if (cp >= 0x0370 && cp <= 0x0377) return 1;
    if (cp >= 0x037A && cp <= 0x037D) return 1;
    if (cp >= 0x0386 && cp <= 0x03FF) return 1;
    if (cp >= 0x0400 && cp <= 0x052F) return 1;
    if (cp >= 0x0531 && cp <= 0x0587) return 1;
    if (cp >= 0x0591 && cp <= 0x05F4) return 1;
    if (cp >= 0x0610 && cp <= 0x06FF) return 1;
    if (cp >= 0x0710 && cp <= 0x07FF) return 1;
    if (cp >= 0x0900 && cp <= 0x0DFF) return 1;
    if (cp >= 0x0E00 && cp <= 0x0FFF) return 1;
    if (cp >= 0x1000 && cp <= 0x1FFF) return 1;
    if (cp >= 0x2C00 && cp <= 0x2DFF) return 1;
    if (cp >= 0x3040 && cp <= 0x30FF) return 1;
    if (cp >= 0x3100 && cp <= 0x318F) return 1;
    if (cp >= 0x3400 && cp <= 0x4DBF) return 1;
    if (cp >= 0x4E00 && cp <= 0x9FFF) return 1;
    if (cp >= 0xA000 && cp <= 0xA48F) return 1;
    if (cp >= 0xAC00 && cp <= 0xD7A3) return 1;
    if (cp >= 0xF900 && cp <= 0xFAFF) return 1;
    if (cp >= 0xFB00 && cp <= 0xFB4F) return 1;
    return 0;
}

/* Approximation of str.isdigit() for code points above ASCII (decimal-digit
 * blocks only; numeric literals themselves are ASCII). */
static int is_unicode_digit_codepoint(int cp) {
    if (cp >= 0x0660 && cp <= 0x0669) return 1;
    if (cp >= 0x06F0 && cp <= 0x06F9) return 1;
    if (cp >= 0x0966 && cp <= 0x096F) return 1;
    if (cp >= 0x09E6 && cp <= 0x09EF) return 1;
    if (cp >= 0x0A66 && cp <= 0x0A6F) return 1;
    if (cp >= 0x0AE6 && cp <= 0x0AEF) return 1;
    if (cp >= 0x0B66 && cp <= 0x0B6F) return 1;
    if (cp >= 0x0BE6 && cp <= 0x0BEF) return 1;
    if (cp >= 0x0C66 && cp <= 0x0C6F) return 1;
    if (cp >= 0x0CE6 && cp <= 0x0CEF) return 1;
    if (cp >= 0x0D66 && cp <= 0x0D6F) return 1;
    if (cp >= 0x0E50 && cp <= 0x0E59) return 1;
    if (cp >= 0x0ED0 && cp <= 0x0ED9) return 1;
    if (cp >= 0x0F20 && cp <= 0x0F29) return 1;
    if (cp >= 0xFF10 && cp <= 0xFF19) return 1;
    if (cp >= 0x1D7CE && cp <= 0x1D7FF) return 1;
    return 0;
}

/* the reference implementation's ch.isalnum() for one non-ASCII code point. */
static int is_ident_continue_codepoint(int cp) {
    if (is_symbol_codepoint(cp)) return 0;
    return is_letter_codepoint(cp) || is_unicode_digit_codepoint(cp);
}

/* the reference implementation's ch.isdigit() for one code point. */
static int is_py_digit_codepoint(int cp) {
    if (cp >= '0' && cp <= '9') return 1;
    return is_unicode_digit_codepoint(cp);
}

/* str.isprintable() approximation, used only for the "unexpected character"
 * diagnostic (reference renders the character with repr()). */
static int is_printable_codepoint(int cp) {
    if (cp < 0x20 || cp == 0x7F) return 0;
    if (cp >= 0x80 && cp <= 0x9F) return 0;
    if (cp == 0xA0 || cp == 0xAD) return 0;
    if (cp >= 0x2000 && cp <= 0x200F) return 0;
    if (cp >= 0x2028 && cp <= 0x202F) return 0;
    if (cp >= 0x205F && cp <= 0x206F) return 0;
    if (cp == 0xFEFF) return 0;
    if (cp >= 0xD800 && cp <= 0xDFFF) return 0;
    if (cp >= 0xE000 && cp <= 0xF8FF) return 0;
    return 1;
}

/* Position-based classifiers: one code point of a byte string. */
static int is_py_digit_at(Str s, size_t pos) {
    int b;
    if (pos >= s.len) return 0;
    b = (unsigned char)s.data[pos];
    if (b < 0x80) return ascii_digit(b);
    return is_py_digit_codepoint(utf8_decode(s, pos));
}

static int is_alpha_at(Str s, size_t pos) {
    int b;
    if (pos >= s.len) return 0;
    b = (unsigned char)s.data[pos];
    if (b < 0x80) return ascii_alpha(b);
    return is_letter_codepoint(utf8_decode(s, pos));
}

static int is_alnum_at(Str s, size_t pos) {
    int b;
    if (pos >= s.len) return 0;
    b = (unsigned char)s.data[pos];
    if (b < 0x80) return ascii_alnum(b);
    return is_ident_continue_codepoint(utf8_decode(s, pos));
}

/* reference: ch == "_" or ch.isalnum() */
static int is_ident_continue_at(Str s, size_t pos) {
    int b;
    if (pos >= s.len) return 0;
    b = (unsigned char)s.data[pos];
    if (b < 0x80) return b == '_' || ascii_alnum(b);
    return is_ident_continue_codepoint(utf8_decode(s, pos));
}

/* the reference implementation's re \w, for the \b in the directive matcher. */
static int is_word_char_at(Str s, size_t pos) {
    int b;
    if (pos >= s.len) return 0;
    b = (unsigned char)s.data[pos];
    if (b < 0x80) return b == '_' || ascii_alnum(b);
    return is_ident_continue_codepoint(utf8_decode(s, pos));
}

/* reference: ch in OP_CHARS (ASCII) else unicodedata category Sm/So/Sk. */
static const char* OP_CHARS = "/=-+!*%<>&|^~?";

static int is_operator_char_at(Str s, size_t pos) {
    int b;
    if (pos >= s.len) return 0;
    b = (unsigned char)s.data[pos];
    if (b < 0x80) {
        if (b == 0) return 0;
        return strchr(OP_CHARS, b) != NULL;
    }
    return is_symbol_codepoint(utf8_decode(s, pos));
}

/* ========================================================================== */
/* Small string helpers (reference str methods)                                  */
/* ========================================================================== */

static Str py_lstrip(Str s) {
    size_t a = 0;
    while (a < s.len && py_space((unsigned char)s.data[a])) a++;
    return str_slice(s, a, s.len);
}

static Str py_strip(Str s) {
    size_t a = 0, b = s.len;
    while (a < b && py_space((unsigned char)s.data[a])) a++;
    while (b > a && py_space((unsigned char)s.data[b - 1])) b--;
    return str_slice(s, a, b);
}

/* the reference implementation's s.strip('"'): strip every leading/trailing double quote. */
static Str py_strip_quotes(Str s) {
    size_t a = 0, b = s.len;
    while (a < b && s.data[a] == '"') a++;
    while (b > a && s.data[b - 1] == '"') b--;
    return str_slice(s, a, b);
}

/* len(ln) - len(ln.lstrip(" \t")) as a code-point count. */
static int leading_indent_width(Str ln) {
    int i = 0;
    while ((size_t)i < ln.len) {
        unsigned char b = (unsigned char)ln.data[i];
        if (b == ' ' || b == '\t') i++;
        else break;
    }
    return i;
}

/* reference str.split("\n"): empty fields are preserved, including a trailing
 * one.  ("" splits to [""].) */
static void split_lines(Str s, StrVec* out) {
    size_t start = 0, i;
    for (i = 0; i < s.len; i++) {
        if (s.data[i] == '\n') {
            vec_push(out, str_slice(s, start, i));
            start = i + 1;
        }
    }
    vec_push(out, str_slice(s, start, s.len));
}

static Str join_lines(const StrVec* v) {
    Buf b;
    size_t i;
    buf_init(&b);
    for (i = 0; i < v->len; i++) {
        if (i) buf_putc(&b, '\n');
        buf_put_str(&b, v->data[i]);
    }
    return buf_str(&b);
}

/* reference repr() of one character, for "unexpected character {ch!r}". */
static Str py_repr_codepoint(int cp) {
    Buf b;
    if (cp < 0) cp = 0;
    buf_init(&b);
    if (cp == '\\') {
        buf_puts(&b, "'\\\\'");
    } else if (cp == '\'') {
        buf_puts(&b, "\"'\"");
    } else if (cp == '\t') {
        buf_puts(&b, "'\\t'");
    } else if (cp == '\n') {
        buf_puts(&b, "'\\n'");
    } else if (cp == '\r') {
        buf_puts(&b, "'\\r'");
    } else if (is_printable_codepoint(cp)) {
        char enc[4];
        size_t n = utf8_enc(cp, enc);
        buf_putc(&b, '\'');
        buf_write(&b, enc, n);
        buf_putc(&b, '\'');
    } else if (cp <= 0xFF) {
        buf_printf(&b, "'\\x%02x'", (unsigned)cp);
    } else if (cp <= 0xFFFF) {
        buf_printf(&b, "'\\u%04x'", (unsigned)cp);
    } else {
        buf_printf(&b, "'\\U%08x'", (unsigned)cp);
    }
    return buf_str(&b);
}

/* the reference implementation's int(text, 16) for a \u{...} body; -1 when it is not a valid
 * non-negative code point (reference raises ValueError, or chr() does). */
static int hex_digit_value(int b) {
    if (b >= '0' && b <= '9') return b - '0';
    if (b >= 'A' && b <= 'F') return b - 'A' + 10;
    if (b >= 'a' && b <= 'f') return b - 'a' + 10;
    return -1;
}

static int parse_hex_int(Str s) {
    Str t = py_strip(s);
    size_t i = 0;
    int value = 0, digits = 0, last_underscore = 0, too_big = 0, neg = 0;
    if (t.len == 0) return -1;
    if (t.data[0] == '+') {
        i = 1;
    } else if (t.data[0] == '-') {
        neg = 1;
        i = 1;
    }
    if (i + 1 < t.len && t.data[i] == '0' &&
        (t.data[i + 1] == 'x' || t.data[i + 1] == 'X'))
        i += 2;
    for (; i < t.len; i++) {
        int b = (unsigned char)t.data[i];
        if (b == '_') {
            if (digits == 0 || last_underscore) return -1;
            last_underscore = 1;
        } else {
            int d = hex_digit_value(b);
            if (d < 0) return -1;
            if (value > 0x10FFFF) {
                too_big = 1;
            } else {
                value = value * 16 + d;
            }
            digits++;
            last_underscore = 0;
        }
    }
    if (digits == 0 || last_underscore) return -1;
    if (neg || too_big) return -1;
    if (value > 0x10FFFF) return -1;
    return value;
}

/* ========================================================================== */
/* Conditional compilation constants                                          */
/* ========================================================================== */

/* Swift keywords (reserved words).  Duplicates in the reference literal collapse
 * to a single entry. */
static const char* const KEYWORDS[] = {
    "associatedtype", "class",    "deinit",    "enum",      "extension",
    "fileprivate",    "func",     "import",    "init",      "inout",
    "internal",       "let",      "open",      "operator",  "private",
    "precedencegroup", "protocol", "public",   "rethrows",  "static",
    "struct",         "subscript", "typealias", "var",      "break",
    "case",           "catch",    "continue",  "default",   "defer",
    "do",             "else",     "fallthrough", "for",     "guard",
    "if",             "in",       "repeat",    "return",    "throw",
    "switch",         "where",    "while",     "as",        "Any",
    "false",          "is",       "nil",       "super",     "self",
    "Self",           "throws",   "true",      "try",       "async",
    "await",
};

static int is_keyword(Str name) {
    size_t i;
    for (i = 0; i < sizeof KEYWORDS / sizeof KEYWORDS[0]; i++) {
        if (str_eq_cstr(name, KEYWORDS[i])) return 1;
    }
    return 0;
}

/* Compile-time conditional compilation flags.  "SWIM" is always defined;
 * additional flags come from `-D FLAG`. */
static StrVec CONDITIONAL_DEFINES;
static int defines_initialized = 0;

static void ensure_defines(void) {
    if (defines_initialized) return;
    defines_initialized = 1;
    vec_push(&CONDITIONAL_DEFINES, STR_LIT("SWIM"));
}

void cseed_set_defines(const char* const* names, size_t count) {
    size_t i;
    defines_initialized = 1;
    CONDITIONAL_DEFINES.len = 0;
    vec_push(&CONDITIONAL_DEFINES, STR_LIT("SWIM"));
    for (i = 0; i < count; i++) {
        const char* n = names ? names[i] : NULL;
        if (n && n[0]) vec_push(&CONDITIONAL_DEFINES, str_intern_cstr(n));
    }
}

static int is_defined(Str name) {
    size_t i;
    ensure_defines();
    for (i = 0; i < CONDITIONAL_DEFINES.len; i++) {
        if (str_eq(CONDITIONAL_DEFINES.data[i], name)) return 1;
    }
    return 0;
}

static int can_import(Str name) {
    static const char* const IMPORTS[] = {
        "Foundation", "Swift", "Dispatch", "Darwin",
        "Glibc",      "ObjectiveC", "Math", "swimrt",
    };
    size_t i;
    for (i = 0; i < sizeof IMPORTS / sizeof IMPORTS[0]; i++) {
        if (str_eq_cstr(name, IMPORTS[i])) return 1;
    }
    return 0;
}

/* Compile-time replacement for the reference implementation's
 * platform.system()/platform.machine.  #if os()/arch() describe the *target*
 * platform of the compiled seed, so they come from the compiler's predefined
 * macros rather than from a runtime uname(2) probe (which does not exist on
 * Windows and would report the host when cross-compiling).
 *
 * `SWIM_HOST_OS`/`SWIM_HOST_ARCH` (string literals) override the detected
 * values for a platform the macros cannot distinguish (e.g. a non-listed
 * Unix). */
#if defined(SWIM_HOST_OS)
#define CS_HOST_OS SWIM_HOST_OS
#elif defined(_WIN32)
#define CS_HOST_OS "Windows"
#elif defined(__APPLE__)
#define CS_HOST_OS "macOS"
#elif defined(__FreeBSD__)
#define CS_HOST_OS "FreeBSD"
#elif defined(__linux__)
#define CS_HOST_OS "Linux"
#else
#define CS_HOST_OS "" /* unknown host: os() never matches */
#endif

#if defined(SWIM_HOST_ARCH)
#define CS_HOST_ARCH SWIM_HOST_ARCH
#elif defined(__aarch64__) || defined(_M_ARM64)
#define CS_HOST_ARCH "arm64"
#elif defined(__x86_64__) || defined(__amd64__) || defined(_M_X64)
#define CS_HOST_ARCH "x86_64"
#elif defined(__i386__) || defined(__i686__) || defined(_M_IX86)
#define CS_HOST_ARCH "x86"
#elif defined(__arm__) || defined(_M_ARM)
#define CS_HOST_ARCH "arm"
#else
#define CS_HOST_ARCH "" /* unknown host: arch() never matches */
#endif

static Str platform_os(void) { return str_intern_cstr(CS_HOST_OS); }

static Str platform_arch(void) { return str_intern_cstr(CS_HOST_ARCH); }

/* reference:
 *   re.match(r"\s*(>=|<=|>|<|==)?\s*([\d.]+)\s*$", args)
 * then compare the dotted version against the (5, 9, 0) language version.
 * Hand-written: no regex anywhere in the seed. */
static int check_version(Str args) {
    size_t n = args.len, i = 0, number_start;
    const char* op = ">=";
    int current[3];
    int wanted[3];
    size_t wanted_len = 0, k;
    int more_than_three = 0;
    int relation = 0;
    current[0] = 5;
    current[1] = 9;
    current[2] = 0;
    wanted[0] = 0;
    wanted[1] = 0;
    wanted[2] = 0;

    while (i < n && py_space((unsigned char)args.data[i])) i++;
    if (i + 1 < n && args.data[i] == '>' && args.data[i + 1] == '=') {
        op = ">=";
        i += 2;
    } else if (i + 1 < n && args.data[i] == '<' && args.data[i + 1] == '=') {
        op = "<=";
        i += 2;
    } else if (i < n && args.data[i] == '>') {
        op = ">";
        i += 1;
    } else if (i < n && args.data[i] == '<') {
        op = "<";
        i += 1;
    } else if (i + 1 < n && args.data[i] == '=' && args.data[i + 1] == '=') {
        op = "==";
        i += 2;
    }
    while (i < n && py_space((unsigned char)args.data[i])) i++;
    number_start = i;
    while (i < n) {
        char c = args.data[i];
        if (c == '.' || (c >= '0' && c <= '9')) {
            i += 1;
        } else {
            break;
        }
    }
    if (i == number_start) return 0;
    {
        Str number = str_slice(args, number_start, i);
        size_t start = 0, j;
        while (i < n && py_space((unsigned char)args.data[i])) i++;
        if (i < n) return 0;
        for (j = 0; j <= number.len; j++) {
            if (j == number.len || number.data[j] == '.') {
                Str part = str_slice(number, start, j);
                int value = 0;
                size_t m;
                if (part.len == 0) return 0;
                for (m = 0; m < part.len; m++) {
                    int b = (unsigned char)part.data[m];
                    if (b < '0' || b > '9') return 0;
                    if (value < 1000000) value = value * 10 + (b - '0');
                }
                if (wanted_len < 3) wanted[wanted_len] = value;
                else more_than_three = 1;
                wanted_len++;
                start = j + 1;
            }
        }
    }
    /* reference pads `wanted` with zeros to len(current) and compares the tuples
     * elementwise, then by length. */
    for (k = 0; k < 3 && relation == 0; k++) {
        if (current[k] > wanted[k]) relation = 1;
        else if (current[k] < wanted[k]) relation = -1;
    }
    if (relation == 0 && more_than_three) relation = -1;
    if (strcmp(op, ">=") == 0) return relation >= 0;
    if (strcmp(op, "<=") == 0) return relation <= 0;
    if (strcmp(op, ">") == 0) return relation > 0;
    if (strcmp(op, "<") == 0) return relation < 0;
    return relation == 0; /* "==" */
}

/* ========================================================================== */
/* _ConditionParser                                                           */
/* ========================================================================== */

typedef struct CondParser {
    Str text;
    size_t pos;
    int failed;
} CondParser;

static void cp_skip_ws(CondParser* p) {
    while (p->pos < p->text.len &&
           py_space((unsigned char)p->text.data[p->pos]))
        p->pos++;
}

static int cp_match(CondParser* p, const char* token) {
    size_t n = strlen(token);
    if (p->failed) return 0;
    cp_skip_ws(p);
    if (p->pos + n <= p->text.len &&
        memcmp(p->text.data + p->pos, token, n) == 0) {
        p->pos += n;
        return 1;
    }
    return 0;
}

static Str cp_read_ident(CondParser* p) {
    size_t start;
    cp_skip_ws(p);
    start = p->pos;
    while (p->pos < p->text.len) {
        int b = (unsigned char)p->text.data[p->pos];
        if (b == '_' || is_alnum_at(p->text, p->pos)) {
            p->pos += char_width_at(p->text, p->pos);
        } else {
            break;
        }
    }
    if (start == p->pos) {
        p->failed = 1;
        return str_make("", 0);
    }
    return str_slice(p->text, start, p->pos);
}

static Str cp_read_args(CondParser* p) {
    size_t depth, start;
    if (!cp_match(p, "(")) {
        p->failed = 1;
        return str_make("", 0);
    }
    depth = 1;
    start = p->pos;
    while (p->pos < p->text.len) {
        char ch = p->text.data[p->pos];
        if (ch == '(') {
            depth++;
        } else if (ch == ')') {
            depth--;
            if (depth == 0) {
                Str args = str_slice(p->text, start, p->pos);
                p->pos += 1;
                return args;
            }
        }
        p->pos += 1;
    }
    p->failed = 1;
    return str_make("", 0);
}

static int cp_or(CondParser* p);

static int cp_primary(CondParser* p) {
    Str name = cp_read_ident(p);
    if (p->failed) return 0;
    cp_skip_ws(p);
    if (str_eq_cstr(name, "true") || str_eq_cstr(name, "false"))
        return str_eq_cstr(name, "true");
    if (p->pos < p->text.len && p->text.data[p->pos] == '(') {
        Str args = py_strip(cp_read_args(p));
        if (p->failed) return 0;
        if (str_eq_cstr(name, "os")) return str_eq(platform_os(), args);
        if (str_eq_cstr(name, "arch")) return str_eq(platform_arch(), args);
        if (str_eq_cstr(name, "canImport")) return can_import(args);
        if (str_eq_cstr(name, "targetEnvironment"))
            return str_eq_cstr(args, "simulator") && 0;
        if (str_eq_cstr(name, "swift") || str_eq_cstr(name, "compiler"))
            return check_version(args);
        return 0;
    }
    return is_defined(name);
}

static int cp_unary(CondParser* p) {
    if (p->failed) return 0;
    if (cp_match(p, "!")) return !cp_unary(p);
    if (cp_match(p, "(")) {
        int value = cp_or(p);
        if (p->failed) return 0;
        if (!cp_match(p, ")")) {
            p->failed = 1;
            return 0;
        }
        return value;
    }
    return cp_primary(p);
}

static int cp_and(CondParser* p) {
    int value;
    if (p->failed) return 0;
    value = cp_unary(p);
    if (p->failed) return 0;
    while (cp_match(p, "&&")) {
        int rhs = cp_unary(p);
        if (p->failed) return 0;
        value = value && rhs;
    }
    return value;
}

static int cp_or(CondParser* p) {
    int value;
    if (p->failed) return 0;
    value = cp_and(p);
    if (p->failed) return 0;
    while (cp_match(p, "||")) {
        int rhs = cp_and(p);
        if (p->failed) return 0;
        value = value || rhs;
    }
    return value;
}

static int cond_evaluate(Str text) {
    CondParser p;
    int value;
    p.text = text;
    p.pos = 0;
    p.failed = 0;
    value = cp_or(&p);
    cp_skip_ws(&p);
    if (p.failed) return 0;
    if (p.pos < p.text.len) return 0;
    return value != 0;
}

/* ========================================================================== */
/* #available / #unavailable replacement                                      */
/* ========================================================================== */

static Str replace_availability(Str text) {
    Buf out;
    size_t i = 0, n = text.len;
    buf_init(&out);
    while (i < n) {
        unsigned char ch = (unsigned char)text.data[i];
        if (ch == '"') {
            buf_putc(&out, ch);
            i++;
            while (i < n) {
                buf_putc(&out, (unsigned char)text.data[i]);
                if (text.data[i] == '\\' && i + 1 < n) {
                    buf_putc(&out, (unsigned char)text.data[i + 1]);
                    i += 2;
                    continue;
                }
                if (text.data[i] == '"') {
                    i++;
                    break;
                }
                i++;
            }
            continue;
        }
        if (str_starts_with_cstr(str_slice(text, i, n), "#available") ||
            str_starts_with_cstr(str_slice(text, i, n), "#unavailable")) {
            Str keyword = str_starts_with_cstr(str_slice(text, i, n), "#unavailable")
                              ? STR_LIT("#unavailable")
                              : STR_LIT("#available");
            int j = str_find_cstr(text, i + keyword.len, "(");
            size_t end, k;
            int depth = 0;
            if (j < 0) {
                buf_putc(&out, ch);
                i++;
                continue;
            }
            k = (size_t)j;
            while (k < n) {
                if (text.data[k] == '(') {
                    depth++;
                } else if (text.data[k] == ')') {
                    depth--;
                    if (depth == 0) break;
                }
                k++;
            }
            end = (k < n) ? k + 1 : n;
            {
                Str value = str_eq_cstr(keyword, "#unavailable") ? STR_LIT("false")
                                                                : STR_LIT("true");
                size_t span_chars =
                    (size_t)utf8_char_len(str_slice(text, i, end));
                size_t pad = span_chars > value.len ? span_chars - value.len : 0;
                buf_put_str(&out, value);
                while (pad-- > 0) buf_putc(&out, ' ');
            }
            i = end;
            continue;
        }
        buf_putc(&out, ch);
        i++;
    }
    return buf_str(&out);
}

/* ========================================================================== */
/* Directives + preprocess                                                    */
/* ========================================================================== */

/* Hand-written equivalent of
 *   re.match(r"^#(if|elseif|else|endif|error|warning)\b(.*)$", s)
 * Returns 0 when the line is not a directive. */
static int match_directive(Str s, Str* keyword, Str* rest) {
    static const char* const NAMES[] = {"if",  "elseif", "else",
                                        "endif", "error", "warning"};
    size_t i;
    if (s.len == 0 || s.data[0] != '#') return 0;
    for (i = 0; i < sizeof NAMES / sizeof NAMES[0]; i++) {
        size_t len = strlen(NAMES[i]);
        if (s.len >= 1 + len && memcmp(s.data + 1, NAMES[i], len) == 0) {
            size_t end = 1 + len;
            if (!is_word_char_at(s, end)) {
                *keyword = str_cstr(NAMES[i]);
                *rest = str_slice(s, end, s.len);
                return 1;
            }
        }
    }
    return 0;
}

typedef struct CondState {
    int parent_active;
    int taken;
    int current;
} CondState;

typedef VEC(CondState) CondStateVec;

Str preprocess(Str src, const char* filename, ErrCtx* err) {
    StrVec lines;
    CondStateVec stack;
    Buf buf;
    int active = 1;
    size_t index;
    (void)filename;

    vec_init(&lines);
    vec_init(&stack);
    buf_init(&buf);
    split_lines(src, &lines);

    for (index = 0; index < lines.len; index++) {
        Str line = lines.data[index];
        Str stripped = py_lstrip(line);
        Str keyword = str_make("", 0);
        Str rest = str_make("", 0);
        if (index > 0) buf_putc(&buf, '\n');

        if (match_directive(stripped, &keyword, &rest)) {
            rest = py_strip(rest);
            if (str_eq_cstr(keyword, "if")) {
                if (!active) {
                    CondState st;
                    st.parent_active = 0;
                    st.taken = 0;
                    st.current = 0;
                    vec_push(&stack, st);
                    continue;
                } else {
                    int cond = cond_evaluate(rest);
                    CondState st;
                    st.parent_active = active;
                    st.taken = cond;
                    st.current = active && cond;
                    active = st.current;
                    vec_push(&stack, st);
                }
            } else if (str_eq_cstr(keyword, "elseif")) {
                CondState* st;
                if (stack.len == 0)
                    err_raise(err, (int)index + 1, 0, "%s",
                              "#elseif without #if");
                st = &stack.data[stack.len - 1];
                if (!st->parent_active) {
                    st->current = 0;
                    active = 0;
                } else {
                    int cond = st->taken ? 0 : cond_evaluate(rest);
                    active = cond;
                    if (cond) st->taken = 1;
                    st->current = active;
                }
            } else if (str_eq_cstr(keyword, "else")) {
                CondState* st;
                if (stack.len == 0)
                    err_raise(err, (int)index + 1, 0, "%s", "#else without #if");
                st = &stack.data[stack.len - 1];
                active = st->parent_active && !st->taken;
                st->taken = 1;
                st->current = active;
            } else if (str_eq_cstr(keyword, "endif")) {
                CondState st;
                if (stack.len == 0)
                    err_raise(err, (int)index + 1, 0, "%s",
                              "#endif without #if");
                st = stack.data[stack.len - 1];
                stack.len--;
                active = st.parent_active;
            } else if (str_eq_cstr(keyword, "error") ||
                       str_eq_cstr(keyword, "warning")) {
                if (active && str_eq_cstr(keyword, "error")) {
                    Str message = py_strip_quotes(py_strip(rest));
                    Buf msg;
                    buf_init(&msg);
                    buf_puts(&msg, "#error: ");
                    buf_put_str(&msg, message);
                    err_raise(err, (int)index + 1, 0, "%s", buf_str(&msg).data);
                }
            }
            continue; /* the line is blanked */
        }

        if (!active) continue; /* the line is blanked */
        buf_put_str(&buf, replace_availability(line));
    }

    if (stack.len > 0)
        err_raise(err, (int)lines.len, 0, "%s", "#if without #endif");
    return buf_str(&buf);
}

/* ========================================================================== */
/* Lexer                                                                      */
/* ========================================================================== */

static int peek(Lexer* lx, size_t off) {
    size_t i = lx->pos + off;
    if (i < lx->src.len) return (unsigned char)lx->src.data[i];
    return -1;
}

/* the reference implementation's `ch in "xyz"`: the empty string / end of input matches. */
static int one_of(int ch, const char* chars) {
    if (ch < 0) return 1;
    if (ch == 0) return 0;
    return strchr(chars, ch) != NULL;
}

static int advance(Lexer* lx) {
    int ch;
    if (lx->pos >= lx->src.len) return -1;
    ch = (unsigned char)lx->src.data[lx->pos];
    lx->pos++;
    if (ch == '\n') {
        lx->line++;
        lx->col = 1;
    } else if (ch < 0x80 || ch >= 0xC0) {
        /* one column per code point: continuation bytes do not move it */
        lx->col++;
    }
    return ch;
}

/* Advance one whole code point (reference advances one character at a time). */
static void advance_char(Lexer* lx) {
    size_t w = char_width_at(lx->src, lx->pos), k;
    for (k = 0; k < w; k++) advance(lx);
}

void lexer_error(Lexer* lx, int line, int col, const char* msg) {
    err_raise(lx->err, line, col, "%s", msg);
}

static void skip_whitespace(Lexer* lx) {
    while (lx->pos < lx->src.len) {
        int ch = peek(lx, 0);
        if (py_space(ch)) {
            advance(lx);
        } else if (ch == '/' && peek(lx, 1) == '/') {
            while (lx->pos < lx->src.len && peek(lx, 0) != '\n') advance(lx);
        } else if (ch == '/' && peek(lx, 1) == '*') {
            int start_line = lx->line, start_col = lx->col;
            int depth = 1;
            advance(lx);
            advance(lx);
            while (lx->pos < lx->src.len && depth > 0) {
                if (peek(lx, 0) == '/' && peek(lx, 1) == '*') {
                    advance(lx);
                    advance(lx);
                    depth++;
                } else if (peek(lx, 0) == '*' && peek(lx, 1) == '/') {
                    advance(lx);
                    advance(lx);
                    depth--;
                } else {
                    advance(lx);
                }
            }
            if (depth > 0)
                lexer_error(lx, start_line, start_col,
                            "unterminated block comment");
        } else {
            return;
        }
    }
}

/* ---------------------------------------------------------------- tokens --- */

static Token make_token(Str kind, Str value, int line, int col) {
    Token t;
    t.kind = kind;
    t.value = str_intern_str(value);
    t.line = line;
    t.col = col;
    vec_init(&t.parts);
    return t;
}

static StringPart part_text(Str text) {
    StringPart p;
    p.kind = STR_LIT("text");
    p.text = str_intern_str(text);
    p.line = 0;
    p.col = 0;
    return p;
}

static StringPart part_expr(Str text, int line, int col) {
    StringPart p;
    p.kind = STR_LIT("expr");
    p.text = str_intern_str(text);
    p.line = line;
    p.col = col;
    return p;
}

static void flush_text(StringPartVec* parts, Buf* buf) {
    if (buf->len) {
        vec_push(parts, part_text(buf_str(buf)));
        buf_init(buf);
    }
}

/* ---------------------------------------------------------------- pieces --- */

static void lex_ident(Lexer* lx) {
    int line = lx->line, col = lx->col;
    if (peek(lx, 0) == '`') {
        size_t start;
        Str name;
        advance(lx);
        start = lx->pos;
        while (lx->pos < lx->src.len && peek(lx, 0) != '`') advance(lx);
        if (lx->pos >= lx->src.len)
            lexer_error(lx, lx->line, lx->col,
                        "unterminated backtick identifier");
        name = str_slice(lx->src, start, lx->pos);
        advance(lx); /* closing backtick */
        vec_push(&lx->tokens, make_token(TK_IDENT, name, line, col));
        return;
    }
    if (peek(lx, 0) == '$') {
        /* implicit closure parameter: $0, $1, ... */
        size_t start;
        Str name;
        advance(lx);
        start = lx->pos;
        while (lx->pos < lx->src.len && ascii_digit(peek(lx, 0))) advance(lx);
        if (start == lx->pos)
            lexer_error(lx, lx->line, lx->col, "expected digit after '$'");
        name = str_concat(STR_LIT("$"), str_slice(lx->src, start, lx->pos));
        vec_push(&lx->tokens, make_token(TK_IDENT, name, line, col));
        return;
    }
    {
        size_t start = lx->pos;
        Str name;
        Str kind = TK_IDENT;
        while (lx->pos < lx->src.len) {
            if (is_ident_continue_at(lx->src, lx->pos)) advance_char(lx);
            else break;
        }
        name = str_slice(lx->src, start, lx->pos);
        if (is_keyword(name)) kind = TK_KEYWORD;
        vec_push(&lx->tokens, make_token(kind, name, line, col));
    }
}

static void lex_operator(Lexer* lx) {
    int line = lx->line, col = lx->col;
    size_t start = lx->pos;
    while (lx->pos < lx->src.len && is_operator_char_at(lx->src, lx->pos)) {
        /* do not swallow a comment starter */
        if (peek(lx, 0) == '/' && one_of(peek(lx, 1), "/*")) {
            if (lx->pos == start) lexer_error(lx, lx->line, lx->col,
                                              "unexpected '/'");
            break;
        }
        advance_char(lx);
    }
    vec_push(&lx->tokens,
             make_token(TK_OP, str_slice(lx->src, start, lx->pos), line, col));
}

static void lex_number(Lexer* lx) {
    int line = lx->line, col = lx->col;
    size_t start = lx->pos;
    if (peek(lx, 0) == '0' && one_of(peek(lx, 1), "xXbBoO")) {
        advance(lx);
        if (lx->pos < lx->src.len) advance(lx);
        while (lx->pos < lx->src.len &&
               (is_alnum_at(lx->src, lx->pos) || peek(lx, 0) == '_'))
            advance_char(lx);
        vec_push(&lx->tokens, make_token(TK_NUMBER,
                                         str_slice(lx->src, start, lx->pos),
                                         line, col));
        return;
    }
    while (lx->pos < lx->src.len &&
           (is_py_digit_at(lx->src, lx->pos) || peek(lx, 0) == '_'))
        advance_char(lx);
    if (peek(lx, 0) == '.' && is_py_digit_at(lx->src, lx->pos + 1)) {
        advance(lx);
        while (lx->pos < lx->src.len &&
               (is_py_digit_at(lx->src, lx->pos) || peek(lx, 0) == '_'))
            advance_char(lx);
    }
    if (one_of(peek(lx, 0), "eE")) {
        if (is_py_digit_at(lx->src, lx->pos + 1) ||
            (one_of(peek(lx, 1), "+-") &&
             is_py_digit_at(lx->src, lx->pos + 2))) {
            advance(lx);
            if (lx->pos < lx->src.len && one_of(peek(lx, 0), "+-"))
                advance(lx);
            while (lx->pos < lx->src.len && is_py_digit_at(lx->src, lx->pos))
                advance_char(lx);
        }
    }
    vec_push(&lx->tokens,
             make_token(TK_NUMBER, str_slice(lx->src, start, lx->pos), line,
                        col));
}

/* --------------------------------------------------------------- strings --- */

static void scan_interpolation(Lexer* lx, Str* out_src, int* out_line,
                               int* out_col);

static void skip_string_in_interpolation(Lexer* lx) {
    int multiline = peek(lx, 1) == '"' && peek(lx, 2) == '"';
    int quotes = multiline ? 3 : 1;
    int q;
    for (q = 0; q < quotes; q++) advance(lx);
    while (lx->pos < lx->src.len) {
        int ch = peek(lx, 0);
        if (ch == '\\') {
            advance(lx);
            if (lx->pos < lx->src.len && peek(lx, 0) == '(') {
                Str nested_src;
                int nested_line, nested_col;
                advance(lx);
                scan_interpolation(lx, &nested_src, &nested_line, &nested_col);
            } else if (lx->pos < lx->src.len) {
                advance(lx);
            }
            continue;
        }
        if (ch == '"') {
            if (multiline) {
                if (peek(lx, 1) == '"' && peek(lx, 2) == '"') {
                    advance(lx);
                    advance(lx);
                    advance(lx);
                    return;
                }
                advance(lx);
            } else {
                advance(lx);
                return;
            }
        } else {
            advance(lx);
        }
    }
    lexer_error(lx, lx->line, lx->col,
                "unterminated string literal in interpolation");
}

static void scan_interpolation(Lexer* lx, Str* out_src, int* out_line,
                               int* out_col) {
    int depth = 1;
    size_t start = lx->pos;
    int start_line = lx->line, start_col = lx->col;
    while (lx->pos < lx->src.len) {
        int ch = peek(lx, 0);
        if (ch == '(') {
            depth++;
            advance(lx);
        } else if (ch == ')') {
            depth--;
            advance(lx);
            if (depth == 0) {
                *out_src = str_slice(lx->src, start, lx->pos - 1);
                *out_line = start_line;
                *out_col = start_col;
                return;
            }
        } else if (ch == '"') {
            /* nested string literal: skip it (interpolation aware scan) */
            skip_string_in_interpolation(lx);
        } else {
            advance(lx);
        }
    }
    lexer_error(lx, start_line, start_col,
                "unterminated string interpolation");
}

/* Approximate Swift's multiline string indentation stripping.  Faithful port
 * of Lexer.dedent_multiline: dedenting is code-point based, the parts are
 * rebuilt only when there are no interpolations. */
static StringPartVec dedent_multiline(StringPartVec parts) {
    Buf tb;
    Str text;
    StrVec lines;
    StrVec dedented;
    size_t lo, hi, i, indent;
    int found, all_text;
    Str joined;

    if (parts.len == 0) return parts;

    buf_init(&tb);
    for (i = 0; i < parts.len; i++) {
        if (str_eq(parts.data[i].kind, STR_LIT("text")))
            buf_put_str(&tb, parts.data[i].text);
    }
    text = buf_str(&tb);

    vec_init(&lines);
    split_lines(text, &lines);
    lo = 0;
    hi = lines.len;
    if (lo < hi && py_strip(lines.data[lo]).len == 0) lo++;
    if (hi > lo && py_strip(lines.data[hi - 1]).len == 0) hi--;

    indent = 0;
    found = 0;
    for (i = lo; i < hi; i++) {
        Str ln = lines.data[i];
        if (py_strip(ln).len != 0) {
            size_t w = (size_t)leading_indent_width(ln);
            if (!found) {
                indent = w;
                found = 1;
            } else if (w < indent) {
                indent = w;
            }
        }
    }

    vec_init(&dedented);
    for (i = lo; i < hi; i++) {
        Str ln = lines.data[i];
        if ((size_t)utf8_char_len(ln) >= indent)
            ln = utf8_slice_from_chars(ln, indent);
        vec_push(&dedented, ln);
    }
    joined = join_lines(&dedented);

    all_text = 1;
    for (i = 0; i < parts.len; i++) {
        if (!str_eq(parts.data[i].kind, STR_LIT("text"))) all_text = 0;
    }
    if (all_text) {
        StringPartVec out;
        vec_init(&out);
        vec_push(&out, part_text(joined));
        return out;
    }

    /* With interpolations do a simpler cleanup: strip a leading newline and
     * dedent each text part line by `indent` code points. */
    {
        StringPartVec out;
        int first = 1;
        vec_init(&out);
        for (i = 0; i < parts.len; i++) {
            StringPart p = parts.data[i];
            if (str_eq(p.kind, STR_LIT("text"))) {
                Str t = p.text;
                if (first && t.len > 0 && t.data[0] == '\n')
                    t = str_slice(t, 1, t.len);
                {
                    StrVec tl;
                    StrVec dl;
                    size_t j;
                    vec_init(&tl);
                    split_lines(t, &tl);
                    vec_init(&dl);
                    for (j = 0; j < tl.len; j++) {
                        Str ln = tl.data[j];
                        if ((size_t)utf8_char_len(ln) >= indent)
                            ln = utf8_slice_from_chars(ln, indent);
                        vec_push(&dl, ln);
                    }
                    t = join_lines(&dl);
                }
                vec_push(&out, part_text(t));
            } else {
                vec_push(&out, p);
            }
            first = 0;
        }
        return out;
    }
}

static void lex_string(Lexer* lx) {
    int line = lx->line, col = lx->col;
    int multiline = 0;
    StringPartVec parts;
    Buf buf;

    vec_init(&parts);
    buf_init(&buf);
    if (peek(lx, 1) == '"' && peek(lx, 2) == '"') {
        multiline = 1;
        advance(lx);
        advance(lx);
        advance(lx);
    } else {
        advance(lx);
    }

    for (;;) {
        int ch;
        if (lx->pos >= lx->src.len)
            lexer_error(lx, line, col, "unterminated string literal");
        ch = peek(lx, 0);

        if (ch == '"') {
            if (multiline) {
                if (peek(lx, 1) == '"' && peek(lx, 2) == '"') {
                    advance(lx);
                    advance(lx);
                    advance(lx);
                    break;
                }
                buf_putc(&buf, (unsigned char)advance(lx));
                continue;
            }
            advance(lx);
            break;
        }

        if (ch == '\\') {
            int nxt = peek(lx, 1);
            if (nxt == '(') {
                Str expr_src;
                int expr_line, expr_col;
                flush_text(&parts, &buf);
                advance(lx); /* backslash */
                advance(lx); /* opening paren */
                scan_interpolation(lx, &expr_src, &expr_line, &expr_col);
                vec_push(&parts, part_expr(expr_src, expr_line, expr_col));
                continue;
            }
            advance(lx); /* backslash */
            {
                size_t esc_start = lx->pos;
                size_t esc_len = 0;
                Str esc;
                if (lx->pos < lx->src.len) {
                    size_t w = char_width_at(lx->src, lx->pos);
                    size_t k;
                    if (esc_start + w > lx->src.len)
                        w = lx->src.len - esc_start;
                    for (k = 0; k < w; k++) advance(lx);
                    esc_len = lx->pos - esc_start;
                }
                esc = str_slice(lx->src, esc_start, esc_start + esc_len);
                if (str_eq_cstr(esc, "n")) {
                    buf_putc(&buf, '\n');
                } else if (str_eq_cstr(esc, "t")) {
                    buf_putc(&buf, '\t');
                } else if (str_eq_cstr(esc, "r")) {
                    buf_putc(&buf, '\r');
                } else if (str_eq_cstr(esc, "0")) {
                    buf_putc(&buf, 0);
                } else if (str_eq_cstr(esc, "\\")) {
                    buf_putc(&buf, '\\');
                } else if (str_eq_cstr(esc, "\"")) {
                    buf_putc(&buf, '"');
                } else if (str_eq_cstr(esc, "'")) {
                    buf_putc(&buf, '\'');
                } else if (str_eq_cstr(esc, "u")) {
                    /* \u{1F600} */
                    Buf hexs;
                    int cp;
                    if (peek(lx, 0) != '{')
                        lexer_error(lx, lx->line, lx->col,
                                    "expected '{' after \\u");
                    advance(lx);
                    buf_init(&hexs);
                    while (lx->pos < lx->src.len && peek(lx, 0) != '}')
                        buf_putc(&hexs, (unsigned char)advance(lx));
                    if (lx->pos >= lx->src.len)
                        lexer_error(lx, lx->line, lx->col,
                                    "unterminated \\u escape");
                    advance(lx);
                    cp = parse_hex_int(buf_str(&hexs));
                    if (cp < 0 || cp > 0x10FFFF)
                        lexer_error(lx, lx->line, lx->col,
                                    "invalid unicode escape");
                    {
                        char enc[4];
                        size_t n = utf8_enc(cp, enc);
                        buf_write(&buf, enc, n);
                    }
                } else if (multiline && str_eq_cstr(esc, "\n")) {
                    /* line continuation inside a multiline string */
                } else {
                    Buf msg;
                    buf_init(&msg);
                    buf_puts(&msg, "invalid escape sequence '\\");
                    buf_put_str(&msg, esc);
                    buf_putc(&msg, '\'');
                    lexer_error(lx, lx->line, lx->col, buf_str(&msg).data);
                }
                continue;
            }
        }

        buf_putc(&buf, (unsigned char)advance(lx));
    }

    flush_text(&parts, &buf);
    if (multiline) parts = dedent_multiline(parts);
    {
        Token t;
        t.kind = TK_STRING;
        t.value = str_intern_str(str_make("", 0));
        t.line = line;
        t.col = col;
        t.parts = parts;
        vec_push(&lx->tokens, t);
    }
}

/* ------------------------------------------------------------------ main --- */

Lexer* lexer_new(Str src, const char* filename, ErrCtx* err) {
    Lexer* lx = aalloc(sizeof *lx);
    memset(lx, 0, sizeof *lx);
    lx->src = src;
    lx->filename = filename;
    lx->pos = 0;
    lx->line = 1;
    lx->col = 1;
    lx->err = err;
    vec_init(&lx->tokens);
    return lx;
}

TokenVec tokenize(Str src, const char* filename, ErrCtx* err) {
    Str pre = preprocess(src, filename, err);
    return lexer_tokenize(lexer_new(pre, filename, err));
}

TokenVec lexer_tokenize(Lexer* lx) {
    while (lx->pos < lx->src.len) {
        int line, col, ch;
        skip_whitespace(lx);
        if (lx->pos >= lx->src.len) break;
        line = lx->line;
        col = lx->col;
        ch = peek(lx, 0);

        if (ch == '"') {
            lex_string(lx);
            continue;
        }
        if (is_py_digit_at(lx->src, lx->pos)) {
            lex_number(lx);
            continue;
        }
        if (ch == '_' || is_alpha_at(lx->src, lx->pos) || ch == '$' ||
            ch == '`') {
            lex_ident(lx);
            continue;
        }
        if (is_operator_char_at(lx->src, lx->pos)) {
            lex_operator(lx);
            continue;
        }
        if (ch == '.') {
            /* ``...`` and ``..<`` are range operators, otherwise punct */
            if (peek(lx, 1) == '.' && peek(lx, 2) == '.') {
                advance(lx);
                advance(lx);
                advance(lx);
                vec_push(&lx->tokens,
                         make_token(TK_OP, STR_LIT("..."), line, col));
            } else if (peek(lx, 1) == '.' && peek(lx, 2) == '<') {
                advance(lx);
                advance(lx);
                advance(lx);
                vec_push(&lx->tokens,
                         make_token(TK_OP, STR_LIT("..<"), line, col));
            } else {
                advance(lx);
                vec_push(&lx->tokens,
                         make_token(TK_PUNCT, STR_LIT("."), line, col));
            }
            continue;
        }
        if (ch != 0 && strchr("(){}[],:;@#\\", ch) != NULL) {
            advance(lx);
            vec_push(&lx->tokens,
                     make_token(TK_PUNCT,
                                str_slice(lx->src, lx->pos - 1, lx->pos), line,
                                col));
            continue;
        }
        {
            Str rep = py_repr_codepoint(utf8_decode(lx->src, lx->pos));
            Buf msg;
            buf_init(&msg);
            buf_puts(&msg, "unexpected character ");
            buf_put_str(&msg, rep);
            lexer_error(lx, line, col, buf_str(&msg).data);
        }
    }
    vec_push(&lx->tokens,
             make_token(TK_EOF, str_make("", 0), lx->line, lx->col));
    return lx->tokens;
}
