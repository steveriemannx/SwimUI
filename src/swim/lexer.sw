// lexer.sw -- the Swim lexer.
//
// Swim strings are UTF-8 byte buffers, so the lexer is byte-oriented:
//
//   * `peek()` returns a one-byte String ("" at end of input);
//   * `advance()` consumes one byte, and counts one column per UTF-8 code
//     point (continuation bytes 0x80..0xBF do not advance the column), so a
//     multi-byte character occupies one column;
//   * slices (`src[a..<b]`) are byte slices and therefore preserve the exact
//     source bytes.
//
// The directive prefix and the version test in `_check_version` need regular
// expressions, which Swim lacks, so both are hand-written scanners here.
// Unicode classification is an approximation as described in
// docs/bootstrap.md section 4.7.

import errors
import token

// Swift keywords (reserved words).  Contextual keywords are lexed as plain
// identifiers and matched by the parser when needed.
let KEYWORDS: [String] = [
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate",
    "func", "import", "init", "inout", "internal", "let", "open", "operator",
    "private", "precedencegroup", "protocol", "public", "rethrows", "static",
    "struct", "subscript", "typealias", "var", "break", "case", "catch",
    "continue", "default", "defer", "do", "else", "fallthrough", "for",
    "guard", "if", "in", "repeat", "return", "throw", "switch", "where",
    "while", "as", "Any", "false", "is", "nil", "super", "self",
    "Self", "throws", "true", "try", "async", "await",
]

// Compile-time conditional compilation flags.  ``SWIM`` is always defined;
// additional flags come from ``Swim run -D FLAG``.
var CONDITIONAL_DEFINES: [String] = ["SWIM"]

func set_defines(_ names: [String]) {
    CONDITIONAL_DEFINES.removeAll()
    CONDITIONAL_DEFINES.append("SWIM")
    for name in names {
        if !name.isEmpty {
            CONDITIONAL_DEFINES.append(name)
        }
    }
}

// Characters that make up a Swift operator token.  Note that ``.`` is *not*
// included: in Swift the dot is punctuation, and ``...`` / ``..<`` are handled
// specially (see Lexer.tokenize).
let OP_CHARS = "/=-+!*%<>&|^~?"

// ---------------------------------------------------------------------------
// ASCII helpers.  These take one-byte Strings (as returned by Lexer.peek) so
// the call sites can test a character's value directly.
// ---------------------------------------------------------------------------
func ascii_value(_ ch: String) -> Int {
    if ch.isEmpty {
        return -1
    }
    return Int(ch[0])
}

func is_ascii_digit(_ ch: String) -> Bool {
    let b = ascii_value(ch)
    return b >= 0x30 && b <= 0x39
}

func is_ascii_alpha(_ b: Int) -> Bool {
    return (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
}

func is_ascii_alnum(_ b: Int) -> Bool {
    return is_ascii_alpha(b) || (b >= 0x30 && b <= 0x39)
}

// `one_of` for a one-character `ch`: true when `ch` occurs in `chars`.  The
// empty string matches too: the lexer probes ``peek(1) in "/*"`` at end of
// input, and that comparison must succeed.
func one_of(_ ch: String, _ chars: String) -> Bool {
    if ch.isEmpty {
        return true
    }
    let b = ascii_value(ch)
    for c in chars {
        if Int(c) == b {
            return true
        }
    }
    return false
}

func is_ascii_whitespace_byte(_ b: Int) -> Bool {
    return b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
        || b == 0x0B || b == 0x0C
}

func is_ascii_whitespace(_ ch: String) -> Bool {
    return is_ascii_whitespace_byte(ascii_value(ch))
}

func has_prefix_at(_ s: String, _ pos: Int, _ prefix: String) -> Bool {
    if pos < 0 || pos + prefix.count > s.count {
        return false
    }
    if prefix.isEmpty {
        return true
    }
    var i = 0
    while i < prefix.count {
        if s[pos + i] != prefix[i] {
            return false
        }
        i += 1
    }
    return true
}

func char_at(_ s: String, _ i: Int) -> String {
    if i < 0 || i >= s.count {
        return ""
    }
    return String(s[i])
}

// Index of `needle` in `s` at or after `from` (-1 when absent); ASCII needle.
func index_of_from(_ s: String, _ from: Int, _ needle: String) -> Int {
    var i = from
    while i + needle.count <= s.count {
        if has_prefix_at(s, i, needle) {
            return i
        }
        i += 1
    }
    return -1
}

// Split `s` on a one-byte separator: empty fields are
// preserved (Swim's split(separator:) drops trailing empty fields).
func split_char(_ s: String, _ sep: Int) -> [String] {
    var out: [String] = []
    var start = 0
    var i = 0
    while i < s.count {
        if Int(s[i]) == sep {
            out.append(s[start..<i])
            start = i + 1
        }
        i += 1
    }
    out.append(s[start..<s.count])
    return out
}

// Length of `s` in code points, not bytes.
func char_len(_ s: String) -> Int {
    var n = 0
    var i = 0
    while i < s.count {
        let b = Int(s[i])
        if b < 0x80 {
            i += 1
        } else {
            let w = utf8_width(b)
            if i + w > s.count {
                i = s.count
            } else {
                i += w
            }
        }
        n += 1
    }
    return n
}

// `s[start:]` where `start` counts code points.
func slice_from_chars(_ s: String, _ start_chars: Int) -> String {
    var i = 0
    var n = 0
    while i < s.count && n < start_chars {
        let b = Int(s[i])
        if b < 0x80 {
            i += 1
        } else {
            let w = utf8_width(b)
            if i + w > s.count {
                i = s.count
            } else {
                i += w
            }
        }
        n += 1
    }
    return s[i..<s.count]
}

func lstrip_ws(_ s: String) -> String {
    var i = 0
    while i < s.count && is_ascii_whitespace_byte(Int(s[i])) {
        i += 1
    }
    return s[i..<s.count]
}

func strip_ws(_ s: String) -> String {
    var a = 0
    var b = s.count
    while a < b && is_ascii_whitespace_byte(Int(s[a])) {
        a += 1
    }
    while b > a && is_ascii_whitespace_byte(Int(s[b - 1])) {
        b -= 1
    }
    return s[a..<b]
}

// Strip every leading and trailing double quote from `s`.
func strip_quotes(_ s: String) -> String {
    var a = 0
    var b = s.count
    while a < b && s[a] == "\"" {
        a += 1
    }
    while b > a && s[b - 1] == "\"" {
        b -= 1
    }
    return s[a..<b]
}

func spaces(_ n: Int) -> String {
    var out = ""
    var i = 0
    while i < n {
        out = out + " "
        i += 1
    }
    return out
}

func count_char(_ s: String) -> Int {
    return s.count
}

func utf8_width(_ lead: Int) -> Int {
    if lead < 0x80 {
        return 1
    }
    if lead < 0xC0 {
        return 1 // invalid continuation byte; consume one byte
    }
    if lead < 0xE0 {
        return 2
    }
    if lead < 0xF0 {
        return 3
    }
    if lead < 0xF8 {
        return 4
    }
    return 1
}

// Decode one UTF-8 code point starting at a byte position.  Invalid input
// falls back to the raw byte value (only used for classification).
func utf8_decode_at(_ s: String, _ pos: Int) -> Int {
    if pos < 0 || pos >= s.count {
        return 0
    }
    let b0 = Int(s[pos])
    if b0 < 0x80 {
        return b0
    }
    let w = utf8_width(b0)
    if w == 1 || pos + w > s.count {
        return b0
    }
    var cp = 0
    if w == 2 {
        cp = b0 & 0x1F
    } else if w == 3 {
        cp = b0 & 0x0F
    } else {
        cp = b0 & 0x07
    }
    var i = 1
    while i < w {
        let b = Int(s[pos + i])
        cp = (cp << 6) | (b & 0x3F)
        i += 1
    }
    return cp
}

// Approximation of ``unicodedata.category(ch) in ("Sm", "So", "Sk")``.
// Covers the ranges listed in docs/bootstrap.md section 4.7 plus the common
// symbol blocks; extend as tests require.
func is_symbol_codepoint(_ cp: Int) -> Bool {
    if cp == 0x00A6 || cp == 0x00A9 || cp == 0x00AC || cp == 0x00AE {
        return true
    }
    if cp == 0x00B0 || cp == 0x00B1 || cp == 0x00D7 || cp == 0x00F7 {
        return true
    }
    if cp == 0x2044 {
        return true
    }
    if cp >= 0x2190 && cp <= 0x21FF {
        return true
    }
    if cp >= 0x2200 && cp <= 0x22FF {
        return true
    }
    if cp >= 0x2300 && cp <= 0x23FF {
        return true
    }
    if cp >= 0x2460 && cp <= 0x24FF {
        return true
    }
    if cp >= 0x2500 && cp <= 0x27BF {
        return true
    }
    if cp >= 0x2900 && cp <= 0x297F {
        return true
    }
    if cp >= 0x2A00 && cp <= 0x2AFF {
        return true
    }
    if cp >= 0x2B00 && cp <= 0x2BFF {
        return true
    }
    if cp >= 0x1F300 && cp <= 0x1FAFF {
        return true
    }
    return false
}

// Approximation of ``str.isalpha()`` for code points above ASCII.  The exact
// ranges are not needed by the corpus; they only have to keep letters inside
// identifiers and symbols out of them.
func is_letter_codepoint(_ cp: Int) -> Bool {
    if cp == 0x00AA || cp == 0x00B5 || cp == 0x00BA {
        return true
    }
    if cp >= 0x00C0 && cp <= 0x00D6 {
        return true
    }
    if cp >= 0x00D8 && cp <= 0x00F6 {
        return true
    }
    if cp >= 0x00F8 && cp <= 0x02C1 {
        return true
    }
    if cp >= 0x0370 && cp <= 0x0377 {
        return true
    }
    if cp >= 0x037A && cp <= 0x037D {
        return true
    }
    if cp >= 0x0386 && cp <= 0x03FF {
        return true
    }
    if cp >= 0x0400 && cp <= 0x052F {
        return true
    }
    if cp >= 0x0531 && cp <= 0x0587 {
        return true
    }
    if cp >= 0x0591 && cp <= 0x05F4 {
        return true
    }
    if cp >= 0x0610 && cp <= 0x06FF {
        return true
    }
    if cp >= 0x0710 && cp <= 0x07FF {
        return true
    }
    if cp >= 0x0900 && cp <= 0x0DFF {
        return true
    }
    if cp >= 0x0E00 && cp <= 0x0FFF {
        return true
    }
    if cp >= 0x1000 && cp <= 0x1FFF {
        return true
    }
    if cp >= 0x2C00 && cp <= 0x2DFF {
        return true
    }
    if cp >= 0x3040 && cp <= 0x30FF {
        return true
    }
    if cp >= 0x3100 && cp <= 0x318F {
        return true
    }
    if cp >= 0x3400 && cp <= 0x4DBF {
        return true
    }
    if cp >= 0x4E00 && cp <= 0x9FFF {
        return true
    }
    if cp >= 0xA000 && cp <= 0xA48F {
        return true
    }
    if cp >= 0xAC00 && cp <= 0xD7A3 {
        return true
    }
    if cp >= 0xF900 && cp <= 0xFAFF {
        return true
    }
    if cp >= 0xFB00 && cp <= 0xFB4F {
        return true
    }
    return false
}

// Approximation of ``str.isdigit()`` for code points above ASCII (only the
// common decimal-digit blocks; numeric literals themselves are ASCII).
func is_unicode_digit_codepoint(_ cp: Int) -> Bool {
    if cp >= 0x0660 && cp <= 0x0669 {
        return true
    }
    if cp >= 0x06F0 && cp <= 0x06F9 {
        return true
    }
    if cp >= 0x0966 && cp <= 0x096F {
        return true
    }
    if cp >= 0x09E6 && cp <= 0x09EF {
        return true
    }
    if cp >= 0x0A66 && cp <= 0x0A6F {
        return true
    }
    if cp >= 0x0AE6 && cp <= 0x0AEF {
        return true
    }
    if cp >= 0x0B66 && cp <= 0x0B6F {
        return true
    }
    if cp >= 0x0BE6 && cp <= 0x0BEF {
        return true
    }
    if cp >= 0x0C66 && cp <= 0x0C6F {
        return true
    }
    if cp >= 0x0CE6 && cp <= 0x0CEF {
        return true
    }
    if cp >= 0x0D66 && cp <= 0x0D6F {
        return true
    }
    if cp >= 0x0E50 && cp <= 0x0E59 {
        return true
    }
    if cp >= 0x0ED0 && cp <= 0x0ED9 {
        return true
    }
    if cp >= 0x0F20 && cp <= 0x0F29 {
        return true
    }
    if cp >= 0xFF10 && cp <= 0xFF19 {
        return true
    }
    if cp >= 0x1D7CE && cp <= 0x1D7FF {
        return true
    }
    return false
}

// Is one non-ASCII code point alphanumeric?
func is_ident_continue_codepoint(_ cp: Int) -> Bool {
    if is_symbol_codepoint(cp) {
        return false
    }
    return is_letter_codepoint(cp) || is_unicode_digit_codepoint(cp)
}

// Byte length of the code point starting at ``pos``.
func byte_width_at(_ s: String, _ pos: Int) -> Int {
    if pos < 0 || pos >= s.count {
        return 1
    }
    let b = Int(s[pos])
    if b < 0x80 {
        return 1
    }
    return utf8_width(b)
}

// Is the character at `pos` an operator character?  The ASCII operator set
// plus Unicode math/symbol characters.
func is_operator_char_at(_ s: String, _ pos: Int) -> Bool {
    if pos < 0 || pos >= s.count {
        return false
    }
    let b = Int(s[pos])
    if b < 0x80 {
        var i = 0
        while i < OP_CHARS.count {
            if Int(OP_CHARS[i]) == b {
                return true
            }
            i += 1
        }
        return false
    }
    let cp = utf8_decode_at(s, pos)
    return is_symbol_codepoint(cp)
}

// Identifier start at `pos`: a letter, ``_``, ``$`` or a backtick (the `_`,
// `$` and backtick cases are checked separately in tokenize).
func is_ident_start_at(_ s: String, _ pos: Int) -> Bool {
    if pos < 0 || pos >= s.count {
        return false
    }
    let b = Int(s[pos])
    if b < 0x80 {
        return b == 0x5F || is_ascii_alpha(b)
    }
    let cp = utf8_decode_at(s, pos)
    if is_symbol_codepoint(cp) {
        return false
    }
    return is_letter_codepoint(cp)
}

// Identifier continuation: ``_`` or an alphanumeric character.  For
// non-ASCII code points the range tables above apply (an approximation
// of Unicode letter/digit categories; docs/bootstrap.md section 4.7).
func is_ident_continue_at(_ s: String, _ pos: Int) -> Bool {
    if pos < 0 || pos >= s.count {
        return false
    }
    let b = Int(s[pos])
    if b < 0x80 {
        return b == 0x5F || is_ascii_alnum(b)
    }
    let cp = utf8_decode_at(s, pos)
    return is_ident_continue_codepoint(cp)
}

// A regex-style word character, for the ``\b`` in _DIRECTIVE_RE.
func is_word_char_at(_ s: String, _ i: Int) -> Bool {
    if i < 0 || i >= s.count {
        return false
    }
    let b = Int(s[i])
    if b < 0x80 {
        return b == 0x5F || is_ascii_alnum(b)
    }
    let cp = utf8_decode_at(s, i)
    return is_ident_continue_codepoint(cp)
}

func hex_digit_value(_ b: Int) -> Int {
    if b >= 0x30 && b <= 0x39 {
        return b - 0x30
    }
    if b >= 0x41 && b <= 0x46 {
        return b - 0x37
    }
    if b >= 0x61 && b <= 0x66 {
        return b - 0x57
    }
    return -1
}

func hex_char_upper(_ n: Int) -> String {
    if n < 10 {
        return String(Character(0x30 + n))
    }
    return String(Character(0x37 + n))
}

func hex_char_lower(_ n: Int) -> String {
    if n < 10 {
        return String(Character(0x30 + n))
    }
    return String(Character(0x57 + n))
}

// Parse the base-16 integer in a ``\u{...}`` body.  Returns -1 when the
// text is not a valid non-negative hex integer.
func parse_hex_int(_ s: String) -> Int {
    let t = strip_ws(s)
    if t.isEmpty {
        return -1
    }
    var i = 0
    var neg = false
    if t[0] == "+" {
        i = 1
    } else if t[0] == "-" {
        neg = true
        i = 1
    }
    // An explicit ``0x``/``0X`` prefix is accepted too.
    if i + 1 < t.count {
        let c0 = Int(t[i])
        let c1 = Int(t[i + 1])
        if c0 == 0x30 && (c1 == 0x78 || c1 == 0x58) {
            i += 2
        }
    }
    var value = 0
    var digits = 0
    var last_underscore = false
    while i < t.count {
        let b = Int(t[i])
        if b == 0x5F {
            if digits == 0 || last_underscore {
                return -1
            }
            last_underscore = true
        } else {
            let d = hex_digit_value(b)
            if d < 0 {
                return -1
            }
            value = value * 16 + d
            digits += 1
            last_underscore = false
        }
        i += 1
    }
    if digits == 0 || last_underscore {
        return -1
    }
    if neg {
        return -1
    }
    return value
}

// Encode one code point as UTF-8 bytes.  (Swim has no UnicodeScalar type;
// Character(Int) constructs a one-byte Character.)
func encode_utf8(_ cp: Int) -> String {
    if cp < 0 {
        return ""
    }
    if cp <= 0x7F {
        return String(Character(cp))
    }
    if cp <= 0x7FF {
        return String(Character(0xC0 | (cp >> 6)))
            + String(Character(0x80 | (cp & 0x3F)))
    }
    if cp <= 0xFFFF {
        return String(Character(0xE0 | (cp >> 12)))
            + String(Character(0x80 | ((cp >> 6) & 0x3F)))
            + String(Character(0x80 | (cp & 0x3F)))
    }
    if cp <= 0x10FFFF {
        return String(Character(0xF0 | (cp >> 18)))
            + String(Character(0x80 | ((cp >> 12) & 0x3F)))
            + String(Character(0x80 | ((cp >> 6) & 0x3F)))
            + String(Character(0x80 | (cp & 0x3F)))
    }
    return ""
}

// Repr-style rendering of one source character, used by "unexpected
// character".  Best effort: diagnostics text equality is not required by the
// milestone; printable ASCII and newline/tab are rendered conventionally.
func py_repr_char(_ ch: String) -> String {
    if ch.isEmpty {
        return "''"
    }
    if ch == "\\" {
        return "'\\\\'"
    }
    if ch == "'" {
        return "\"'\""
    }
    let b = ascii_value(ch)
    if b == 0x09 {
        return "'\\t'"
    }
    if b == 0x0A {
        return "'\\n'"
    }
    if b == 0x0D {
        return "'\\r'"
    }
    if b >= 0x20 && b <= 0x7E {
        return "'" + ch + "'"
    }
    if b >= 0x80 {
        // A multi-byte code point: the caller passes all of its bytes.
        return "'" + ch + "'"
    }
    return "'\\x" + hex_char_lower((b >> 4) & 0xF) + hex_char_lower(b & 0xF) + "'"
}

func is_keyword(_ name: String) -> Bool {
    return KEYWORDS.contains(name)
}

// ---------------------------------------------------------------------------
// Conditional compilation (#if / #elseif / #else / #endif / #error)
// ---------------------------------------------------------------------------

// A malformed condition must make `evaluate` return false instead of throwing.
// The lexer cannot use do/catch here:
// Stage 0's exception frames are stale once a `do`/`catch` block has been left,
// so a later throw from `preprocess` (e.g. "#if without #endif") would jump
// into a dead frame and crash.  A `failed` flag reproduces the swallowed-error
// behaviour without entering a try frame.
class ConditionParser {
    var text: String
    var pos: Int
    var failed: Bool

    init(text: String) {
        self.text = text
        self.pos = 0
        self.failed = false
    }

    func fail() {
        self.failed = true
    }

    func evaluate() -> Bool {
        let value = self._or()
        self._skip_ws()
        if self.failed {
            return false
        }
        if self.pos < self.text.count {
            return false
        }
        return value
    }

    func _skip_ws() {
        while self.pos < self.text.count {
            if is_ascii_whitespace_byte(Int(self.text[self.pos])) {
                self.pos += 1
            } else {
                return
            }
        }
    }

    func _match(_ token: String) -> Bool {
        if self.failed {
            return false
        }
        self._skip_ws()
        if has_prefix_at(self.text, self.pos, token) {
            self.pos += token.count
            return true
        }
        return false
    }

    func _or() -> Bool {
        var value = self._and()
        if self.failed {
            return false
        }
        while self._match("||") {
            let rhs = self._and()
            if self.failed {
                return false
            }
            value = value || rhs
        }
        return value
    }

    func _and() -> Bool {
        var value = self._unary()
        if self.failed {
            return false
        }
        while self._match("&&") {
            let rhs = self._unary()
            if self.failed {
                return false
            }
            value = value && rhs
        }
        return value
    }

    func _unary() -> Bool {
        if self.failed {
            return false
        }
        if self._match("!") {
            return !self._unary()
        }
        if self._match("(") {
            let value = self._or()
            if self.failed {
                return false
            }
            if !self._match(")") {
                self.fail()
                return false
            }
            return value
        }
        return self._primary()
    }

    func _read_ident() -> String {
        self._skip_ws()
        let start = self.pos
        while self.pos < self.text.count {
            if is_ident_continue_at(self.text, self.pos) {
                self.pos += byte_width_at(self.text, self.pos)
            } else {
                break
            }
        }
        if start == self.pos {
            self.fail()
            return ""
        }
        return self.text[start..<self.pos]
    }

    func _read_args() -> String {
        if !self._match("(") {
            self.fail()
            return ""
        }
        var depth = 1
        let start = self.pos
        while self.pos < self.text.count {
            let ch = String(self.text[self.pos])
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    let args = self.text[start..<self.pos]
                    self.pos += 1
                    return args
                }
            }
            self.pos += 1
        }
        self.fail()
        return ""
    }

    func _primary() -> Bool {
        let name = self._read_ident()
        if self.failed {
            return false
        }
        self._skip_ws()
        if name == "true" || name == "false" {
            return name == "true"
        }
        if self.pos < self.text.count && String(self.text[self.pos]) == "(" {
            let args = strip_ws(self._read_args())
            if self.failed {
                return false
            }
            if name == "os" {
                return _platform_os() == strip_ws(args)
            }
            if name == "arch" {
                return _platform_arch() == strip_ws(args)
            }
            if name == "canImport" {
                return can_import(args)
            }
            if name == "targetEnvironment" {
                return strip_ws(args) == "simulator" && false
            }
            if name == "swift" || name == "compiler" {
                return _check_version(args)
            }
            return false
        }
        return is_conditional_defined(name)
    }
}

// Top-level accessor: see the note on tokenKindIdent() in token.sw (Stage 0
// resolves module globals inside class methods as fields on self).
func is_conditional_defined(_ name: String) -> Bool {
    return CONDITIONAL_DEFINES.contains(name)
}

func can_import(_ name: String) -> Bool {
    if name == "Foundation" || name == "Swift" || name == "Dispatch" {
        return true
    }
    if name == "Darwin" || name == "Glibc" || name == "ObjectiveC" {
        return true
    }
    return name == "Math" || name == "swimrt"
}

func _platform_os() -> String {
    let system = hostOS()
    if system == "Darwin" {
        return "macOS"
    }
    if system == "Linux" {
        return "Linux"
    }
    if system == "Windows" {
        return "Windows"
    }
    return system
}

func _platform_arch() -> String {
    let machine = hostArch().lowercased()
    if machine == "arm64" || machine == "aarch64" {
        return "arm64"
    }
    if machine == "x86_64" || machine == "amd64" {
        return "x86_64"
    }
    return machine
}

// Lexicographic comparison of two [Int] sequences: -1, 0 or 1.
func compare_int_lists(_ a: [Int], _ b: [Int]) -> Int {
    var i = 0
    while i < a.count && i < b.count {
        if a[i] > b[i] {
            return 1
        }
        if a[i] < b[i] {
            return -1
        }
        i += 1
    }
    if a.count > b.count {
        return 1
    }
    if a.count < b.count {
        return -1
    }
    return 0
}

// The `args` text must match
//   \s*(>=|<=|>|<|==)?\s*([\d.]+)\s*$
// then split the number on "." and compare with the (5, 9, 0) language
// compatibility version.
func _check_version(_ args: String) -> Bool {
    let n = args.count
    var i = 0
    while i < n && is_ascii_whitespace_byte(Int(args[i])) {
        i += 1
    }
    var op = ">="
    if has_prefix_at(args, i, ">=") {
        op = ">="
        i += 2
    } else if has_prefix_at(args, i, "<=") {
        op = "<="
        i += 2
    } else if has_prefix_at(args, i, ">") {
        op = ">"
        i += 1
    } else if has_prefix_at(args, i, "<") {
        op = "<"
        i += 1
    } else if has_prefix_at(args, i, "==") {
        op = "=="
        i += 2
    }
    while i < n && is_ascii_whitespace_byte(Int(args[i])) {
        i += 1
    }
    let number_start = i
    while i < n {
        let b = Int(args[i])
        if (b >= 0x30 && b <= 0x39) || b == 0x2E {
            i += 1
        } else {
            break
        }
    }
    if i == number_start {
        return false
    }
    let number = args[number_start..<i]
    while i < n && is_ascii_whitespace_byte(Int(args[i])) {
        i += 1
    }
    if i < n {
        return false
    }
    var wanted: [Int] = []
    for part in split_char(number, 0x2E) {
        if part.isEmpty {
            return false
        }
        var value = 0
        for ch in part {
            let b = Int(ch)
            if b < 0x30 || b > 0x39 {
                return false
            }
            value = value * 10 + (b - 0x30)
        }
        wanted.append(value)
    }
    let current: [Int] = [5, 9, 0]
    while wanted.count < current.count {
        wanted.append(0)
    }
    let relation = compare_int_lists(current, wanted)
    if op == ">=" {
        return relation >= 0
    }
    if op == "<=" {
        return relation <= 0
    }
    if op == ">" {
        return relation > 0
    }
    if op == "<" {
        return relation < 0
    }
    return relation == 0 // "=="
}

// Replace ``#available(...)`` / ``#unavailable(...)`` with a boolean while
// preserving the character length of the line.
func _replace_availability(_ text: String) -> String {
    var out: [String] = []
    var i = 0
    let n = text.count
    while i < n {
        let ch = String(text[i])
        if ch == "\"" {
            out.append(ch)
            i += 1
            while i < n {
                out.append(String(text[i]))
                if text[i] == "\\" && i + 1 < n {
                    out.append(String(text[i + 1]))
                    i += 2
                    continue
                }
                if text[i] == "\"" {
                    i += 1
                    break
                }
                i += 1
            }
            continue
        }
        if has_prefix_at(text, i, "#available")
            || has_prefix_at(text, i, "#unavailable") {
            var keyword = "#available"
            if has_prefix_at(text, i, "#unavailable") {
                keyword = "#unavailable"
            }
            let j = index_of_from(text, i + keyword.count, "(")
            if j == -1 {
                out.append(ch)
                i += 1
                continue
            }
            var depth = 0
            var k = j
            while k < n {
                if text[k] == "(" {
                    depth += 1
                } else if text[k] == ")" {
                    depth -= 1
                    if depth == 0 {
                        break
                    }
                }
                k += 1
            }
            var end = n
            if k < n {
                end = k + 1
            }
            var value = "true"
            if keyword == "#unavailable" {
                value = "false"
            }
            let span_length = char_len(text[i..<end])
            var pad = span_length - value.count
            if pad < 0 {
                pad = 0
            }
            out.append(value + spaces(pad))
            i = end
            continue
        }
        out.append(ch)
        i += 1
    }
    return out.joined(separator: "")
}

// Public spelling of `_replace_availability` (kept with the
// underscore above for symmetry).
func replace_availability(_ text: String) -> String {
    return _replace_availability(text)
}

// Hand-written equivalent of
//   re.compile(r"^#(if|elseif|else|endif|error|warning)\b(.*)$").match(s)
// Returns ("", "") when the line is not a directive.
func match_directive(_ s: String) -> (String, String) {
    if !has_prefix_at(s, 0, "#") {
        return ("", "")
    }
    let names: [String] = ["if", "elseif", "else", "endif", "error", "warning"]
    for name in names {
        if has_prefix_at(s, 1, name) {
            let end = 1 + name.count
            if !is_word_char_at(s, end) {
                return (name, s[end..<s.count])
            }
        }
    }
    return ("", "")
}

class CondState {
    var parent_active: Bool
    var taken: Bool
    var current: Bool

    init(parent_active: Bool, taken: Bool, current: Bool) {
        self.parent_active = parent_active
        self.taken = taken
        self.current = current
    }
}

// Evaluate conditional compilation, preserving line numbers exactly.
func preprocess(_ src: String, _ filename: String = "<input>") throws -> String {
    let lines = split_char(src, 0x0A)
    let line_count = lines.count
    var out: [String] = []
    var stack: [CondState] = []
    var active = true
    var index = 0
    for line in lines {
        let stripped = lstrip_ws(line)
        let (keyword, rest) = match_directive(stripped)
        if !keyword.isEmpty {
            if keyword == "if" {
                if !active {
                    stack.append(CondState(parent_active: false, taken: false,
                                           current: false))
                    out.append("")
                    index += 1
                    continue
                }
                let cond = ConditionParser(text: rest).evaluate()
                let state = CondState(parent_active: active, taken: cond,
                                      current: active && cond)
                active = state.current
                stack.append(state)
            } else if keyword == "elseif" {
                if stack.isEmpty {
                    throw CompileError(message: "#elseif without #if",
                                       filename: filename, line: index + 1,
                                       col: -1)
                }
                let state = stack[stack.count - 1]
                if !state.parent_active {
                    state.current = false
                    active = false
                } else {
                    var cond = false
                    if !state.taken {
                        cond = ConditionParser(text: rest).evaluate()
                    }
                    active = cond
                    if cond {
                        state.taken = true
                    }
                    state.current = active
                }
            } else if keyword == "else" {
                if stack.isEmpty {
                    throw CompileError(message: "#else without #if",
                                       filename: filename, line: index + 1,
                                       col: -1)
                }
                let state = stack[stack.count - 1]
                active = state.parent_active && !state.taken
                state.taken = true
                state.current = active
            } else if keyword == "endif" {
                if stack.isEmpty {
                    throw CompileError(message: "#endif without #if",
                                       filename: filename, line: index + 1,
                                       col: -1)
                }
                let state = stack[stack.count - 1]
                stack.removeLast()
                active = state.parent_active
            } else if keyword == "error" || keyword == "warning" {
                if active && keyword == "error" {
                    let message = strip_quotes(strip_ws(rest))
                    throw CompileError(message: "#error: " + message,
                                       filename: filename, line: index + 1,
                                       col: -1)
                }
            }
            out.append("")
            index += 1
            continue
        }
        if !active {
            out.append("")
        } else {
            out.append(_replace_availability(line))
        }
        index += 1
    }
    if !stack.isEmpty {
        throw CompileError(message: "#if without #endif", filename: filename,
                           line: line_count, col: -1)
    }
    return out.joined(separator: "\n")
}

// ---------------------------------------------------------------------------
// Lexer
// ---------------------------------------------------------------------------
class Lexer {
    var src: String
    var filename: String
    var pos: Int
    var line: Int
    var col: Int
    var tokens: [Token]

    init(src: String, filename: String = "<input>") {
        self.src = src
        self.filename = filename
        self.pos = 0
        self.line = 1
        self.col = 1
        self.tokens = []
    }

    // ---------------------------------------------------------------- utils
    func error(_ msg: String, _ line: Int? = nil, _ col: Int? = nil) throws {
        let l = line ?? self.line
        let c = col ?? self.col
        throw CompileError(message: msg, filename: self.filename,
                           line: l, col: c)
    }

    func peek(_ off: Int = 0) -> String {
        let i = self.pos + off
        if i < self.src.count {
            return String(self.src[i])
        }
        return ""
    }

    func advance() -> String {
        let ch = String(self.src[self.pos])
        self.pos += 1
        if ch == "\n" {
            self.line += 1
            self.col = 1
        } else {
            // Count one column per code point: continuation bytes of a
            // multi-byte UTF-8 sequence do not move the column.
            let b = ascii_value(ch)
            if b < 0x80 || b >= 0xC0 {
                self.col += 1
            }
        }
        return ch
    }

    func skip_whitespace() throws {
        while self.pos < self.src.count {
            let ch = self.peek()
            if is_ascii_whitespace_byte(ascii_value(ch)) {
                self.advance()
            } else if ch == "/" && self.peek(1) == "/" {
                while self.pos < self.src.count && self.peek() != "\n" {
                    self.advance()
                }
            } else if ch == "/" && self.peek(1) == "*" {
                let start_line = self.line
                let start_col = self.col
                self.advance()
                self.advance()
                var depth = 1
                while self.pos < self.src.count && depth > 0 {
                    if self.peek() == "/" && self.peek(1) == "*" {
                        self.advance()
                        self.advance()
                        depth += 1
                    } else if self.peek() == "*" && self.peek(1) == "/" {
                        self.advance()
                        self.advance()
                        depth -= 1
                    } else {
                        self.advance()
                    }
                }
                if depth > 0 {
                    self.error("unterminated block comment", start_line,
                               start_col)
                }
            } else {
                return
            }
        }
    }

    // ----------------------------------------------------------------- main
    func tokenize() throws -> [Token] {
        while self.pos < self.src.count {
            self.skip_whitespace()
            if self.pos >= self.src.count {
                break
            }
            let line = self.line
            let col = self.col
            let ch = self.peek()

            if ch == "\"" {
                self.lex_string()
                continue
            }
            if is_ascii_digit(ch) {
                self.lex_number()
                continue
            }
            if ch == "_" || ch == "$" || ch == "`"
                || is_ident_start_at(self.src, self.pos) {
                self.lex_ident()
                continue
            }
            if is_operator_char_at(self.src, self.pos) {
                self.lex_operator()
                continue
            }
            if ch == "." {
                // ``...`` and ``..<`` are range operators, otherwise
                // punctuation.
                if self.peek(1) == "." && self.peek(2) == "." {
                    self.advance()
                    self.advance()
                    self.advance()
                    self.tokens.append(Token(kind: tokenKindOp(), value: "...",
                                             line: line, col: col, parts: []))
                } else if self.peek(1) == "." && self.peek(2) == "<" {
                    self.advance()
                    self.advance()
                    self.advance()
                    self.tokens.append(Token(kind: tokenKindOp(), value: "..<",
                                             line: line, col: col, parts: []))
                } else {
                    self.advance()
                    self.tokens.append(Token(kind: tokenKindPunct(), value: ".",
                                             line: line, col: col, parts: []))
                }
                continue
            }
            if one_of(ch, "(){}[],:;@#\\") {
                self.advance()
                self.tokens.append(Token(kind: tokenKindPunct(), value: ch,
                                         line: line, col: col, parts: []))
                continue
            }
            // Probe the size of the unexpected code point so the diagnostic
            // shows the whole character.
            let b = ascii_value(ch)
            var width = 1
            if b >= 0x80 {
                width = utf8_width(b)
            }
            var display = ""
            var k = 0
            while k < width && self.pos + k < self.src.count {
                display = display + String(self.src[self.pos + k])
                k += 1
            }
            self.error("unexpected character " + py_repr_char(display))
        }

        self.tokens.append(Token(kind: tokenKindEOF(), value: "", line: self.line,
                                 col: self.col, parts: []))
        return self.tokens
    }

    // ---------------------------------------------------------------- pieces
    func lex_ident() throws {
        let line = self.line
        let col = self.col
        if self.peek() == "`" {
            self.advance()
            let start = self.pos
            while self.pos < self.src.count && self.src[self.pos] != "`" {
                self.advance()
            }
            if self.pos >= self.src.count {
                self.error("unterminated backtick identifier")
            }
            let name = self.src[start..<self.pos]
            self.advance() // closing backtick
            self.tokens.append(Token(kind: tokenKindIdent(), value: name, line: line,
                                     col: col, parts: []))
            return
        }
        if self.peek() == "$" {
            // implicit closure parameter: $0, $1, ...
            self.advance()
            let start = self.pos
            while self.pos < self.src.count && is_ascii_digit(self.peek()) {
                self.advance()
            }
            if start == self.pos {
                self.error("expected digit after '$'")
            }
            self.tokens.append(Token(kind: tokenKindIdent(),
                                     value: "$" + self.src[start..<self.pos],
                                     line: line, col: col, parts: []))
            return
        }
        let start = self.pos
        while self.pos < self.src.count {
            if is_ident_continue_at(self.src, self.pos) {
                let width = byte_width_at(self.src, self.pos)
                var k = 0
                while k < width {
                    self.advance()
                    k += 1
                }
            } else {
                break
            }
        }
        let name = self.src[start..<self.pos]
        var kind = tokenKindIdent()
        if is_keyword(name) {
            kind = tokenKindKeyword()
        }
        self.tokens.append(Token(kind: kind, value: name, line: line, col: col,
                                 parts: []))
    }

    func lex_operator() throws {
        let line = self.line
        let col = self.col
        let start = self.pos
        while self.pos < self.src.count
            && is_operator_char_at(self.src, self.pos) {
            // do not swallow a comment starter
            if self.src[self.pos] == "/" && one_of(self.peek(1), "/*") {
                if self.pos == start {
                    self.error("unexpected '/'")
                }
                break
            }
            let b = Int(self.src[self.pos])
            var width = 1
            if b >= 0x80 {
                width = utf8_width(b)
            }
            var k = 0
            while k < width {
                self.advance()
                k += 1
            }
        }
        self.tokens.append(Token(kind: tokenKindOp(),
                                 value: self.src[start..<self.pos],
                                 line: line, col: col, parts: []))
    }

    func lex_number() throws {
        let line = self.line
        let col = self.col
        let start = self.pos
        if self.peek() == "0" && one_of(self.peek(1), "xXbBoO") {
            self.advance()
            if self.pos < self.src.count {
                self.advance()
            }
            while self.pos < self.src.count
                && is_ident_continue_at(self.src, self.pos) {
                let width = byte_width_at(self.src, self.pos)
                var k = 0
                while k < width {
                    self.advance()
                    k += 1
                }
            }
            self.tokens.append(Token(kind: tokenKindNumber(),
                                     value: self.src[start..<self.pos],
                                     line: line, col: col, parts: []))
            return
        }
        while self.pos < self.src.count
            && (is_ascii_digit(self.peek()) || self.peek() == "_") {
            self.advance()
        }
        if self.peek() == "." && is_ascii_digit(self.peek(1)) {
            self.advance()
            while self.pos < self.src.count
                && (is_ascii_digit(self.peek()) || self.peek() == "_") {
                self.advance()
            }
        }
        if one_of(self.peek(), "eE") {
            let nxt = self.peek(1)
            if is_ascii_digit(nxt)
                || (one_of(nxt, "+-") && is_ascii_digit(self.peek(2))) {
                self.advance()
                if !self.peek().isEmpty && one_of(self.peek(), "+-") {
                    self.advance()
                }
                while self.pos < self.src.count && is_ascii_digit(self.peek()) {
                    self.advance()
                }
            }
        }
        self.tokens.append(Token(kind: tokenKindNumber(),
                                 value: self.src[start..<self.pos],
                                 line: line, col: col, parts: []))
    }

    // ---------------------------------------------------------------- strings
    func lex_string() throws {
        let line = self.line
        let col = self.col
        var multiline = false
        if self.peek(1) == "\"" && self.peek(2) == "\"" {
            multiline = true
            self.advance()
            self.advance()
            self.advance()
        } else {
            self.advance()
        }

        var parts: [StringPart] = []
        var buf = ""

        while true {
            if self.pos >= self.src.count {
                self.error("unterminated string literal", line, col)
            }
            let ch = self.peek()

            if ch == "\"" {
                if multiline {
                    if self.peek(1) == "\"" && self.peek(2) == "\"" {
                        self.advance()
                        self.advance()
                        self.advance()
                        break
                    }
                    buf = buf + self.advance()
                    continue
                }
                self.advance()
                break
            }

            if ch == "\\" {
                let nxt = self.peek(1)
                if nxt == "(" {
                    if !buf.isEmpty {
                        parts.append(StringPart(kind: "text", text: buf,
                                                line: 0, col: 0))
                        buf = ""
                    }
                    self.advance() // backslash
                    self.advance() // opening paren
                    let (expr_src, expr_line, expr_col) = self.scan_interpolation()
                    parts.append(StringPart(kind: "expr", text: expr_src,
                                            line: expr_line, col: expr_col))
                    continue
                }
                self.advance() // backslash
                var esc = ""
                if self.pos < self.src.count {
                    esc = self.advance()
                    // `advance()` consumes one byte, but an escape character
                    // is a whole code point, so keep its trailing bytes for the
                    // diagnostic message.
                    let esc_byte = ascii_value(esc)
                    if esc_byte >= 0x80 {
                        let width = utf8_width(esc_byte)
                        var k = 1
                        while k < width && self.pos < self.src.count {
                            esc = esc + self.advance()
                            k += 1
                        }
                    }
                }
                if esc == "n" {
                    buf = buf + "\n"
                } else if esc == "t" {
                    buf = buf + "\t"
                } else if esc == "r" {
                    buf = buf + "\r"
                } else if esc == "0" {
                    buf = buf + String(Character(0))
                } else if esc == "\\" {
                    buf = buf + "\\"
                } else if esc == "\"" {
                    buf = buf + "\""
                } else if esc == "'" {
                    buf = buf + "'"
                } else if esc == "u" {
                    // \u{1F600}
                    if self.peek() != "{" {
                        self.error("expected '{' after \\u")
                    }
                    self.advance()
                    var hexs = ""
                    while self.pos < self.src.count && self.peek() != "}" {
                        hexs = hexs + self.advance()
                    }
                    if self.pos >= self.src.count {
                        self.error("unterminated \\u escape")
                    }
                    self.advance()
                    let cp = parse_hex_int(hexs)
                    if cp < 0 || cp > 0x10FFFF {
                        self.error("invalid unicode escape")
                    }
                    buf = buf + encode_utf8(cp)
                } else if multiline && esc == "\n" {
                    // line continuation inside a multiline string
                } else {
                    self.error("invalid escape sequence '\\" + esc + "'")
                }
                continue
            }

            buf = buf + self.advance()
        }

        if !buf.isEmpty {
            parts.append(StringPart(kind: "text", text: buf, line: 0, col: 0))
            buf = ""
        }

        if multiline {
            parts = self.dedent_multiline(parts, line, col)
        }

        self.tokens.append(Token(kind: tokenKindString(), value: "", line: line,
                                 col: col, parts: parts))
    }

    func scan_interpolation() throws -> (String, Int, Int) {
        // Scan the balanced ``( ... )`` body of a string interpolation.
        var depth = 1
        let start = self.pos
        let start_line = self.line
        let start_col = self.col
        while self.pos < self.src.count {
            let ch = self.peek()
            if ch == "(" {
                depth += 1
                self.advance()
            } else if ch == ")" {
                depth -= 1
                self.advance()
                if depth == 0 {
                    return (self.src[start..<self.pos - 1], start_line,
                            start_col)
                }
            } else if ch == "\"" {
                // nested string literal: skip it (interpolation aware)
                self.skip_string_in_interpolation()
            } else {
                self.advance()
            }
        }
        self.error("unterminated string interpolation", start_line, start_col)
        return ("", 0, 0)
    }

    func skip_string_in_interpolation() throws {
        let multiline = self.peek(1) == "\"" && self.peek(2) == "\""
        var quotes = 1
        if multiline {
            quotes = 3
        }
        var q = 0
        while q < quotes {
            self.advance()
            q += 1
        }
        while self.pos < self.src.count {
            let ch = self.peek()
            if ch == "\\" {
                self.advance()
                if self.pos < self.src.count && self.peek() == "(" {
                    self.advance()
                    self.scan_interpolation()
                } else if self.pos < self.src.count {
                    self.advance()
                }
                continue
            }
            if ch == "\"" {
                if multiline {
                    if self.peek(1) == "\"" && self.peek(2) == "\"" {
                        self.advance()
                        self.advance()
                        self.advance()
                        return
                    }
                    self.advance()
                } else {
                    self.advance()
                    return
                }
            } else {
                self.advance()
            }
        }
        self.error("unterminated string literal in interpolation")
    }

    func dedent_multiline(_ parts: [StringPart], _ line: Int,
                          _ col: Int) -> [StringPart] {
        // Approximate Swift's multiline string indentation stripping.
        if parts.isEmpty {
            return parts
        }
        var text = ""
        for p in parts {
            if p.kind == "text" {
                text = text + p.text
            }
        }
        var lines = split_char(text, 0x0A)
        if !lines.isEmpty && strip_ws(lines[0]).isEmpty {
            lines.removeFirst()
        }
        if !lines.isEmpty && strip_ws(lines[lines.count - 1]).isEmpty {
            lines.removeLast()
        }
        var indent = 0
        var found = false
        for ln in lines {
            if !strip_ws(ln).isEmpty {
                let width = leading_indent_width(ln)
                if !found {
                    indent = width
                    found = true
                } else if width < indent {
                    indent = width
                }
            }
        }
        var dedented: [String] = []
        for ln in lines {
            if char_len(ln) >= indent {
                dedented.append(slice_from_chars(ln, indent))
            } else {
                dedented.append(ln)
            }
        }
        let joined = dedented.joined(separator: "\n")
        // Rebuilding the parts loses fine-grained interleaving with
        // interpolations, so only do it when there are no interpolations.
        var all_text = true
        for p in parts {
            if p.kind != "text" {
                all_text = false
            }
        }
        if all_text {
            return [StringPart(kind: "text", text: joined, line: 0, col: 0)]
        }
        // With interpolations do a simpler cleanup: strip leading newline.
        var out: [StringPart] = []
        var first = true
        for p in parts {
            if p.kind == "text" {
                var t = p.text
                if first && has_prefix_at(t, 0, "\n") {
                    t = t[1..<t.count]
                }
                // dedent each line by ``indent``
                var tlines = split_char(t, 0x0A)
                var dlines: [String] = []
                for tl in tlines {
                    if char_len(tl) >= indent {
                        dlines.append(slice_from_chars(tl, indent))
                    } else {
                        dlines.append(tl)
                    }
                }
                t = dlines.joined(separator: "\n")
                out.append(StringPart(kind: "text", text: t, line: 0, col: 0))
            } else {
                out.append(p)
            }
            first = false
        }
        return out
    }
}

func leading_indent_width(_ ln: String) -> Int {
    var i = 0
    while i < ln.count {
        let b = Int(ln[i])
        if b == 0x20 || b == 0x09 {
            i += 1
        } else {
            break
        }
    }
    return i
}

// Module-level ``tokenize(src, filename)`` helper.
func tokenize(_ src: String, _ filename: String = "<input>") throws -> [Token] {
    let pre = preprocess(src, filename)
    return Lexer(src: pre, filename: filename).tokenize()
}
