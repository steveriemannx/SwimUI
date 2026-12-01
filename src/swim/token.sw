// token.sw -- the token model shared by the lexer, parser and AST passes.
//
// Byte-oriented note: a Swim String is a byte buffer.  `value`/`text` hold the
// exact source bytes of the token text, so non-ASCII source text is preserved
// as its UTF-8 encoding (and the canonical dump escapes those bytes
// unambiguously).

let TOK_IDENT = "ident"
let TOK_KEYWORD = "keyword"
let TOK_NUMBER = "number"
let TOK_STRING = "string"
let TOK_OP = "op"
let TOK_PUNCT = "punct"
let TOK_EOF = "eof"

// Stage 0 (the C seed) resolves a module-global reference inside a
// *class method* as a member access on `self`, which yields nil.  These
// top-level accessors keep the constants above as the single source of truth
// while letting methods (Lexer.tokenize and friends) read them safely.
func tokenKindIdent() -> String {
    return TOK_IDENT
}

func tokenKindKeyword() -> String {
    return TOK_KEYWORD
}

func tokenKindNumber() -> String {
    return TOK_NUMBER
}

func tokenKindString() -> String {
    return TOK_STRING
}

func tokenKindOp() -> String {
    return TOK_OP
}

func tokenKindPunct() -> String {
    return TOK_PUNCT
}

func tokenKindEOF() -> String {
    return TOK_EOF
}

// One piece of a string literal.  A small class keeps the fields named rather
// than packing them into a tuple.
// `line`/`col` are only meaningful for "expr" parts (0 for "text").
class StringPart {
    var kind: String
    var text: String
    var line: Int
    var col: Int

    init(kind: String, text: String, line: Int, col: Int) {
        self.kind = kind
        self.text = text
        self.line = line
        self.col = col
    }
}

// `Token(kind, value, line, col, parts)`.
// `value` is "" for string literals and for EOF (the empty string, which no
// keyword or identifier token has, is the canonical "absent" representation).
class Token {
    var kind: String
    var value: String
    var line: Int
    var col: Int
    var parts: [StringPart]

    init(kind: String, value: String, line: Int, col: Int, parts: [StringPart]) {
        self.kind = kind
        self.value = value
        self.line = line
        self.col = col
        self.parts = parts
    }

    // `is_kind` tests the kind only -- there is no method overloading by arity
    // in Swim, so the value test is a separate function below.
    func is_kind(_ kind: String) -> Bool {
        return self.kind == kind
    }
}

// `tokenIs` with a nil `value` (represented by the empty string, which no
// keyword/identifier token has) means "any value".
func tokenIs(_ tok: Token, _ kind: String) -> Bool {
    return tok.kind == kind
}

func tokenIs(_ tok: Token, _ kind: String, _ value: String) -> Bool {
    return tok.kind == kind && tok.value == value
}

func tokenIsPunct(_ tok: Token, _ value: String) -> Bool {
    return tok.kind == TOK_PUNCT && tok.value == value
}

func tokenIsOp(_ tok: Token, _ value: String) -> Bool {
    return tok.kind == TOK_OP && tok.value == value
}

func tokenIsKeyword(_ tok: Token, _ value: String) -> Bool {
    return tok.kind == TOK_KEYWORD && tok.value == value
}

func tokenIsEOF(_ tok: Token) -> Bool {
    return tok.kind == TOK_EOF
}
