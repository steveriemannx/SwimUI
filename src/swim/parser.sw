// parser.sw -- the recursive-descent + Pratt parser for Swim.
//
// A hand-written recursive-descent parser with Pratt (precedence-climbing)
// expression parsing; see `docs/bootstrap.md` section 3 for the language
// conventions.
//
// ---------------------------------------------------------------------------
// Implementation notes
// ---------------------------------------------------------------------------
// * Backtracking: speculative parsing throws `Backtrack`, which the affected
//   sites catch (`catch let e as Backtrack`) alongside `CompileError`; both
//   reach the same handler body.
// * Sets are `[String]` arrays tested with `contains`;
//   `operator_fixities` is a `[String: [String]]` map.
// * `prec`/`group_precedence` hold fractional values, so their type is
//   `Double` and the precedence-climbing thresholds are `Double` too.
// * Restoration of `self.no_trailing` is written as a plain
//   increment/`do`/catch-rethrow block: `defer` inside a `do { } catch` block
//   does not restore control flow correctly in Stage 0 (verified with a small
//   program: the handler runs, then the error is re-thrown), so `defer` is
//   avoided here.  The counter is restored on every exit path.
// * An optional call is recorded in a local flag in `parse_postfix`: the AST
//   has no `optional_call` field and nothing reads one, so no attribute is
//   assigned.
// * A declaration parsed in *statement* position (`func`/`typealias`/`import`
//   inside a block) cannot be stored in the Swim `[Stmt]` body arrays, because
//   `FuncDecl`/`TypeAliasDecl`/`ImportDecl` are `Decl`s, not `Stmt`s.
//   `parse_statement` wraps such a declaration in `DeclStmt`, whose
//   `kindName()`/`dumpFields()` forward to the wrapped declaration, so the
//   canonical dump shows the declaration itself.  `DeclStmt.decl` is the
//   declaration.
// * Six declaration slots hold *type nodes* even though `ast.sw` types them as
//   strings (`StructDecl.conformances`, `ClassDecl.superclass`/`conformances`,
//   `EnumDecl.conformances`, `ProtocolDecl.inherits`,
//   `ExtensionDecl.conformances`).  The parser builds the small `Parsed*Decl`
//   subclasses below: they keep the inherited string fields populated with the
//   conformance *names* (what `types.sw` consumes) while a parallel `*_types`
//   field holds the original nodes, which `dumpFields()` renders in place of
//   the string fields so the dump shows the parsed source.  The
//   objects are still `is StructDecl`/`is ClassDecl`/... for downstream code.
// * `expect_ident` ends with a `fatalError(...)` for an unreachable case (the
//   preceding `error()` always throws), which also satisfies the type checker.
// * Diagnostic messages use a repr-style rendering for token values;
//   `parser_py_repr` reproduces it byte-wise, and `parser_token_value_repr`
//   spells a STRING token as `None` (a string literal carries no separate
//   value, which `Token` represents as "").
//
// The parser consumes the token stream of the lexer: `preprocess` followed by
// `Lexer(...).tokenize()`, which `lexer.sw` exposes as `tokenize`.
import ast
import errors
import lexer
import token

// ---------------------------------------------------------------------------
// Module constants
// ---------------------------------------------------------------------------

// Assignment operators.
let ASSIGN_OPS: [String] = [
    "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "??=",
]

// Right-associative operators (assignment and `??`).
let RIGHT_ASSOC: [String] = [
    "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "??=",
    "??",
]

// Swift operator precedence (higher binds tighter).
let PREC: [String: Double] = [
    "=": 1.0, "+=": 1.0, "-=": 1.0, "*=": 1.0, "/=": 1.0, "%=": 1.0,
    "&=": 1.0, "|=": 1.0, "^=": 1.0, "<<=": 1.0, ">>=": 1.0, "??=": 1.0,
    "?": 2.0,  // ternary
    "??": 3.0,
    "||": 4.0,
    "&&": 5.0,
    "==": 6.0, "!=": 6.0, "<": 6.0, "<=": 6.0, ">": 6.0, ">=": 6.0,
    "===": 6.0, "!==": 6.0, "~=": 6.0,
    "...": 8.0, "..<": 8.0,
    "+": 9.0, "-": 9.0, "|": 9.0, "^": 9.0, "&+": 9.0, "&-": 9.0,
    "*": 10.0, "/": 10.0, "%": 10.0, "&": 10.0, "&*": 10.0,
    "<<": 11.0, ">>": 11.0,
]
let CAST_PREC: Double = 7.0

// Swift's built-in precedence groups.
let STANDARD_PRECEDENCE_GROUPS: [String: Double] = [
    "AssignmentPrecedence": 1.0,
    "TernaryPrecedence": 2.0,
    "DefaultPrecedence": 2.5,
    "LogicalDisjunctionPrecedence": 4.0,
    "LogicalConjunctionPrecedence": 5.0,
    "ComparisonPrecedence": 6.0,
    "CastingPrecedence": 7.0,
    "RangeFormationPrecedence": 8.0,
    "AdditionPrecedence": 9.0,
    "MultiplicationPrecedence": 10.0,
    "BitwiseShiftPrecedence": 11.0,
]

let MODIFIER_WORDS: [String] = [
    "public", "private", "internal", "fileprivate", "open", "final", "static",
    "mutating", "nonmutating", "override", "required", "convenience", "lazy",
    "weak", "unowned", "indirect", "dynamic", "optional", "prefix", "postfix",
    "infix", "nonisolated", "class", "__consuming", "borrowing", "consuming",
]

let MEMBER_CONTEXTUAL: [String] = [
    "get", "set", "willSet", "didSet", "init", "self", "Type", "none", "some",
]

let RAW_TYPES: [String] = [
    "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16",
    "UInt32", "UInt64", "String", "Character", "Double", "Float", "Bool",
]

let CONTROL_KEYWORDS: [String] = ["for", "while", "repeat", "switch", "do",
                                  "if"]

// Internal exception used for speculative parsing.
struct Backtrack: Error {
    var where_: String = ""
}

// ---------------------------------------------------------------------------
// Helper payloads (fixed-shape records)
// ---------------------------------------------------------------------------

// One `precedencegroup` declaration collected by the operator pre-pass: its
// associativity and its higher/lower-than lists.
class OperatorGroupDef {
    var assoc: String = "none"
    var higher: [String] = []
    var lower: [String] = []
}

// The `(params, ret_type)` result of `try_closure_signature`, or nil.
class ClosureSignature {
    var params: [ClosureParam] = []
    var ret_type: TypeNode? = nil
}

// Statement slot for a declaration parsed in statement position (see the file
// comment).  `dump()` forwards to the declaration so the canonical dump shows
// the declaration itself.
class DeclStmt: Stmt {
    var decl: Decl? = nil

    override func kindName() -> String {
        if let d = self.decl {
            return d.kindName()
        }
        return "DeclStmt"
    }

    override func dumpFields() -> String {
        if let d = self.decl {
            return d.dumpFields()
        }
        return ""
    }
}

func parser_wrap_decl_stmt(_ decl: Decl) -> DeclStmt {
    let stmt = DeclStmt()
    stmt.decl = decl
    stmt.line = decl.line
    stmt.col = decl.col
    return stmt
}

// ---------------------------------------------------------------------------
// Declaration subclasses with *node-typed* conformance slots
// ---------------------------------------------------------------------------
// The parser stores AST type nodes in six declaration slots that
// `ast.sw` declares as strings: `StructDecl.conformances`,
// `ClassDecl.superclass`/`conformances`, `EnumDecl.conformances`,
// `ProtocolDecl.inherits` and `ExtensionDecl.conformances`
// (`parse_struct`/`parse_class`/`parse_enum`/`parse_protocol`/
// `parse_extension` each assign the result of `parse_inheritance_list()`,
// i.e. `TypeNode`s).  The canonical dump therefore shows `NamedType(...)`
// children there, while the Swim AST classes hold names because the checker
// (`types.sw`) consumes conformance *names*.
//
// These subclasses reconcile both views: the inherited string fields keep the
// names (so `types.sw`/the checker can iterate them unchanged) and the
// extra `*_types` fields keep the original nodes; `dumpFields()` renders the
// node fields in place of the string fields, so the dump text shows the parsed
// source.  The objects are still `is StructDecl` etc.,
// so every `as?`/`is` in the downstream code keeps working.
//
// Names are extracted the way `types.sw` consumes them: only `NamedType`
// entries contribute (non-nominal conformances are ignored there too).
func parser_type_node_names(_ types: [TypeNode]) -> [String] {
    var names: [String] = []
    for ty in types {
        if let named = ty as? NamedType {
            names.append(named.name)
        }
    }
    return names
}

class ParsedStructDecl: StructDecl {
    // `StructDecl.conformances` as type nodes.
    var conformance_types: [TypeNode] = []

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringArray("modifiers", modifiers)
        out += astFieldStringArray("attributes", attributes)
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldNodeArray("conformances", conformance_types)
        out += astFieldNodeArray("members", members)
        out += astFieldBool("is_extension", is_extension)
        return out
    }
}

class ParsedClassDecl: ClassDecl {
    // `ClassDecl.superclass` and `ClassDecl.conformances` as type nodes.
    var superclass_type: TypeNode? = nil
    var conformance_types: [TypeNode] = []

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringArray("modifiers", modifiers)
        out += astFieldStringArray("attributes", attributes)
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldOptNode("superclass", superclass_type)
        out += astFieldNodeArray("conformances", conformance_types)
        out += astFieldNodeArray("members", members)
        return out
    }
}

class ParsedEnumDecl: EnumDecl {
    // `EnumDecl.conformances` as a list of type nodes.
    var conformance_types: [TypeNode] = []

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringArray("modifiers", modifiers)
        out += astFieldStringArray("attributes", attributes)
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldOptNode("raw_type", raw_type)
        out += astFieldNodeArray("conformances", conformance_types)
        out += astFieldNodeArray("cases", cases)
        out += astFieldNodeArray("members", members)
        return out
    }
}

class ParsedProtocolDecl: ProtocolDecl {
    // `ProtocolDecl.inherits` as a list of type nodes.
    var inherit_types: [TypeNode] = []

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringArray("modifiers", modifiers)
        out += astFieldStringArray("attributes", attributes)
        out += astFieldString("name", name)
        out += astFieldNodeArray("inherits", inherit_types)
        out += astFieldNodeArray("members", members)
        return out
    }
}

class ParsedExtensionDecl: ExtensionDecl {
    // `ExtensionDecl.conformances` as a list of type nodes.
    var conformance_types: [TypeNode] = []

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringArray("modifiers", modifiers)
        out += astFieldStringArray("attributes", attributes)
        out += astFieldOptNode("target", target)
        out += astFieldNodeArray("conformances", conformance_types)
        out += astFieldNodeArray("members", members)
        return out
    }
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

// Maximum of a non-empty list of floats.
func parser_list_max_double(_ xs: [Double]) -> Double {
    var best = xs[0]
    for v in xs {
        if v > best {
            best = v
        }
    }
    return best
}

// Minimum of a non-empty list of floats.
func parser_list_min_double(_ xs: [Double]) -> Double {
    var best = xs[0]
    for v in xs {
        if v < best {
            best = v
        }
    }
    return best
}

// True when every byte of `s` is `?` or `!` (the optional suffix in
// `parse_type`); the empty string is false.
func parser_is_optional_suffix(_ s: String) -> Bool {
    if s.isEmpty {
        return false
    }
    for ch in s {
        if ch != "?" && ch != "!" {
            return false
        }
    }
    return true
}

// Lowercase hex digit for a value 0...15 (from lexer.sw's helper family).
func parser_hex_lower(_ n: Int) -> String {
    return hex_char_lower(n)
}

// Repr-style quoting for the two `{value!r}` diagnostic messages.  Swim
// Strings are UTF-8 bytes; printable ASCII is emitted verbatim, the four
// short escapes are used, other control bytes become
// `\xHH`, and bytes >= 0x80 are emitted verbatim (a decoded
// code point's UTF-8 encoding is the same byte sequence).
func parser_py_repr(_ s: String) -> String {
    var out = "'"
    var i = 0
    while i < s.count {
        let ch = s[i]
        let b = Int(ch)
        if b == 0x5C {
            out += "\\\\"
        } else if b == 0x27 {
            out += "\\'"
        } else if b == 0x09 {
            out += "\\t"
        } else if b == 0x0A {
            out += "\\n"
        } else if b == 0x0D {
            out += "\\r"
        } else if b >= 0x20 && b <= 0x7E {
            out += String(ch)
        } else if b >= 0x80 {
            out += String(ch)
        } else {
            out += "\\x" + parser_hex_lower((b >> 4) & 0xF)
                + parser_hex_lower(b & 0xF)
        }
        i += 1
    }
    return out + "'"
}

// The `{tok.value!r}` form used in diagnostics.  A STRING token carries no
// separate value (`Token` uses "" for that case, see token.sw), so its
// repr is `None`; every other token kind has a real string value.
func parser_token_value_repr(_ tok: Token) -> String {
    if tok.kind == TOK_STRING {
        return "None"
    }
    return parser_py_repr(tok.value)
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------
class Parser {
    var src: String
    var filename: String
    var tokens: [Token]
    var pos: Int
    var no_trailing: Int
    var prefix_ops: [String]
    var postfix_ops: [String]
    var operator_fixities: [String: [String]]
    var op_groups: [String: String]
    var group_assoc: [String: String]
    var group_precedence: [String: Double]
    var prec: [String: Double]
    var right_assoc: [String]

    init(src: String, filename: String = "<input>") throws {
        self.src = src
        self.filename = filename
        self.tokens = tokenize(src, filename)
        self.pos = 0
        self.no_trailing = 0
        self.prefix_ops = []
        self.postfix_ops = []
        self.operator_fixities = [:]
        self.op_groups = [:]
        self.group_assoc = [:]
        self.group_precedence = STANDARD_PRECEDENCE_GROUPS
        self.prec = PREC
        self.right_assoc = RIGHT_ASSOC
        self._scan_operator_declarations()
    }

    // ------------------------------------------------------------------ tokens
    func peek(_ off: Int = 0) -> Token {
        let idx = self.pos + off
        if idx >= self.tokens.count {
            return self.tokens[self.tokens.count - 1]
        }
        return self.tokens[idx]
    }

    func advance() -> Token {
        let tok = self.tokens[self.pos]
        if tok.kind != TOK_EOF {
            self.pos += 1
        }
        return tok
    }

    // `at(kind, value)`; a nil `value` means "any value".
    func at(_ kind: String, _ value: String? = nil) -> Bool {
        let tok = self.peek()
        if tok.kind != kind {
            return false
        }
        if let v = value {
            return tok.value == v
        }
        return true
    }

    func at_op(_ value: String) -> Bool {
        return self.at(TOK_OP, value)
    }

    func at_punct(_ value: String) -> Bool {
        return self.at(TOK_PUNCT, value)
    }

    func at_kw(_ value: String) -> Bool {
        return self.at(TOK_KEYWORD, value)
    }

    func at_ident(_ value: String? = nil) -> Bool {
        return self.at(TOK_IDENT, value)
    }

    func consume_op(_ value: String) -> Bool {
        if self.at_op(value) {
            self.advance()
            return true
        }
        return false
    }

    func consume_punct(_ value: String) -> Bool {
        if self.at_punct(value) {
            self.advance()
            return true
        }
        return false
    }

    func consume_kw(_ value: String) -> Bool {
        if self.at_kw(value) {
            self.advance()
            return true
        }
        return false
    }

    func expect_op(_ value: String) throws -> Token {
        if !self.at_op(value) {
            self.error("expected '" + value + "'")
        }
        return self.advance()
    }

    func expect_punct(_ value: String) throws -> Token {
        if !self.at_punct(value) {
            self.error("expected '" + value + "'")
        }
        return self.advance()
    }

    func expect_kw(_ value: String) throws -> Token {
        if !self.at_kw(value) {
            self.error("expected '" + value + "'")
        }
        return self.advance()
    }

    func expect_ident(_ what: String = "identifier") throws -> Token {
        let tok = self.peek()
        if tok.kind == TOK_IDENT ||
            (tok.kind == TOK_KEYWORD && MEMBER_CONTEXTUAL.contains(tok.value)) {
            return self.advance()
        }
        self.error("expected " + what + ", found " +
                   parser_token_value_repr(tok))
        // Unreachable: `error` throws.
        fatalError("unreachable: parser error did not throw")
        return tok
    }

    func error(_ msg: String, _ tok: Token? = nil) throws {
        if let t = tok {
            throw CompileError(message: msg, filename: self.filename,
                               line: t.line, col: t.col)
        }
        let p = self.peek()
        throw CompileError(message: msg, filename: self.filename,
                           line: p.line, col: p.col)
    }

    // ------------------------------------------------------------ generic args
    // Consume a single '>' even when the lexer produced '>>' or '>>>'.
    func consume_generic_close() throws {
        let tok = self.peek()
        if tok.kind != TOK_OP || !tok.value.hasPrefix(">") {
            self.error("expected '>'")
        }
        let rest = tok.value[1..<tok.value.count]
        if !rest.isEmpty {
            // Replace the token with the leftover operators.
            self.tokens[self.pos] = Token(kind: TOK_OP, value: rest,
                                          line: tok.line, col: tok.col + 1,
                                          parts: [])
        } else {
            self.advance()
        }
    }

    // --------------------------------------------------- operator declarations
    // Collect operator and precedencegroup declarations before parsing.  The
    // prefixes/fixities and custom infix precedence must be known while
    // parsing expressions, so a lightweight token pre-pass handles them first.
    func _scan_operator_declarations() {
        let toks = self.tokens
        let n = toks.count
        var group_defs: [String: OperatorGroupDef] = [:]
        var i = 0
        while i < n - 1 {
            let tok = toks[i]
            let val = tok.value
            if tok.kind == TOK_KEYWORD && val == "precedencegroup" {
                var j = i + 1
                if j < n && toks[j].kind == TOK_IDENT {
                    let name = toks[j].value
                    j += 1
                    if j < n && toks[j].kind == TOK_PUNCT &&
                        toks[j].value == "{" {
                        j += 1
                        let definition = OperatorGroupDef()
                        while j < n && !(toks[j].kind == TOK_PUNCT &&
                                         toks[j].value == "}") {
                            let key = toks[j]
                            if key.kind == TOK_IDENT {
                                j += 1
                                if j < n && toks[j].kind == TOK_PUNCT &&
                                    toks[j].value == ":" {
                                    j += 1
                                }
                                if key.value == "associativity" && j < n {
                                    definition.assoc = toks[j].value
                                    j += 1
                                } else if (key.value == "higherThan" ||
                                           key.value == "lowerThan") &&
                                    j < n {
                                    let target = toks[j].value
                                    j += 1
                                    if key.value == "higherThan" {
                                        definition.higher.append(target)
                                    } else {
                                        definition.lower.append(target)
                                    }
                                }
                                // other properties (assignment, ...) ignored
                            } else {
                                j += 1
                            }
                        }
                        group_defs[name] = definition
                        i = j + 1
                        continue
                    }
                }
            }
            if (val == "prefix" || val == "postfix" || val == "infix") &&
                i + 1 < n {
                let nxt = toks[i + 1]
                if nxt.kind == TOK_KEYWORD && nxt.value == "operator" {
                    var j = i + 2
                    if j < n && toks[j].kind == TOK_OP {
                        let symbol = toks[j].value
                        j += 1
                        var group: String? = nil
                        if j < n && toks[j].kind == TOK_PUNCT &&
                            toks[j].value == ":" {
                            j += 1
                            if j < n && (toks[j].kind == TOK_IDENT ||
                                         toks[j].kind == TOK_KEYWORD) {
                                group = toks[j].value
                                j += 1
                            }
                        }
                        var fixities = self.operator_fixities[symbol] ?? []
                        fixities.append(val)
                        self.operator_fixities[symbol] = fixities
                        if let g = group {
                            self.op_groups[symbol] = g
                        }
                        i = j
                        continue
                    }
                }
            }
            i += 1
        }
        // Resolve custom precedence groups from higherThan/lowerThan
        // relations.
        var values: [String: Double] = STANDARD_PRECEDENCE_GROUPS
        var pending: [String: OperatorGroupDef] = group_defs
        for _ in 0..<50 {
            var progress = false
            let names = pending.keys
            for name in names {
                if pending[name] == nil {
                    continue
                }
                let definition = pending[name]!
                var highs: [Double] = []
                for h in definition.higher {
                    if let v = values[h] {
                        highs.append(v)
                    }
                }
                var lows: [Double] = []
                for l in definition.lower {
                    if let v = values[l] {
                        lows.append(v)
                    }
                }
                if highs.isEmpty && lows.isEmpty {
                    continue
                }
                var value = 0.0
                if !highs.isEmpty {
                    value = parser_list_max_double(highs) + 0.1
                } else {
                    value = parser_list_min_double(lows) - 0.1
                }
                if !lows.isEmpty {
                    let cap = parser_list_min_double(lows) - 0.1
                    if cap < value {
                        value = cap
                    }
                }
                values[name] = value
                pending.removeValue(forKey: name)
                progress = true
            }
            if pending.count == 0 || !progress {
                break
            }
        }
        let remaining = pending.keys
        for name in remaining {
            values[name] = values["DefaultPrecedence"] ?? 2.5
        }
        self.group_precedence = values
        var assoc_map: [String: String] = [:]
        for (name, definition) in group_defs {
            assoc_map[name] = definition.assoc
        }
        self.group_assoc = assoc_map
        for (symbol, fixities) in self.operator_fixities {
            if fixities.contains("infix") {
                let group = self.op_groups[symbol]
                if let g = group, let gv = values[g] {
                    self.prec[symbol] = gv
                } else if self.prec[symbol] == nil {
                    self.prec[symbol] = values["DefaultPrecedence"] ?? 2.5
                }
                var assoc = "left"
                if RIGHT_ASSOC.contains(symbol) {
                    assoc = "right"
                }
                if let g = group {
                    assoc = self.group_assoc[g] ?? "none"
                }
                if assoc == "right" && !self.right_assoc.contains(symbol) {
                    self.right_assoc.append(symbol)
                }
            }
            if fixities.contains("prefix") &&
                !self.prefix_ops.contains(symbol) {
                self.prefix_ops.append(symbol)
            }
            if fixities.contains("postfix") &&
                !self.postfix_ops.contains(symbol) {
                self.postfix_ops.append(symbol)
            }
        }
    }


    // ------------------------------------------------------------------ module
    func parse_module() throws -> Module {
        var decls: [Decl] = []
        var stmts: [Stmt] = []
        var top_items: [Node] = []
        while !self.at(TOK_EOF) {
            while self.consume_punct(";") {
            }
            if self.at(TOK_EOF) {
                break
            }
            if self.at_punct("}") {
                self.error("unexpected '}'")
            }
            let attrs_mods = try self.parse_attrs_mods()
            let attrs = attrs_mods.0
            let mods = attrs_mods.1
            let top_let_tuple = (self.at_kw("let") || self.at_kw("var")) &&
                self.peek(1).kind == TOK_PUNCT && self.peek(1).value == "("
            let top_let_discard = (self.at_kw("let") || self.at_kw("var")) &&
                self.peek(1).kind == TOK_IDENT && self.peek(1).value == "_"
            if self.starts_decl() && !top_let_tuple && !top_let_discard {
                let decl = try self.parse_decl(attrs, mods)
                decls.append(decl)
                top_items.append(decl)
            } else {
                if !attrs.isEmpty || !mods.isEmpty {
                    self.error("attributes/modifiers are only allowed on " +
                               "declarations")
                }
                let stmt = try self.parse_statement()
                stmts.append(stmt)
                top_items.append(stmt)
            }
        }
        let module = Module()
        module.decls = decls
        module.statements = stmts
        module.top_items = top_items
        module.filename = self.filename
        module.line = 1
        module.col = 1
        return module
    }

    func starts_decl() -> Bool {
        let tok = self.peek()
        if tok.kind == TOK_KEYWORD &&
            (tok.value == "import" || tok.value == "func" ||
             tok.value == "struct" || tok.value == "class" ||
             tok.value == "enum" || tok.value == "protocol" ||
             tok.value == "extension" || tok.value == "typealias" ||
             tok.value == "var" || tok.value == "let" ||
             tok.value == "init" || tok.value == "deinit" ||
             tok.value == "subscript" || tok.value == "operator" ||
             tok.value == "precedencegroup") {
            return true
        }
        return false
    }

    // ----------------------------------------------------- attributes/modifiers
    func parse_attrs_mods() throws -> ([String], [String]) {
        var attrs: [String] = []
        var mods: [String] = []
        while true {
            if self.at_punct("@") {
                self.advance()
                let name_tok = try self.expect_ident("attribute name")
                var name = name_tok.value
                while self.at_punct(".") {
                    self.advance()
                    name += "." + (try self.expect_ident("attribute name").value)
                }
                if name == "extern" {
                    // ``@extern("c_symbol")``: keep the symbol with the
                    // attribute; the registry turns the declaration into a
                    // direct C call (docs/internals.md, "Extern declarations").
                    attrs.append("extern(\"" +
                                 (try self.parse_extern_symbol()) + "\")")
                    continue
                }
                if self.at_punct("(") {
                    try self.skip_balanced("(", ")")
                }
                attrs.append(name)
                continue
            }
            let tok = self.peek()
            let val = tok.value
            if MODIFIER_WORDS.contains(val) &&
                (tok.kind == TOK_IDENT || tok.kind == TOK_KEYWORD) {
                if val == "class" {
                    let nxt = self.peek(1)
                    if !(nxt.kind == TOK_KEYWORD &&
                         (nxt.value == "func" || nxt.value == "var" ||
                          nxt.value == "let" || nxt.value == "subscript" ||
                          nxt.value == "init")) {
                        break
                    }
                }
                if val == "optional" && !self._in_protocol() {
                    break
                }
                self.advance()
                mods.append(val)
                continue
            }
            break
        }
        return (attrs, mods)
    }

    func _in_protocol() -> Bool {
        return false
    }

    func skip_balanced(_ open_ch: String, _ close_ch: String) throws {
        try self.expect_punct(open_ch)
        var depth = 1
        while depth > 0 {
            if self.at(TOK_EOF) {
                self.error("expected '" + close_ch + "'")
            }
            let tok = self.advance()
            if tok.kind == TOK_PUNCT && tok.value == open_ch {
                depth += 1
            } else if tok.kind == TOK_PUNCT && tok.value == close_ch {
                depth -= 1
            }
        }
    }

    // The C symbol of ``@extern("symbol")``; the argument is required.
    func parse_extern_symbol() throws -> String {
        if !self.at_punct("(") {
            try self.error("'@extern' needs the C symbol: " +
                           "@extern(\"function_name\")")
        }
        self.advance()
        let tok = self.peek()
        if tok.kind != TOK_STRING {
            try self.error("'@extern' needs a string literal naming the C " +
                           "symbol")
        }
        self.advance()
        try self.expect_punct(")")
        for part in tok.parts {
            if part.kind != "text" {
                try self.error("'@extern' takes a plain string, not an " +
                               "interpolation")
            }
        }
        var symbol = ""
        for part in tok.parts {
            symbol += part.text
        }
        var valid = !symbol.isEmpty
        if valid {
            let first = Int(symbol[0])
            if !(is_ascii_alpha(first) || first == 0x5F) {
                valid = false
            }
        }
        if valid {
            for ch in symbol {
                let b = Int(ch)
                if !(is_ascii_alnum(b) || b == 0x5F) {
                    valid = false
                }
            }
        }
        if !valid {
            try self.error("'@extern' needs a C identifier as its symbol, " +
                           "got '" + symbol + "'")
        }
        return symbol
    }

    // ------------------------------------------------------------ declarations
    func parse_decl(_ attrs: [String], _ mods: [String]) throws -> Decl {
        let tok = self.peek()
        if tok.kind == TOK_KEYWORD {
            if tok.value == "import" {
                return try self.parse_import(attrs, mods)
            }
            if tok.value == "func" {
                return try self.parse_func(attrs, mods)
            }
            if tok.value == "struct" {
                return try self.parse_struct(attrs, mods)
            }
            if tok.value == "class" {
                return try self.parse_class(attrs, mods)
            }
            if tok.value == "enum" {
                return try self.parse_enum(attrs, mods)
            }
            if tok.value == "protocol" {
                return try self.parse_protocol(attrs, mods)
            }
            if tok.value == "extension" {
                return try self.parse_extension(attrs, mods)
            }
            if tok.value == "typealias" {
                return try self.parse_typealias(attrs, mods)
            }
            if tok.value == "init" {
                return try self.parse_init(attrs, mods)
            }
            if tok.value == "deinit" {
                return try self.parse_deinit(attrs, mods)
            }
            if tok.value == "var" || tok.value == "let" {
                return try self.parse_var_decl(attrs, mods)
            }
            if tok.value == "subscript" {
                self.error("subscript declarations are only allowed inside a " +
                           "type")
            }
            if tok.value == "operator" {
                return try self.parse_operator_decl(attrs, mods)
            }
            if tok.value == "precedencegroup" {
                return try self.parse_precedencegroup(attrs, mods)
            }
        }
        self.error("expected a declaration")
        return Decl()
    }

    func parse_operator_decl(_ attrs: [String],
                             _ mods: [String]) throws -> OperatorDecl {
        let tok = try self.expect_kw("operator")
        if self.peek().kind != TOK_OP {
            self.error("expected an operator symbol")
        }
        let symbol = self.advance().value
        var group: String? = nil
        if self.consume_punct(":") {
            group = try self.expect_ident("precedence group name").value
        }
        var fixity = "infix"
        if mods.contains("prefix") {
            fixity = "prefix"
        } else if mods.contains("postfix") {
            fixity = "postfix"
        }
        let decl = OperatorDecl()
        decl.fixity = fixity
        decl.symbol = symbol
        decl.precedence_group = group
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_precedencegroup(_ attrs: [String],
                               _ mods: [String]) throws -> PrecedenceGroupDecl {
        let tok = try self.expect_kw("precedencegroup")
        let name = try self.expect_ident("precedence group name").value
        try self.expect_punct("{")
        var associativity = "none"
        var higher: [String] = []
        var lower: [String] = []
        var assignment = false
        while !self.at_punct("}") {
            let key_tok = try self.expect_ident("precedence group property")
            try self.expect_punct(":")
            let key = key_tok.value
            if key == "associativity" {
                let value_tok = try self.expect_ident("associativity")
                if !(value_tok.value == "left" || value_tok.value == "right" ||
                     value_tok.value == "none") {
                    self.error("associativity must be left, right or none",
                               value_tok)
                }
                associativity = value_tok.value
            } else if key == "higherThan" || key == "lowerThan" {
                while true {
                    let target = try self.expect_ident("precedence group " +
                                                       "name").value
                    if key == "higherThan" {
                        higher.append(target)
                    } else {
                        lower.append(target)
                    }
                    if !self.consume_punct(",") {
                        break
                    }
                }
            } else if key == "assignment" {
                let value_tok = try self.expect_ident("boolean")
                assignment = value_tok.value == "true"
            } else {
                self.error("unknown precedence group property '" + key + "'")
            }
            while self.consume_punct(";") {
            }
        }
        try self.expect_punct("}")
        let decl = PrecedenceGroupDecl()
        decl.name = name
        decl.associativity = associativity
        decl.higher_than = higher
        decl.lower_than = lower
        decl.assignment = assignment
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_import(_ attrs: [String], _ mods: [String]) throws -> ImportDecl {
        let tok = try self.expect_kw("import")
        if self.at_kw("typealias") || self.at_kw("struct") ||
            self.at_kw("class") {
            self.advance()
        } else if self.at_kw("enum") || self.at_kw("protocol") ||
            self.at_kw("func") {
            self.advance()
        } else if self.at_kw("let") || self.at_kw("var") {
            self.advance()
        }
        var parts: [String] = []
        parts.append(try self.expect_ident("module name").value)
        while self.consume_punct(".") {
            parts.append(try self.expect_ident("module name").value)
        }
        let decl = ImportDecl()
        decl.path = parts.joined(separator: ".")
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_typealias(_ attrs: [String],
                         _ mods: [String]) throws -> TypeAliasDecl {
        let tok = try self.expect_kw("typealias")
        let name = try self.expect_ident("type alias name").value
        let generics = try self.parse_generic_params_opt()
        try self.expect_op("=")
        let ty = try self.parse_type()
        let decl = TypeAliasDecl()
        decl.name = name
        decl.generic_params = generics
        decl.ty = ty
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_func(_ attrs: [String], _ mods: [String],
                    _ body_required: Bool = true) throws -> FuncDecl {
        let tok = try self.expect_kw("func")
        let nt = self.peek()
        var is_operator = false
        var fixity: String? = nil
        var name = ""
        if nt.kind == TOK_OP {
            name = self.advance().value
            is_operator = true
            if mods.contains("prefix") {
                fixity = "prefix"
            } else if mods.contains("postfix") {
                fixity = "postfix"
            } else {
                fixity = "infix"
            }
            if self.operator_fixities[name] == nil {
                // Existing Swift operators can be overloaded without a
                // separate ``operator`` declaration.
                var fixities = self.operator_fixities[name] ?? []
                let fx = fixity ?? "infix"
                fixities.append(fx)
                self.operator_fixities[name] = fixities
                if fx == "infix" && self.prec[name] == nil {
                    self.prec[name] =
                        self.group_precedence["DefaultPrecedence"] ?? 2.5
                }
            }
        } else {
            name = try self.expect_ident("function name").value
        }
        let generics = try self.parse_generic_params_opt()
        let params = try self.parse_params()
        while true {
            if self.at_kw("async") {
                self.error("async functions are not supported by Swim yet")
            }
            if self.at_kw("throws") || self.at_kw("rethrows") {
                self.advance()
            } else {
                break
            }
        }
        var ret: TypeNode? = nil
        if self.consume_op("->") {
            ret = try self.parse_type()
        }
        while true {
            if self.at_kw("async") {
                self.error("async functions are not supported by Swim yet")
            }
            if self.at_kw("throws") || self.at_kw("rethrows") {
                self.advance()
            } else if self.at_kw("where") {
                try self.parse_where_constraints(generics)
            } else {
                break
            }
        }
        var body: [Stmt] = []
        var is_extern = false
        for attr in attrs {
            if attr.hasPrefix("extern(") {
                is_extern = true
            }
        }
        if self.at_punct("{") {
            body = try self.parse_block()
            if is_extern {
                try self.error("an '@extern' declaration has no body; the C " +
                               "function is linked from the module's .link " +
                               "file")
            }
        } else if body_required && !is_extern {
            self.error("expected function body")
        }
        let decl = FuncDecl()
        decl.name = name
        decl.generic_params = generics
        decl.params = params
        decl.ret = ret
        decl.body = body
        decl.attributes = attrs
        decl.modifiers = mods
        decl.is_operator = is_operator
        if is_operator {
            decl.fixity = fixity
        } else {
            decl.fixity = nil
        }
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_init(_ attrs: [String], _ mods: [String],
                    _ body_required: Bool = true) throws -> InitDecl {
        let tok = try self.expect_kw("init")
        var failable = false
        var failable_mode: String? = nil
        if self.at_op("?") || self.at_op("!") {
            failable_mode = self.advance().value
            failable = true
        }
        let params = try self.parse_params()
        while self.at_kw("throws") || self.at_kw("rethrows") {
            self.advance()
        }
        if self.at_kw("async") {
            self.error("async initializers are not supported by Swim yet")
        }
        var body: [Stmt] = []
        if self.at_punct("{") {
            body = try self.parse_block()
        } else if body_required {
            self.error("expected initializer body")
        }
        let decl = InitDecl()
        decl.params = params
        decl.body = body
        decl.failable = failable
        decl.failable_mode = failable_mode
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_deinit(_ attrs: [String],
                      _ mods: [String]) throws -> DeinitDecl {
        let tok = try self.expect_kw("deinit")
        var body: [Stmt] = []
        if self.at_punct("{") {
            body = try self.parse_block()
        }
        let decl = DeinitDecl()
        decl.body = body
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_subscript_decl(_ attrs: [String], _ mods: [String],
                              _ body_required: Bool = true) throws
        -> SubscriptDecl {
        let tok = try self.expect_kw("subscript")
        let params = try self.parse_params()
        try self.expect_op("->")
        let ret = try self.parse_type()
        var accessors: [AccessorDecl] = []
        if self.at_punct("{") {
            accessors = try self.parse_accessors()
        } else if body_required {
            self.error("expected subscript accessors")
        }
        let decl = SubscriptDecl()
        decl.params = params
        decl.ret = ret
        decl.accessors = accessors
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_var_decl(_ attrs: [String], _ mods: [String]) throws -> VarDecl {
        let tok = self.peek()
        let is_let = self.at_kw("let")
        self.advance()
        let name = try self.expect_ident("variable name").value
        var ty: TypeNode? = nil
        if self.consume_punct(":") {
            ty = try self.parse_type()
        }
        var init_expr: Expr? = nil
        if self.consume_op("=") {
            init_expr = try self.parse_expression()
        }
        var accessors: [AccessorDecl] = []
        if self.at_punct("{") {
            accessors = try self.parse_accessors()
        }
        let decl = VarDecl()
        decl.name = name
        decl.is_let = is_let
        decl.ty = ty
        decl.`init` = init_expr
        decl.accessors = accessors
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_accessors() throws -> [AccessorDecl] {
        var accessors: [AccessorDecl] = []
        try self.expect_punct("{")
        while !self.at_punct("}") {
            while self.consume_punct(";") {
            }
            if self.at_punct("}") {
                break
            }
            let tok = self.peek()
            if tok.kind == TOK_IDENT &&
                (tok.value == "get" || tok.value == "set" ||
                 tok.value == "willSet" || tok.value == "didSet") {
                let kind = self.advance().value
                var param: String? = nil
                if self.at_punct("(") {
                    // ``willSet(newValue)`` / ``didSet(oldValue)`` name the
                    // observer parameter; ``get async``/``set`` may contain
                    // other modifiers that are ignored.
                    self.advance()
                    if self.at(TOK_IDENT) || self.at(TOK_KEYWORD) {
                        param = self.advance().value
                    }
                    while !self.at_punct(")") {
                        if self.at(TOK_EOF) {
                            self.error("expected ')'")
                        }
                        self.advance()
                    }
                    try self.expect_punct(")")
                }
                var body: [Stmt] = []
                if self.at_punct("{") {
                    body = try self.parse_block()
                }
                let accessor = AccessorDecl()
                accessor.kind = kind
                accessor.body = body
                accessor.param = param
                accessor.line = tok.line
                accessor.col = tok.col
                accessors.append(accessor)
                continue
            }
            // Shorthand getter: ``var x: Int { expr }`` or a multi statement
            // getter body without an explicit ``get`` keyword.
            let body = try self.parse_statements_until("}")
            let accessor = AccessorDecl()
            accessor.kind = "get"
            accessor.body = body
            accessor.line = tok.line
            accessor.col = tok.col
            accessors.append(accessor)
            break
        }
        try self.expect_punct("}")
        return accessors
    }

    // ------------------------------------------------------------ type decls
    func parse_struct(_ attrs: [String],
                      _ mods: [String]) throws -> StructDecl {
        let tok = try self.expect_kw("struct")
        let name = try self.expect_ident("struct name").value
        let generics = try self.parse_generic_params_opt()
        var inherits: [TypeNode] = []
        if self.consume_punct(":") {
            inherits = try self.parse_inheritance_list()
        }
        if self.at_kw("where") {
            try self.parse_where_constraints(generics)
        }
        let members = try self.parse_type_members("struct")
        let decl = ParsedStructDecl()
        decl.name = name
        decl.generic_params = generics
        decl.conformance_types = inherits
        decl.conformances = parser_type_node_names(inherits)
        decl.members = members
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_class(_ attrs: [String], _ mods: [String]) throws -> ClassDecl {
        let tok = try self.expect_kw("class")
        let name = try self.expect_ident("class name").value
        let generics = try self.parse_generic_params_opt()
        var superclass: TypeNode? = nil
        var conformances: [TypeNode] = []
        if self.consume_punct(":") {
            let inherits = try self.parse_inheritance_list()
            if !inherits.isEmpty {
                superclass = inherits[0]
                var rest: [TypeNode] = []
                var k = 1
                while k < inherits.count {
                    rest.append(inherits[k])
                    k += 1
                }
                conformances = rest
            }
        }
        if self.at_kw("where") {
            try self.parse_where_constraints(generics)
        }
        let members = try self.parse_type_members("class")
        let decl = ParsedClassDecl()
        decl.name = name
        decl.generic_params = generics
        if let named_super = superclass as? NamedType {
            decl.superclass = named_super.name
        } else {
            decl.superclass = nil
        }
        decl.superclass_type = superclass
        decl.conformance_types = conformances
        decl.conformances = parser_type_node_names(conformances)
        decl.members = members
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_enum(_ attrs: [String], _ mods: [String]) throws -> EnumDecl {
        let tok = try self.expect_kw("enum")
        let name = try self.expect_ident("enum name").value
        let generics = try self.parse_generic_params_opt()
        var raw_type: TypeNode? = nil
        var conformances: [TypeNode] = []
        if self.consume_punct(":") {
            let inherits = try self.parse_inheritance_list()
            if !inherits.isEmpty, let first = inherits[0] as? NamedType,
                RAW_TYPES.contains(first.name) {
                raw_type = inherits[0]
                var rest: [TypeNode] = []
                var k = 1
                while k < inherits.count {
                    rest.append(inherits[k])
                    k += 1
                }
                conformances = rest
            } else {
                conformances = inherits
            }
        }
        if self.at_kw("where") {
            try self.parse_where_constraints(generics)
        }
        let members_result = try self.parse_enum_members()
        let cases = members_result.0
        let members = members_result.1
        let decl = ParsedEnumDecl()
        decl.name = name
        decl.generic_params = generics
        decl.raw_type = raw_type
        decl.conformance_types = conformances
        decl.conformances = parser_type_node_names(conformances)
        decl.cases = cases
        decl.members = members
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_protocol(_ attrs: [String],
                        _ mods: [String]) throws -> ProtocolDecl {
        let tok = try self.expect_kw("protocol")
        let name = try self.expect_ident("protocol name").value
        let generics = try self.parse_generic_params_opt()
        var inherits: [TypeNode] = []
        if self.consume_punct(":") {
            inherits = try self.parse_inheritance_list()
        }
        if self.at_kw("where") {
            try self.parse_where_constraints(generics)
        }
        let members = try self.parse_type_members("protocol")
        let decl = ParsedProtocolDecl()
        decl.name = name
        decl.inherit_types = inherits
        decl.inherits = parser_type_node_names(inherits)
        decl.members = members
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_extension(_ attrs: [String],
                         _ mods: [String]) throws -> ExtensionDecl {
        let tok = try self.expect_kw("extension")
        let target = try self.parse_type()
        var conformances: [TypeNode] = []
        if self.consume_punct(":") {
            conformances = try self.parse_inheritance_list()
        }
        if self.at_kw("where") {
            try self.parse_where_constraints([])
        }
        let members = try self.parse_type_members("extension")
        let decl = ParsedExtensionDecl()
        decl.target = target
        decl.conformance_types = conformances
        decl.conformances = parser_type_node_names(conformances)
        decl.members = members
        decl.attributes = attrs
        decl.modifiers = mods
        decl.line = tok.line
        decl.col = tok.col
        return decl
    }

    func parse_inheritance_list() throws -> [TypeNode] {
        var items: [TypeNode] = []
        while true {
            items.append(try self.parse_type())
            if self.consume_punct(",") {
                continue
            }
            break
        }
        return items
    }

    func parse_generic_params_opt() throws -> [AstGenericParam] {
        var params: [AstGenericParam] = []
        if !self.at_op("<") {
            return params
        }
        self.advance()
        while true {
            let name = try self.expect_ident("generic parameter").value
            var cons: [String] = []
            if self.consume_punct(":") {
                cons.append(try self.expect_ident("protocol name").value)
                while self.consume_op("&") {
                    cons.append(try self.expect_ident("protocol name").value)
                }
            }
            let param = AstGenericParam()
            param.name = name
            param.constraints = cons
            params.append(param)
            if self.consume_punct(",") {
                continue
            }
            break
        }
        try self.consume_generic_close()
        return params
    }

    func parse_where_constraints(_ generics: [AstGenericParam]) throws {
        try self.expect_kw("where")
        while true {
            if self.at(TOK_IDENT) {
                let name = self.advance().value
                if self.consume_punct(":") {
                    let ty = try self.parse_type()
                    // ``where T: SomeProtocol`` becomes an extra constraint on
                    // generic parameter T (same-type constraints are parsed
                    // but not enforced).
                    if let named = ty as? NamedType {
                        for g in generics {
                            if g.name == name &&
                                !g.constraints.contains(named.name) {
                                g.constraints.append(named.name)
                            }
                        }
                    }
                } else if self.consume_op("==") {
                    _ = try self.parse_type()
                } else {
                    self.error("invalid where clause")
                }
            } else {
                self.error("invalid where clause")
            }
            if self.consume_punct(",") {
                continue
            }
            break
        }
    }

    // ------------------------------------------------------------- members
    func parse_type_members(_ kind: String) throws -> [Decl] {
        var members: [Decl] = []
        try self.expect_punct("{")
        while !self.at_punct("}") {
            while self.consume_punct(";") {
            }
            if self.at_punct("}") {
                break
            }
            let attrs_mods = try self.parse_attrs_mods()
            let attrs = attrs_mods.0
            let mods = attrs_mods.1
            if kind == "enum" && self.at_kw("case") {
                let cases = try self.parse_enum_cases(attrs, mods)
                for c in cases {
                    members.append(c)
                }
                continue
            }
            if kind == "enum" && self.peek().kind == TOK_IDENT &&
                self.peek().value == "indirect" {
                self.advance()
                if self.at_kw("case") {
                    let cases = try self.parse_enum_cases(attrs, mods)
                    for c in cases {
                        members.append(c)
                    }
                    continue
                }
            }
            if self.at_kw("func") {
                members.append(try self.parse_func(attrs, mods,
                                                   kind != "protocol"))
            } else if self.at_kw("init") {
                members.append(try self.parse_init(attrs, mods,
                                                   kind != "protocol"))
            } else if self.at_kw("deinit") {
                members.append(try self.parse_deinit(attrs, mods))
            } else if self.at_kw("var") || self.at_kw("let") {
                members.append(try self.parse_var_decl(attrs, mods))
            } else if self.at_kw("typealias") {
                members.append(try self.parse_typealias(attrs, mods))
            } else if self.at_kw("subscript") {
                members.append(try self.parse_subscript_decl(
                    attrs, mods, kind != "protocol"))
            } else if self.at_kw("struct") {
                members.append(try self.parse_struct(attrs, mods))
            } else if self.at_kw("class") {
                members.append(try self.parse_class(attrs, mods))
            } else if self.at_kw("enum") {
                members.append(try self.parse_enum(attrs, mods))
            } else if self.at_kw("protocol") {
                members.append(try self.parse_protocol(attrs, mods))
            } else {
                self.error("expected a member declaration")
            }
        }
        try self.expect_punct("}")
        return members
    }

    func parse_enum_members() throws -> ([EnumCase], [Decl]) {
        var cases: [EnumCase] = []
        var members: [Decl] = []
        try self.expect_punct("{")
        while !self.at_punct("}") {
            while self.consume_punct(";") {
            }
            if self.at_punct("}") {
                break
            }
            let attrs_mods = try self.parse_attrs_mods()
            let attrs = attrs_mods.0
            let mods = attrs_mods.1
            if self.at_kw("case") {
                let new_cases = try self.parse_enum_cases(attrs, mods)
                for c in new_cases {
                    cases.append(c)
                }
                continue
            }
            if self.peek().kind == TOK_IDENT && self.peek().value == "indirect" {
                self.advance()
                if self.at_kw("case") {
                    let new_cases = try self.parse_enum_cases(attrs, mods)
                    for c in new_cases {
                        cases.append(c)
                    }
                    continue
                }
            }
            if self.at_kw("func") {
                members.append(try self.parse_func(attrs, mods))
            } else if self.at_kw("init") {
                members.append(try self.parse_init(attrs, mods))
            } else if self.at_kw("var") || self.at_kw("let") {
                members.append(try self.parse_var_decl(attrs, mods))
            } else if self.at_kw("subscript") {
                members.append(try self.parse_subscript_decl(attrs, mods))
            } else if self.at_kw("deinit") {
                members.append(try self.parse_deinit(attrs, mods))
            } else if self.at_kw("struct") {
                members.append(try self.parse_struct(attrs, mods))
            } else if self.at_kw("class") {
                members.append(try self.parse_class(attrs, mods))
            } else if self.at_kw("enum") {
                members.append(try self.parse_enum(attrs, mods))
            } else if self.at_kw("protocol") {
                members.append(try self.parse_protocol(attrs, mods))
            } else {
                self.error("expected enum member")
            }
        }
        try self.expect_punct("}")
        return (cases, members)
    }

    func parse_enum_cases(_ attrs: [String],
                          _ mods: [String]) throws -> [EnumCase] {
        try self.expect_kw("case")
        var cases: [EnumCase] = []
        while true {
            let tok = self.peek()
            let name = try self.expect_ident("enum case name").value
            var assoc: [Param] = []
            if self.at_punct("(") {
                assoc = try self.parse_enum_assoc_params()
            }
            var raw: Expr? = nil
            if self.consume_op("=") {
                raw = try self.parse_expression()
            }
            let enum_case = EnumCase()
            enum_case.name = name
            enum_case.assoc_params = assoc
            enum_case.raw_value = raw
            enum_case.attributes = attrs
            enum_case.modifiers = mods
            enum_case.line = tok.line
            enum_case.col = tok.col
            cases.append(enum_case)
            if self.consume_punct(",") {
                continue
            }
            break
        }
        return cases
    }

    // ------------------------------------------------------------ parameters
    func parse_enum_assoc_params() throws -> [Param] {
        try self.expect_punct("(")
        var params: [Param] = []
        if self.at_punct(")") {
            self.advance()
            return params
        }
        var index = 0
        while true {
            var label: String? = nil
            if self.at(TOK_IDENT) && self.peek(1).kind == TOK_PUNCT &&
                self.peek(1).value == ":" {
                label = self.advance().value
                self.advance()
            }
            let ty = try self.parse_type()
            var name = "arg" + String(index)
            if let l = label {
                name = l
            }
            let p = Param()
            p.label = label
            p.name = name
            p.ty = ty
            p.`default` = nil
            p.line = self.peek().line
            p.col = self.peek().col
            params.append(p)
            index += 1
            if self.consume_punct(",") {
                continue
            }
            break
        }
        try self.expect_punct(")")
        return params
    }

    func parse_params(_ allow_defaults: Bool = true) throws -> [Param] {
        try self.expect_punct("(")
        var params: [Param] = []
        if self.at_punct(")") {
            self.advance()
            return params
        }
        while true {
            var label: String? = nil
            var name = ""
            if self.at_ident("_") {
                self.advance()
                name = try self.expect_ident("parameter name").value
                label = nil
            } else {
                let first = try self.expect_ident("parameter name").value
                if (self.at(TOK_IDENT) || self.at_kw("inout")) &&
                    !self.at_kw("inout") {
                    let second = try self.expect_ident("parameter name").value
                    label = first
                    name = second
                } else if self.at(TOK_IDENT) && self.peek(1).kind == TOK_PUNCT &&
                    self.peek(1).value == ":" {
                    let second = try self.expect_ident("parameter name").value
                    label = first
                    name = second
                } else {
                    label = first
                    name = first
                }
            }
            try self.expect_punct(":")
            let ty = try self.parse_type()
            let is_variadic = self.consume_op("...")
            var default_expr: Expr? = nil
            if allow_defaults && !is_variadic && self.consume_op("=") {
                default_expr = try self.parse_expression()
            }
            let is_inout = ty is InoutType
            if is_variadic && is_inout {
                self.error("a variadic parameter cannot be inout")
            }
            let p = Param()
            p.label = label
            p.name = name
            p.ty = ty
            p.`default` = default_expr
            p.is_inout = is_inout
            p.is_variadic = is_variadic
            p.line = self.peek().line
            p.col = self.peek().col
            params.append(p)
            if self.consume_punct(",") {
                continue
            }
            break
        }
        try self.expect_punct(")")
        return params
    }

    // ------------------------------------------------------------- statements
    func parse_block() throws -> [Stmt] {
        try self.expect_punct("{")
        let body = try self.parse_statements_until("}")
        try self.expect_punct("}")
        return body
    }

    func parse_statements_until(_ close: String) throws -> [Stmt] {
        var stmts: [Stmt] = []
        while !self.at_punct(close) {
            if self.at(TOK_EOF) {
                self.error("expected '" + close + "'")
            }
            while self.consume_punct(";") {
            }
            if self.at_punct(close) {
                break
            }
            stmts.append(try self.parse_statement())
        }
        return stmts
    }

    func parse_statement() throws -> Stmt {
        let tok = self.peek()
        if tok.kind == TOK_KEYWORD {
            let v = tok.value
            if v == "let" || v == "var" {
                return try self.parse_local_var()
            }
            if v == "if" {
                return try self.parse_if()
            }
            if v == "guard" {
                return try self.parse_guard()
            }
            if v == "while" {
                return try self.parse_while()
            }
            if v == "repeat" {
                return try self.parse_repeat()
            }
            if v == "for" {
                return try self.parse_for()
            }
            if v == "switch" {
                return try self.parse_switch()
            }
            if v == "return" {
                return try self.parse_return()
            }
            if v == "break" {
                self.advance()
                var label: String? = nil
                if self.at(TOK_IDENT) {
                    label = self.advance().value
                }
                let stmt = BreakStmt()
                stmt.label = label
                stmt.line = tok.line
                stmt.col = tok.col
                return stmt
            }
            if v == "continue" {
                self.advance()
                var label: String? = nil
                if self.at(TOK_IDENT) {
                    label = self.advance().value
                }
                let stmt = ContinueStmt()
                stmt.label = label
                stmt.line = tok.line
                stmt.col = tok.col
                return stmt
            }
            if v == "fallthrough" {
                self.advance()
                let stmt = FallthroughStmt()
                stmt.line = tok.line
                stmt.col = tok.col
                return stmt
            }
            if v == "throw" {
                self.advance()
                let stmt = ThrowStmt()
                stmt.expr = try self.parse_expression()
                stmt.line = tok.line
                stmt.col = tok.col
                return stmt
            }
            if v == "defer" {
                self.advance()
                let stmt = DeferStmt()
                stmt.body = try self.parse_block()
                stmt.line = tok.line
                stmt.col = tok.col
                return stmt
            }
            if v == "do" {
                return try self.parse_do()
            }
            if v == "func" {
                return parser_wrap_decl_stmt(try self.parse_func([], []))
            }
            if v == "typealias" {
                return parser_wrap_decl_stmt(try self.parse_typealias([], []))
            }
            if v == "import" {
                return parser_wrap_decl_stmt(try self.parse_import([], []))
            }
        }
        // labeled statements: ``label: for`` / ``label: while`` ...
        if tok.kind == TOK_IDENT && self.peek(1).kind == TOK_PUNCT &&
            self.peek(1).value == ":" && self.peek(2).kind == TOK_KEYWORD &&
            CONTROL_KEYWORDS.contains(self.peek(2).value) {
            self.advance()
            self.advance()
            let inner = try self.parse_statement()
            let stmt = LabeledStmt()
            stmt.label = tok.value
            stmt.stmt = inner
            stmt.line = tok.line
            stmt.col = tok.col
            return stmt
        }
        let expr = try self.parse_expression()
        let stmt = ExprStmt()
        stmt.expr = expr
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_local_var() throws -> VarStmt {
        let tok = self.peek()
        let is_let = self.at_kw("let")
        self.advance()
        var names: [String] = []
        if self.at_punct("(") {
            self.advance()
            while true {
                if self.at_ident("_") {
                    self.advance()
                    names.append("_")
                } else {
                    names.append(try self.expect_ident("variable name").value)
                }
                if self.consume_punct(",") {
                    continue
                }
                break
            }
            try self.expect_punct(")")
        }
        var name = ""
        if names.isEmpty {
            name = try self.expect_ident("variable name").value
        }
        var ty: TypeNode? = nil
        if self.consume_punct(":") {
            ty = try self.parse_type()
        }
        var init_expr: Expr? = nil
        if self.consume_op("=") {
            init_expr = try self.parse_expression()
        }
        let stmt = VarStmt()
        stmt.name = name
        stmt.is_let = is_let
        stmt.ty = ty
        stmt.`init` = init_expr
        stmt.names = names
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_conditions() throws -> [Node] {
        var items: [Node] = []
        self.no_trailing += 1
        do {
            while true {
                let tok = self.peek()
                if self.at_kw("let") || self.at_kw("var") {
                    let kind = self.advance().value
                    let name_tok = try self.expect_ident("binding name")
                    let name = name_tok.value
                    var expr: Expr? = nil
                    if self.consume_op("=") {
                        expr = try self.parse_expression()
                    } else {
                        // Swift 5.7 shorthand: ``if let value { ... }``
                        let ident = Ident()
                        ident.name = name
                        ident.line = name_tok.line
                        ident.col = name_tok.col
                        expr = ident
                    }
                    let item = CondBinding()
                    item.kind = kind
                    item.name = name
                    item.expr = expr
                    item.line = tok.line
                    item.col = tok.col
                    items.append(item)
                } else if self.at_kw("case") {
                    self.advance()
                    let pat = try self.parse_case_pattern()
                    try self.expect_op("=")
                    let expr = try self.parse_expression()
                    let item = CaseCond()
                    item.pattern = pat
                    item.expr = expr
                    item.line = tok.line
                    item.col = tok.col
                    items.append(item)
                } else {
                    let expr = try self.parse_expression()
                    let item = CondExpr()
                    item.expr = expr
                    item.line = tok.line
                    item.col = tok.col
                    items.append(item)
                }
                if self.consume_punct(",") {
                    continue
                }
                break
            }
        } catch let e as Backtrack {
            self.no_trailing -= 1
            throw e
        } catch let e as CompileError {
            self.no_trailing -= 1
            throw e
        }
        self.no_trailing -= 1
        return items
    }

    func parse_if() throws -> IfStmt {
        let tok = try self.expect_kw("if")
        let conds = try self.parse_conditions()
        let body = try self.parse_block()
        var else_body: [Stmt] = []
        if self.consume_kw("else") {
            if self.at_kw("if") {
                else_body = [try self.parse_if()]
            } else {
                else_body = try self.parse_block()
            }
        }
        let stmt = IfStmt()
        stmt.conditions = conds
        stmt.then_body = body
        stmt.else_body = else_body
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_guard() throws -> GuardStmt {
        let tok = try self.expect_kw("guard")
        let conds = try self.parse_conditions()
        try self.expect_kw("else")
        let body = try self.parse_block()
        let stmt = GuardStmt()
        stmt.conditions = conds
        stmt.else_body = body
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_while() throws -> WhileStmt {
        let tok = try self.expect_kw("while")
        let conds = try self.parse_conditions()
        let body = try self.parse_block()
        let stmt = WhileStmt()
        stmt.conditions = conds
        stmt.body = body
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_repeat() throws -> RepeatStmt {
        let tok = try self.expect_kw("repeat")
        let body = try self.parse_block()
        try self.expect_kw("while")
        var cond = Expr()
        self.no_trailing += 1
        do {
            cond = try self.parse_expression()
        } catch let e as Backtrack {
            self.no_trailing -= 1
            throw e
        } catch let e as CompileError {
            self.no_trailing -= 1
            throw e
        }
        self.no_trailing -= 1
        let stmt = RepeatStmt()
        stmt.body = body
        stmt.condition = cond
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_for() throws -> ForStmt {
        let tok = try self.expect_kw("for")
        var names: [String] = []
        var pattern: Pattern? = nil
        if self.at_kw("case") {
            self.advance()
            pattern = try self.parse_case_pattern()
        } else if self.at_ident("_") {
            self.advance()
            names = ["_"]
        } else if self.at_punct("(") {
            self.advance()
            while true {
                if self.at_ident("_") {
                    self.advance()
                    names.append("_")
                } else {
                    names.append(try self.expect_ident("loop variable").value)
                }
                if self.consume_punct(",") {
                    continue
                }
                break
            }
            try self.expect_punct(")")
        } else {
            names = [try self.expect_ident("loop variable").value]
        }
        try self.expect_kw("in")
        var iterable = Expr()
        var where_cond: Expr? = nil
        self.no_trailing += 1
        do {
            iterable = try self.parse_expression()
            if self.at_kw("where") {
                self.advance()
                where_cond = try self.parse_expression()
            }
        } catch let e as Backtrack {
            self.no_trailing -= 1
            throw e
        } catch let e as CompileError {
            self.no_trailing -= 1
            throw e
        }
        self.no_trailing -= 1
        let body = try self.parse_block()
        let stmt = ForStmt()
        stmt.names = names
        stmt.iterable = iterable
        stmt.where_cond = where_cond
        stmt.body = body
        stmt.pattern = pattern
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_switch() throws -> SwitchStmt {
        let tok = try self.expect_kw("switch")
        var subject = Expr()
        self.no_trailing += 1
        do {
            subject = try self.parse_expression()
        } catch let e as Backtrack {
            self.no_trailing -= 1
            throw e
        } catch let e as CompileError {
            self.no_trailing -= 1
            throw e
        }
        self.no_trailing -= 1
        try self.expect_punct("{")
        var cases: [CaseClause] = []
        while !self.at_punct("}") {
            while self.consume_punct(";") {
            }
            if self.at_punct("}") {
                break
            }
            let ctok = self.peek()
            if self.at_kw("case") {
                self.advance()
                let patterns = try self.parse_case_patterns()
                var where_cond: Expr? = nil
                if self.at_kw("where") {
                    self.advance()
                    self.no_trailing += 1
                    do {
                        where_cond = try self.parse_expression()
                    } catch let e as Backtrack {
                        self.no_trailing -= 1
                        throw e
                    } catch let e as CompileError {
                        self.no_trailing -= 1
                        throw e
                    }
                    self.no_trailing -= 1
                }
                try self.expect_punct(":")
                let body = try self.parse_case_body()
                let clause = CaseClause()
                clause.patterns = patterns
                clause.where_cond = where_cond
                clause.body = body
                clause.line = ctok.line
                clause.col = ctok.col
                cases.append(clause)
            } else if self.at_kw("default") {
                self.advance()
                if self.at_kw("where") {
                    self.error("'default where' is not valid Swift")
                }
                try self.expect_punct(":")
                let body = try self.parse_case_body()
                let clause = CaseClause()
                clause.patterns = []
                clause.is_default = true
                clause.body = body
                clause.line = ctok.line
                clause.col = ctok.col
                cases.append(clause)
            } else {
                self.error("expected 'case' or 'default' in switch")
            }
        }
        try self.expect_punct("}")
        let stmt = SwitchStmt()
        stmt.subject = subject
        stmt.cases = cases
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_case_body() throws -> [Stmt] {
        var stmts: [Stmt] = []
        while !self.at_punct("}") && !self.at_kw("case") &&
            !self.at_kw("default") {
            if self.at(TOK_EOF) {
                self.error("expected '}'")
            }
            while self.consume_punct(";") {
            }
            if self.at_punct("}") || self.at_kw("case") || self.at_kw("default") {
                break
            }
            stmts.append(try self.parse_statement())
        }
        return stmts
    }

    func parse_case_patterns() throws -> [Pattern] {
        var pats: [Pattern] = []
        pats.append(try self.parse_case_pattern())
        while self.consume_punct(",") {
            pats.append(try self.parse_case_pattern())
        }
        return pats
    }

    func parse_case_pattern() throws -> Pattern {
        let tok = self.peek()
        var declared_kind: String? = nil
        if self.at_kw("let") || self.at_kw("var") {
            declared_kind = self.advance().value
        }
        if self.at_punct(".") {
            self.advance()
            let name = try self.expect_ident("enum case name").value
            var bindings: [AstCaseBinding] = []
            var has_parens = false
            if self.at_punct("(") {
                has_parens = true
                self.advance()
                if !self.at_punct(")") {
                    while true {
                        var label: String? = nil
                        var bkind = "let"
                        if let dk = declared_kind {
                            bkind = dk
                        }
                        var bname: String? = nil
                        // optional label: ``label: let x``
                        if self.at(TOK_IDENT) && self.peek(1).kind == TOK_PUNCT &&
                            self.peek(1).value == ":" {
                            label = self.advance().value
                            self.advance()
                        }
                        if self.at_kw("let") || self.at_kw("var") {
                            bkind = self.advance().value
                        }
                        if self.at_ident("_") {
                            self.advance()
                            bname = nil
                        } else {
                            bname = try self.expect_ident("binding name").value
                        }
                        let binding = AstCaseBinding()
                        binding.label = label
                        binding.name = bname
                        binding.kind = bkind
                        bindings.append(binding)
                        if self.consume_punct(",") {
                            continue
                        }
                        break
                    }
                }
                try self.expect_punct(")")
            }
            let pat = EnumCasePattern()
            pat.case_name = name
            pat.bindings = bindings
            pat.has_parens = has_parens
            pat.line = tok.line
            pat.col = tok.col
            if self.at_op("?") {
                self.advance()
                pat.optional_unwrap = true
            }
            return pat
        }
        if declared_kind != nil {
            if self.at_ident("_") {
                self.advance()
                let pat = WildcardPattern()
                pat.line = tok.line
                pat.col = tok.col
                return pat
            }
            let name = try self.expect_ident("binding name").value
            let pat = BindingPattern()
            pat.kind = declared_kind ?? "let"
            pat.name = name
            pat.line = tok.line
            pat.col = tok.col
            if self.at_op("?") {
                self.advance()
                pat.optional_unwrap = true
            }
            return pat
        }
        if self.at_ident("_") {
            self.advance()
            let pat = WildcardPattern()
            pat.line = tok.line
            pat.col = tok.col
            return pat
        }
        if self.at_kw("is") {
            self.advance()
            let ty = try self.parse_type()
            let pat = IsPattern()
            pat.ty = ty
            pat.line = tok.line
            pat.col = tok.col
            return pat
        }
        let expr = try self.parse_expression()
        if let binary = expr as? BinaryExpr {
            if binary.op == "..." || binary.op == "..<" {
                let pat = RangePattern()
                pat.low = binary.left
                pat.high = binary.right
                pat.closed = binary.op == "..."
                pat.line = tok.line
                pat.col = tok.col
                return pat
            }
        }
        if let ident = expr as? Ident {
            if ident.name == "_" {
                let pat = WildcardPattern()
                pat.line = tok.line
                pat.col = tok.col
                return pat
            }
        }
        let pat = LiteralPattern()
        pat.expr = expr
        pat.line = tok.line
        pat.col = tok.col
        return pat
    }

    func parse_return() throws -> ReturnStmt {
        let tok = try self.expect_kw("return")
        let nxt = self.peek()
        var expr: Expr? = nil
        if !(nxt.kind == TOK_EOF ||
             (nxt.kind == TOK_PUNCT && nxt.value == "}") ||
             nxt.line > tok.line) {
            expr = try self.parse_expression()
        }
        let stmt = ReturnStmt()
        stmt.expr = expr
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_do() throws -> DoStmt {
        let tok = try self.expect_kw("do")
        let body = try self.parse_block()
        var catches: [CatchClause] = []
        while self.at_kw("catch") {
            catches.append(try self.parse_catch())
        }
        let stmt = DoStmt()
        stmt.body = body
        stmt.catches = catches
        stmt.line = tok.line
        stmt.col = tok.col
        return stmt
    }

    func parse_catch() throws -> CatchClause {
        let tok = try self.expect_kw("catch")
        var patterns: [Node] = []
        var name: String? = nil
        var is_default = false
        var where_cond: Expr? = nil
        if !self.at_punct("{") {
            if self.at_kw("let") || self.at_kw("var") {
                self.advance()
                name = try self.expect_ident("error binding").value
                if self.at_kw("as") {
                    self.advance()
                    patterns.append(try self.parse_type())
                }
            } else {
                var parts: [String] = []
                parts.append(try self.expect_ident("error type").value)
                while self.consume_punct(".") {
                    parts.append(try self.expect_ident("error case").value)
                }
                if parts.count == 1 {
                    let named = NamedType()
                    named.name = parts[0]
                    named.line = tok.line
                    named.col = tok.col
                    patterns.append(named)
                } else if parts.count == 2 {
                    var bindings: [AstCaseBinding] = []
                    if self.at_punct("(") {
                        self.advance()
                        if !self.at_punct(")") {
                            while true {
                                var bkind = "let"
                                if self.at_kw("let") || self.at_kw("var") {
                                    bkind = self.advance().value
                                }
                                let binding = AstCaseBinding()
                                binding.label = nil
                                binding.kind = bkind
                                if self.at_ident("_") {
                                    self.advance()
                                    binding.name = nil
                                } else {
                                    binding.name = try self.expect_ident(
                                        "binding name").value
                                }
                                bindings.append(binding)
                                if self.consume_punct(",") {
                                    continue
                                }
                                break
                            }
                        }
                        try self.expect_punct(")")
                    }
                    let pat = EnumCasePattern()
                    pat.case_name = parts[0] + "." + parts[1]
                    pat.bindings = bindings
                    pat.has_parens = !bindings.isEmpty
                    pat.line = tok.line
                    pat.col = tok.col
                    patterns.append(pat)
                } else {
                    self.error("invalid catch pattern")
                }
            }
            if self.at_kw("where") {
                self.advance()
                self.no_trailing += 1
                do {
                    where_cond = try self.parse_expression()
                } catch let e as Backtrack {
                    self.no_trailing -= 1
                    throw e
                } catch let e as CompileError {
                    self.no_trailing -= 1
                    throw e
                }
                self.no_trailing -= 1
            }
        } else {
            is_default = true
        }
        let body = try self.parse_block()
        let clause = CatchClause()
        clause.patterns = patterns
        clause.name = name
        clause.body = body
        clause.is_default = is_default
        clause.line = tok.line
        clause.col = tok.col
        return clause
    }

    // ------------------------------------------------------------ expressions
    func parse_expression() throws -> Expr {
        return try self.parse_binary(1.0)
    }

    func parse_binary(_ min_prec: Double) throws -> Expr {
        var left = try self.parse_unary()
        while true {
            let tok = self.peek()
            if tok.kind == TOK_KEYWORD &&
                (tok.value == "as" || tok.value == "is") {
                if CAST_PREC < min_prec {
                    break
                }
                self.advance()
                if tok.value == "as" {
                    var mode = "as"
                    if self.at_op("?") {
                        self.advance()
                        mode = "as?"
                    } else if self.at_op("!") {
                        self.advance()
                        mode = "as!"
                    }
                    let ty = try self.parse_type()
                    let cast = CastExpr()
                    cast.expr = left
                    cast.ty = ty
                    cast.mode = mode
                    cast.line = tok.line
                    cast.col = tok.col
                    left = cast
                } else {
                    let ty = try self.parse_type()
                    let check = TypeCheckExpr()
                    check.expr = left
                    check.ty = ty
                    check.line = tok.line
                    check.col = tok.col
                    left = check
                }
                continue
            }
            if tok.kind != TOK_OP {
                break
            }
            let op = tok.value
            if op == "?" {
                let nxt = self.peek(1)
                if nxt.kind == TOK_PUNCT &&
                    (nxt.value == "." || nxt.value == "[" || nxt.value == "(") {
                    break
                }
            }
            if self.prec[op] == nil {
                break
            }
            let prec = self.prec[op]!
            if prec < min_prec {
                break
            }
            if op == "?" {
                // ternary conditional
                self.advance()
                let then_expr = try self.parse_binary(3.0)
                try self.expect_punct(":")
                let else_expr = try self.parse_binary(2.0)
                let ternary = TernaryExpr()
                ternary.cond = left
                ternary.then_expr = then_expr
                ternary.else_expr = else_expr
                ternary.line = tok.line
                ternary.col = tok.col
                left = ternary
                continue
            }
            self.advance()
            var next_min = prec + 0.000001
            if self.right_assoc.contains(op) {
                next_min = prec
            }
            let right = try self.parse_binary(next_min)
            if ASSIGN_OPS.contains(op) {
                let assign = AssignExpr()
                assign.target = left
                assign.op = op
                assign.value = right
                assign.line = tok.line
                assign.col = tok.col
                left = assign
            } else {
                let binary = BinaryExpr()
                binary.op = op
                binary.left = left
                binary.right = right
                binary.line = tok.line
                binary.col = tok.col
                left = binary
            }
        }
        return left
    }

    func parse_unary() throws -> Expr {
        let tok = self.peek()
        if tok.kind == TOK_OP && self.prefix_ops.contains(tok.value) &&
            !(tok.value == "!" || tok.value == "-" || tok.value == "+" ||
              tok.value == "~" || tok.value == "&" || tok.value == "&+") {
            self.advance()
            let operand = try self.parse_unary()
            let unary = UnaryExpr()
            unary.op = tok.value
            unary.operand = operand
            unary.line = tok.line
            unary.col = tok.col
            return unary
        }
        if tok.kind == TOK_OP &&
            (tok.value == "!" || tok.value == "-" || tok.value == "+" ||
             tok.value == "~" || tok.value == "&" || tok.value == "&+") {
            self.advance()
            let operand = try self.parse_unary()
            let unary = UnaryExpr()
            unary.op = tok.value
            unary.operand = operand
            unary.line = tok.line
            unary.col = tok.col
            return unary
        }
        if tok.kind == TOK_KEYWORD && tok.value == "try" {
            self.advance()
            var mode = "try"
            if self.at_op("?") {
                self.advance()
                mode = "try?"
            } else if self.at_op("!") {
                self.advance()
                mode = "try!"
            }
            let operand = try self.parse_unary()
            let try_expr = TryExpr()
            try_expr.mode = mode
            try_expr.expr = operand
            try_expr.line = tok.line
            try_expr.col = tok.col
            return try_expr
        }
        if tok.kind == TOK_KEYWORD && tok.value == "await" {
            self.error("'await' is not supported: Swim has no concurrency yet")
        }
        return try self.parse_postfix()
    }

    func parse_postfix() throws -> Expr {
        var expr = try self.parse_primary()
        while true {
            let tok = self.peek()
            if tok.kind == TOK_PUNCT && tok.value == "." {
                self.advance()
                let name = try self.parse_member_name()
                let member = MemberExpr()
                member.base = expr
                member.name = name
                member.optional = false
                member.line = tok.line
                member.col = tok.col
                expr = member
                continue
            }
            if tok.kind == TOK_OP && tok.value == "?" &&
                self.peek(1).kind == TOK_PUNCT {
                let nxt = self.peek(1).value
                if nxt == "." {
                    self.advance()
                    self.advance()
                    let name = try self.parse_member_name()
                    let member = MemberExpr()
                    member.base = expr
                    member.name = name
                    member.optional = true
                    member.line = tok.line
                    member.col = tok.col
                    expr = member
                    continue
                }
                if nxt == "[" {
                    self.advance()
                    let sub = try self.parse_subscript()
                    sub.optional = true
                    sub.base = expr
                    expr = sub
                    continue
                }
                if nxt == "(" {
                    self.advance()
                    let call = try self.parse_call_args(expr)
                    call.line = tok.line
                    call.col = tok.col
                    expr = call
                    // optional call: the AST has no `optional_call` field
                    // (nothing reads one); nothing to record.
                    continue
                }
            }
            if tok.kind == TOK_PUNCT && tok.value == "(" {
                expr = try self.parse_call_args(expr)
                continue
            }
            if tok.kind == TOK_PUNCT && tok.value == "[" {
                let sub = try self.parse_subscript()
                sub.base = expr
                expr = sub
                continue
            }
            if tok.kind == TOK_OP && self.postfix_ops.contains(tok.value) {
                self.advance()
                let post = PostfixExpr()
                post.op = tok.value
                post.operand = expr
                post.line = tok.line
                post.col = tok.col
                expr = post
                continue
            }
            if tok.kind == TOK_OP && tok.value == "!" {
                // postfix force unwrap (``a!``); ``a!=b`` lexes as a single
                // token
                self.advance()
                let force = ForceExpr()
                force.operand = expr
                force.line = tok.line
                force.col = tok.col
                expr = force
                continue
            }
            if tok.kind == TOK_PUNCT && tok.value == "{" &&
                self.no_trailing == 0 && !self._starts_accessor_block() &&
                self._is_trailing_target(expr) {
                let closure = try self.parse_closure()
                var handled = false
                if let call = expr as? CallExpr {
                    if call.trailing_closure == nil {
                        call.trailing_closure = closure
                        handled = true
                    }
                }
                if !handled {
                    let call = CallExpr()
                    call.callee = expr
                    call.args = []
                    call.trailing_closure = closure
                    call.line = tok.line
                    call.col = tok.col
                    expr = call
                }
                continue
            }
            if tok.kind == TOK_OP && tok.value == "<" && expr is Ident {
                if let generic_args = try self.try_parse_explicit_generic_call() {
                    let call = try self.parse_call_args(expr)
                    call.generic_args = generic_args
                    expr = call
                    continue
                }
                if let type_args = try self.try_parse_type_args_then_member() {
                    var ref_name = ""
                    if let ident = expr as? Ident {
                        ref_name = ident.name
                    }
                    let gen_ref = GenericRefExpr()
                    gen_ref.name = ref_name
                    gen_ref.args = type_args
                    gen_ref.line = tok.line
                    gen_ref.col = tok.col
                    expr = gen_ref
                    continue
                }
            }
            break
        }
        return expr
    }

    // The node kinds that can take a trailing closure: CallExpr, MemberExpr,
    // Ident, SubscriptExpr, TryExpr, ForceExpr.
    func _is_trailing_target(_ expr: Expr) -> Bool {
        if expr is CallExpr {
            return true
        }
        if expr is MemberExpr {
            return true
        }
        if expr is Ident {
            return true
        }
        if expr is SubscriptExpr {
            return true
        }
        if expr is TryExpr {
            return true
        }
        if expr is ForceExpr {
            return true
        }
        return false
    }

    func try_parse_type_args_then_member() throws -> [TypeNode]? {
        let save = self.pos
        do {
            if !self.at_op("<") {
                return nil
            }
            self.advance()
            var args: [TypeNode] = []
            if !self.at_op(">") {
                while true {
                    args.append(try self.parse_type())
                    if self.consume_punct(",") {
                        continue
                    }
                    break
                }
            }
            try self.consume_generic_close()
            let nxt = self.peek()
            if !(nxt.kind == TOK_PUNCT &&
                 (nxt.value == "." || nxt.value == "(")) {
                throw Backtrack()
            }
            return args
        } catch let e as Backtrack {
            self.pos = save
            return nil
        } catch let e as CompileError {
            self.pos = save
            return nil
        }
        return nil
    }

    // True for a ``{ get/set/willSet/didSet ... }`` brace.  Used to keep
    // ``var x = makeValue() { didSet { ... } }`` from treating the observer
    // block as a trailing closure.
    func _starts_accessor_block() -> Bool {
        if !self.at_punct("{") {
            return false
        }
        let nxt = self.peek(1)
        if nxt.kind != TOK_IDENT ||
            !(nxt.value == "get" || nxt.value == "set" ||
              nxt.value == "willSet" || nxt.value == "didSet") {
            return false
        }
        let after = self.peek(2)
        if after.kind == TOK_PUNCT && after.value == "{" {
            return true
        }
        if (nxt.value == "willSet" || nxt.value == "didSet") &&
            after.kind == TOK_PUNCT && after.value == "(" {
            return true
        }
        return false
    }

    func parse_member_name() throws -> String {
        let tok = self.peek()
        if tok.kind == TOK_IDENT {
            return self.advance().value
        }
        if tok.kind == TOK_NUMBER {
            return self.advance().value
        }
        if tok.kind == TOK_KEYWORD && MEMBER_CONTEXTUAL.contains(tok.value) {
            return self.advance().value
        }
        if tok.kind == TOK_KEYWORD &&
            (tok.value == "init" || tok.value == "self") {
            return self.advance().value
        }
        self.error("expected member name")
        return ""
    }

    // Speculatively parse ``<T, U>`` followed by ``(`` for ``Foo<T>(...)``.
    func try_parse_explicit_generic_call() throws -> [TypeNode]? {
        let save = self.pos
        do {
            if !self.at_op("<") {
                return nil
            }
            self.advance()
            var args: [TypeNode] = []
            if self.at_op(">") {
                try self.consume_generic_close()
            } else {
                while true {
                    args.append(try self.parse_type())
                    if self.consume_punct(",") {
                        continue
                    }
                    break
                }
                try self.consume_generic_close()
            }
            if !self.at_punct("(") {
                throw Backtrack()
            }
            return args
        } catch let e as Backtrack {
            self.pos = save
            return nil
        } catch let e as CompileError {
            self.pos = save
            return nil
        }
        return nil
    }

    func parse_subscript() throws -> SubscriptExpr {
        let tok = try self.expect_punct("[")
        var args: [CallArg] = []
        if !self.at_punct("]") {
            while true {
                var label: String? = nil
                if (self.at(TOK_IDENT) || self.at(TOK_KEYWORD)) &&
                    self.peek(1).kind == TOK_PUNCT &&
                    self.peek(1).value == ":" {
                    label = self.advance().value
                    self.advance()
                }
                let arg = CallArg()
                arg.label = label
                arg.expr = try self.parse_expression()
                arg.line = self.peek().line
                arg.col = self.peek().col
                args.append(arg)
                if self.consume_punct(",") {
                    continue
                }
                break
            }
        }
        try self.expect_punct("]")
        let sub = SubscriptExpr()
        sub.args = args
        sub.line = tok.line
        sub.col = tok.col
        return sub
    }

    func parse_call_args(_ callee: Expr? = nil) throws -> CallExpr {
        let tok = try self.expect_punct("(")
        var args: [CallArg] = []
        if !self.at_punct(")") {
            while true {
                var label: String? = nil
                // label detection (identifier or keyword followed by ':')
                if (self.at(TOK_IDENT) || self.at(TOK_KEYWORD)) &&
                    self.peek(1).kind == TOK_PUNCT &&
                    self.peek(1).value == ":" {
                    label = self.advance().value
                    self.advance()
                }
                let expr = try self.parse_expression()
                let arg = CallArg()
                arg.label = label
                arg.expr = expr
                arg.line = expr.line
                arg.col = expr.col
                args.append(arg)
                if self.consume_punct(",") {
                    continue
                }
                break
            }
        }
        try self.expect_punct(")")
        let call = CallExpr()
        call.callee = callee
        call.args = args
        call.line = tok.line
        call.col = tok.col
        return call
    }

    func parse_primary() throws -> Expr {
        let tok = self.peek()
        if tok.kind == TOK_NUMBER {
            self.advance()
            let text = tok.value
            let lower = text.lowercased()
            let is_float = text.contains(".") ||
                (lower.contains("e") && !lower.hasPrefix("0x"))
            if is_float {
                let lit = FloatLit()
                lit.text = text
                lit.line = tok.line
                lit.col = tok.col
                return lit
            }
            let lit = IntLit()
            lit.text = text
            lit.line = tok.line
            lit.col = tok.col
            return lit
        }
        if tok.kind == TOK_STRING {
            self.advance()
            var parts: [AstStringPart] = []
            for part in tok.parts {
                if part.kind == "text" {
                    let out_part = AstStringPart()
                    out_part.kind = "text"
                    out_part.text = part.text
                    parts.append(out_part)
                } else {
                    let sub = try Parser(src: part.text, filename: self.filename)
                    sub.pos = 0
                    var expr = Expr()
                    do {
                        expr = try sub.parse_expression()
                    } catch let e as CompileError {
                        var e2 = e
                        e2.line = part.line
                        e2.col = part.col
                        throw e2
                    }
                    if !sub.at(TOK_EOF) {
                        throw CompileError(message: "invalid expression in " +
                                           "string interpolation",
                                           filename: self.filename,
                                           line: part.line, col: part.col)
                    }
                    let out_part = AstStringPart()
                    out_part.kind = "expr"
                    out_part.expr = expr
                    parts.append(out_part)
                }
            }
            let lit = StringLit()
            lit.parts = parts
            lit.line = tok.line
            lit.col = tok.col
            return lit
        }
        if tok.kind == TOK_KEYWORD {
            let v = tok.value
            if v == "true" || v == "false" {
                self.advance()
                let lit = BoolLit()
                lit.value = v == "true"
                lit.line = tok.line
                lit.col = tok.col
                return lit
            }
            if v == "nil" {
                self.advance()
                let lit = NilLit()
                lit.line = tok.line
                lit.col = tok.col
                return lit
            }
            if v == "self" {
                self.advance()
                let expr = SelfExpr()
                expr.line = tok.line
                expr.col = tok.col
                return expr
            }
            if v == "super" {
                self.advance()
                let expr = SuperExpr()
                expr.line = tok.line
                expr.col = tok.col
                return expr
            }
            if v == "await" {
                self.advance()
                return try self.parse_primary()
            }
        }
        if tok.kind == TOK_IDENT {
            self.advance()
            let expr = Ident()
            expr.name = tok.value
            expr.line = tok.line
            expr.col = tok.col
            return expr
        }
        if tok.kind == TOK_PUNCT {
            let v = tok.value
            if v == "#" {
                self.advance()
                let name_tok = self.peek()
                if !(name_tok.kind == TOK_IDENT ||
                     name_tok.kind == TOK_KEYWORD) {
                    self.error("expected a compiler literal after '#'")
                }
                self.advance()
                let literal = name_tok.value
                if !(literal == "file" || literal == "line" ||
                     literal == "column" || literal == "function") {
                    self.error("unsupported compiler literal '#" + literal +
                               "'; Swim supports #file, #line, #column and " +
                               "#function")
                }
                let lit = MagicLit()
                lit.kind = literal
                lit.line = tok.line
                lit.col = tok.col
                return lit
            }
            if v == "[" {
                if let type_ctor = try self.try_parse_collection_type_constructor() {
                    return type_ctor
                }
                return try self.parse_collection_literal()
            }
            if v == "(" {
                return try self.parse_tuple_or_paren()
            }
            if v == "{" {
                return try self.parse_closure()
            }
            if v == "." {
                self.advance()
                let name = try self.expect_ident("case name").value
                var args: [CallArg] = []
                if self.at_punct("(") {
                    let ident = Ident()
                    ident.name = name
                    ident.line = tok.line
                    ident.col = tok.col
                    let call = try self.parse_call_args(ident)
                    args = call.args
                }
                let ref = CaseRefExpr()
                ref.name = name
                ref.args = args
                ref.line = tok.line
                ref.col = tok.col
                return ref
            }
        }
        self.error("unexpected token " + parser_token_value_repr(tok) +
                   " in expression")
        let lit = NilLit()
        lit.line = tok.line
        lit.col = tok.col
        return lit
    }

    func try_parse_collection_type_constructor() throws -> Expr? {
        let save = self.pos
        do {
            try self.expect_punct("[")
            let first = try self.parse_type()
            var args: [TypeNode] = [first]
            if self.consume_punct(":") {
                args.append(try self.parse_type())
            }
            try self.expect_punct("]")
            if !self.at_punct("(") {
                throw Backtrack()
            }
            let ident = Ident()
            if args.count == 1 {
                ident.name = "Array"
            } else {
                ident.name = "Dictionary"
            }
            ident.line = self.peek().line
            ident.col = self.peek().col
            let call = try self.parse_call_args(ident)
            call.generic_args = args
            return call
        } catch let e as Backtrack {
            self.pos = save
            return nil
        } catch let e as CompileError {
            self.pos = save
            return nil
        }
        return nil
    }

    func parse_collection_literal() throws -> Expr {
        let tok = try self.expect_punct("[")
        if self.at_punct("]") {
            self.advance()
            let lit = ArrayLit()
            lit.items = []
            lit.line = tok.line
            lit.col = tok.col
            return lit
        }
        if self.at_punct(":") {
            self.advance()
            try self.expect_punct("]")
            let lit = DictLit()
            lit.pairs = []
            lit.line = tok.line
            lit.col = tok.col
            return lit
        }
        let first = try self.parse_expression()
        if self.consume_punct(":") {
            let value = try self.parse_expression()
            var pairs: [AstDictPair] = []
            let first_pair = AstDictPair()
            first_pair.key = first
            first_pair.value = value
            pairs.append(first_pair)
            while self.consume_punct(",") {
                if self.at_punct("]") {
                    break
                }
                let k = try self.parse_expression()
                try self.expect_punct(":")
                let v = try self.parse_expression()
                let pair = AstDictPair()
                pair.key = k
                pair.value = v
                pairs.append(pair)
            }
            try self.expect_punct("]")
            let lit = DictLit()
            lit.pairs = pairs
            lit.line = tok.line
            lit.col = tok.col
            return lit
        }
        var items: [Expr] = []
        items.append(first)
        while self.consume_punct(",") {
            if self.at_punct("]") {
                break
            }
            items.append(try self.parse_expression())
        }
        try self.expect_punct("]")
        let lit = ArrayLit()
        lit.items = items
        lit.line = tok.line
        lit.col = tok.col
        return lit
    }

    func parse_tuple_or_paren() throws -> Expr {
        let tok = try self.expect_punct("(")
        if self.at_punct(")") {
            self.advance()
            let lit = TupleLit()
            lit.items = []
            lit.line = tok.line
            lit.col = tok.col
            return lit
        }
        var items: [AstTupleLitItem] = []
        while true {
            var label: String? = nil
            if self.at(TOK_IDENT) && self.peek(1).kind == TOK_PUNCT &&
                self.peek(1).value == ":" {
                label = self.advance().value
                self.advance()
            }
            let expr = try self.parse_expression()
            let item = AstTupleLitItem()
            item.label = label
            item.expr = expr
            items.append(item)
            if self.consume_punct(",") {
                if self.at_punct(")") {
                    break
                }
                continue
            }
            break
        }
        try self.expect_punct(")")
        if items.count == 1 && items[0].label == nil {
            if let only = items[0].expr {
                return only
            }
        }
        let lit = TupleLit()
        lit.items = items
        lit.line = tok.line
        lit.col = tok.col
        return lit
    }

    // --------------------------------------------------------------- closures
    func parse_closure() throws -> ClosureExpr {
        let tok = try self.expect_punct("{")
        var params: [ClosureParam] = []
        var ret_type: TypeNode? = nil
        var has_signature = false
        // capture list
        if self.at_punct("[") {
            let save = self.pos
            do {
                try self.skip_balanced("[", "]")
                if let sig = try self.try_closure_signature() {
                    params = sig.params
                    ret_type = sig.ret_type
                    has_signature = true
                } else {
                    self.pos = save
                }
            } catch let e as CompileError {
                self.pos = save
            }
        }
        if !has_signature {
            if let sig = try self.try_closure_signature() {
                params = sig.params
                ret_type = sig.ret_type
                has_signature = true
            }
        }

        let body = try self.parse_statements_until("}")
        try self.expect_punct("}")
        var implicit_return = false
        var return_allowed = true
        if let rt = ret_type {
            if let named = rt as? NamedType {
                if named.name == "Void" {
                    return_allowed = false
                }
            }
        }
        if return_allowed {
            if body.count == 1 {
                if let only = body[0] as? ExprStmt {
                    var is_assign = false
                    if let e = only.expr {
                        if e is AssignExpr {
                            is_assign = true
                        }
                    }
                    if !is_assign {
                        implicit_return = true
                    }
                }
            }
        }
        var uses_implicit_params = false
        for p in params {
            if p.name.hasPrefix("$") {
                uses_implicit_params = true
            }
        }
        let closure = ClosureExpr()
        closure.params = params
        closure.ret_type = ret_type
        closure.body = body
        closure.implicit_return = implicit_return
        closure.has_signature = has_signature
        closure.uses_implicit_params = uses_implicit_params
        closure.line = tok.line
        closure.col = tok.col
        return closure
    }

    func try_closure_signature() throws -> ClosureSignature? {
        let save = self.pos
        do {
            var params: [ClosureParam] = []
            var ret_type: TypeNode? = nil
            if self.at_punct("(") {
                self.advance()
                if !self.at_punct(")") {
                    while true {
                        let name = try self.expect_ident("closure parameter").value
                        var ty: TypeNode? = nil
                        if self.consume_punct(":") {
                            ty = try self.parse_type()
                        }
                        let p = ClosureParam()
                        p.name = name
                        p.ty = ty
                        p.line = self.peek().line
                        p.col = self.peek().col
                        params.append(p)
                        if self.consume_punct(",") {
                            continue
                        }
                        break
                    }
                }
                try self.expect_punct(")")
                if self.at_op("->") {
                    self.advance()
                    ret_type = try self.parse_type()
                }
                if !self.at_kw("in") {
                    throw Backtrack()
                }
                self.advance()
                let sig = ClosureSignature()
                sig.params = params
                sig.ret_type = ret_type
                return sig
            }
            if self.at(TOK_IDENT) {
                if !(self.peek(1).kind == TOK_PUNCT &&
                     (self.peek(1).value == "," || self.peek(1).value == ":")) &&
                    !self.at_kw("in") {
                    // single ident followed by ``in``
                    if self.peek(1).kind != TOK_KEYWORD ||
                        self.peek(1).value != "in" {
                        throw Backtrack()
                    }
                }
                while true {
                    let name = try self.expect_ident("closure parameter").value
                    var ty: TypeNode? = nil
                    if self.consume_punct(":") {
                        ty = try self.parse_type()
                    }
                    let p = ClosureParam()
                    p.name = name
                    p.ty = ty
                    p.line = self.peek().line
                    p.col = self.peek().col
                    params.append(p)
                    if self.consume_punct(",") {
                        continue
                    }
                    break
                }
                if self.at_op("->") {
                    self.advance()
                    ret_type = try self.parse_type()
                }
                if !self.at_kw("in") {
                    throw Backtrack()
                }
                self.advance()
                let sig = ClosureSignature()
                sig.params = params
                sig.ret_type = ret_type
                return sig
            }
            throw Backtrack()
        } catch let e as Backtrack {
            self.pos = save
            return nil
        } catch let e as CompileError {
            self.pos = save
            return nil
        }
        return nil
    }

    // ------------------------------------------------------------------ types
    func parse_type() throws -> TypeNode {
        let tok = self.peek()
        while self.at_punct("@") {
            self.advance()
            _ = try self.expect_ident("attribute")
            if self.at_punct("(") {
                try self.skip_balanced("(", ")")
            }
        }
        if self.at_kw("inout") {
            self.advance()
            let inner = try self.parse_type()
            let inout_ty = InoutType()
            inout_ty.inner = inner
            inout_ty.line = tok.line
            inout_ty.col = tok.col
            return inout_ty
        }
        var ty = try self.parse_type_primary()
        while true {
            let nxt = self.peek()
            if nxt.kind == TOK_OP && parser_is_optional_suffix(nxt.value) {
                self.advance()
                for _ in nxt.value {
                    let opt = OptionalType()
                    opt.inner = ty
                    opt.line = tok.line
                    opt.col = tok.col
                    ty = opt
                }
                continue
            }
            break
        }
        return ty
    }

    func parse_type_primary() throws -> TypeNode {
        let tok = self.peek()
        if tok.kind == TOK_IDENT || tok.kind == TOK_KEYWORD {
            if tok.value == "some" || tok.value == "any" {
                self.advance()
                return try self.parse_type_primary()
            }
            if tok.value == "inout" {
                self.advance()
                let inner = try self.parse_type()
                let inout_ty = InoutType()
                inout_ty.inner = inner
                inout_ty.line = tok.line
                inout_ty.col = tok.col
                return inout_ty
            }
            var name = try self.expect_ident("type name").value
            while self.at_punct(".") &&
                (self.peek(1).kind == TOK_IDENT ||
                 self.peek(1).kind == TOK_KEYWORD) {
                self.advance()
                name += "." + (try self.expect_ident("type name").value)
            }
            var args: [TypeNode] = []
            if self.at_op("<") {
                self.advance()
                if self.at_op(">") {
                    try self.consume_generic_close()
                } else {
                    while true {
                        args.append(try self.parse_type())
                        if self.consume_punct(",") {
                            continue
                        }
                        break
                    }
                    try self.consume_generic_close()
                }
            }
            let named = NamedType()
            named.name = name
            named.args = args
            named.line = tok.line
            named.col = tok.col
            return named
        }
        if tok.kind == TOK_PUNCT && tok.value == "[" {
            self.advance()
            let first = try self.parse_type()
            if self.consume_punct(":") {
                let value = try self.parse_type()
                try self.expect_punct("]")
                let dict = DictType()
                dict.key = first
                dict.value = value
                dict.line = tok.line
                dict.col = tok.col
                return dict
            }
            try self.expect_punct("]")
            let array = ArrayType()
            array.elem = first
            array.line = tok.line
            array.col = tok.col
            return array
        }
        if tok.kind == TOK_PUNCT && tok.value == "(" {
            self.advance()
            if self.at_punct(")") {
                self.advance()
                if self.consume_op("->") {
                    let ret = try self.parse_type()
                    let func_ty = FuncType()
                    func_ty.params = []
                    func_ty.ret = ret
                    func_ty.line = tok.line
                    func_ty.col = tok.col
                    return func_ty
                }
                let void = NamedType()
                void.name = "Void"
                void.line = tok.line
                void.col = tok.col
                return void
            }
            var elements: [AstTupleElem] = []
            while true {
                var label: String? = nil
                if self.at(TOK_IDENT) && self.peek(1).kind == TOK_PUNCT &&
                    self.peek(1).value == ":" {
                    label = self.advance().value
                    self.advance()
                }
                let elem = AstTupleElem()
                elem.label = label
                elem.ty = try self.parse_type()
                elements.append(elem)
                if self.consume_punct(",") {
                    continue
                }
                break
            }
            try self.expect_punct(")")
            if self.consume_op("->") {
                let ret = try self.parse_type()
                var params: [TypeNode] = []
                for e in elements {
                    if let t = e.ty {
                        params.append(t)
                    }
                }
                let func_ty = FuncType()
                func_ty.params = params
                func_ty.ret = ret
                func_ty.line = tok.line
                func_ty.col = tok.col
                return func_ty
            }
            if elements.count == 1 && elements[0].label == nil {
                if let only = elements[0].ty {
                    return only
                }
            }
            let tuple = TupleType()
            tuple.elements = elements
            tuple.line = tok.line
            tuple.col = tok.col
            return tuple
        }
        self.error("expected a type")
        return NamedType()
    }

    // ------------------------------------------------------------------ entry
    func parse() throws -> Module {
        return try self.parse_module()
    }
}

func parse_source(_ src: String, _ filename: String = "<input>") throws
    -> Module {
    let parser = try Parser(src: src, filename: filename)
    return try parser.parse()
}
