// ast.sw -- AST node definitions for the self-hosted Swim compiler.
//
// Every AST node is a Swim `class`.  Swim classes are reference types and a
// class whose fields all have defaults can be built with no arguments, so the
// parser constructs nodes the way `docs/bootstrap.md` section 4.1 prescribes:
//
//     let n = Ident()
//     n.name = "x"
//     n.line = line
//     n.col = col
//
// Node identity.  Swim class instances cannot be dictionary keys, so `Node`
// carries `nodeId`.  The parser (and anything else that builds nodes) calls
// `nextNodeId()` for a fresh id, or `ensureNodeId()` to assign one lazily.
// `[Int: ...]` maps keyed by `nodeId` provide identity-keyed lookup.
//
// Dumping.  `Node.dump()` produces the canonical text representation used by
// the differential harnesses (`tests/bootstrap/`).  The format is:
//
//     Kind(line=<line>, col=<col>,
//       field=value,
//       field=value)
//
//   * one own field per line, indented two spaces per nesting level;
//   * child nodes are rendered recursively and indented one level deeper;
//   * arrays are delimited by `[` ... `]`, one element per line;
//   * the tuple-shaped payloads (see below) render as `(a, b)` with the
//     elements in declaration order;
//   * `null`, `true`, `false`, decimal ints, and strings escaped byte-wise as
//     required by `docs/bootstrap.md` section 5 (printable ASCII 0x20-0x7E
//     verbatim except backslash, everything else `\xHH` uppercase);
//   * `nodeId` is not dumped (it is an implementation detail, not an AST field);
//   * `line`/`col` are always present, so an empty node dumps as
//     `NilLit(line=0, col=0)`.
//
// A node's own fields are rendered by `dumpFields()`; a subclass calls
// `super.dumpFields()` first so the inherited `modifiers`/`attributes` fields of
// `Decl` keep their declaration order.
//
// A worked example (`Module` holding an `ExprStmt` wrapping a `BinaryExpr`):
//
//     Module(line=0, col=0,
//       decls=[],
//       statements=[
//         ExprStmt(line=1, col=1,
//           expr=BinaryExpr(line=1, col=7,
//             op="+",
//             left=Ident(line=1, col=5,
//               name="value"),
//             right=IntLit(line=1, col=13,
//               text="1")))
//       ],
//       filename="tree.sw")
//
// Tuple-shaped fields are inline `(a, b)` values inside a field or array:
//
//     StringLit(line=0, col=0,
//       parts=[
//         ("text", "hi"),
//         ("expr", Ident(line=0, col=0,
//             name="x"))
//       ])
//
// Tuple-shaped payloads.  `TupleType.elements`, `StringLit.parts`,
// `DictLit.pairs`, `TupleLit.items`, `EnumCasePattern.bindings` and generic
// parameter lists hold tuples of mixed shape.  Swim has no `Any`
// and arrays of heterogeneous tuples are not expressible, so each tuple shape
// is a small class (`Ast*`) with named fields and a `dumpValue()` method that
// renders the same `(a, b)` text.
//
// `owner` fields.  Several declarations carry an `owner` that is assigned a
// `types.TypeInfo` during registration (M3).  A `TypeInfo` is not
// an AST node, so those fields are typed `AstOwner?` here and `types.sw` will
// make `class TypeInfo: AstOwner`.  Parsed (unchecked) trees leave them nil.
//
// Construction.  No class needs an initialiser: every field has a default, so
// `Class()` always works and fields are assigned afterwards.  Tuple payload
// helpers follow the same idiom:
//
//     let part = AstStringPart()
//     part.kind = "expr"
//     part.expr = ident
//     stringLit.parts.append(part)
//
// Two field names are Swim keywords and must be written with backticks at use
// sites: ``VarStmt.`init` ``/``VarDecl.`init` `` and ``Param.`default` ``.
//
// CLI outputs are ASCII-only (see `docs/bootstrap.md` section 2).

import ast

// ---------------------------------------------------------------------------
// Node identity
// ---------------------------------------------------------------------------

// Global counter behind `nextNodeId()`.  Kept `var` (not `let`) because a
// top-level function mutates it, so a module-level counter is the natural home.
var nextNodeIdCounter = 0

// Return a fresh, process-wide unique node id.  Ids start at 1 so that 0 keeps
// its "not assigned yet" meaning inside `Node.ensureNodeId()`.
func nextNodeId() -> Int {
    nextNodeIdCounter += 1
    return nextNodeIdCounter
}

// ---------------------------------------------------------------------------
// Dump helpers
// ---------------------------------------------------------------------------

// Indent every line after the first by `spaces` spaces.  Used when a rendered
// value is embedded after `field=` or as an array element: its continuation
// lines move one level deeper without moving its first line.
func astIndentContinuation(_ text: String, _ spaces: Int) -> String {
    if spaces <= 0 { return text }
    return text.replacingOccurrences(of: "\n",
                                     with: "\n" + String(repeating: " ", count: spaces))
}

// Indent every line (including the first) by two spaces per level.  `dump()`
// uses level 0; `dumpAt()` is for embedding a tree in an already-indented
// context.
func astIndentAt(_ text: String, _ level: Int) -> String {
    if level <= 0 { return text }
    let pad = String(repeating: "  ", count: level)
    return pad + text.replacingOccurrences(of: "\n", with: "\n" + pad)
}

// Two uppercase hex digits for a byte value 0...255.
func astHexByte(_ value: Int) -> String {
    let digits = "0123456789ABCDEF"
    return String(digits[(value >> 4) & 0xF]) + String(digits[value & 0xF])
}

// Canonical byte-wise string escape (docs/bootstrap.md section 5): printable
// ASCII 0x20-0x7E verbatim except backslash, every other byte as `\xHH`.
// `String` is a byte buffer, so `s[i]` yields one byte as a `Character` and
// `Int(character)` returns that byte's value (including bytes >= 0x80).
func astEscapeString(_ value: String) -> String {
    var out = ""
    var i = 0
    while i < value.count {
        let c = value[i]
        let b = Int(c)
        if b >= 32 && b <= 126 && b != 92 {
            out += String(c)
        } else {
            out += "\\x" + astHexByte(b)
        }
        i += 1
    }
    return out
}

// A string value: the escaped bytes inside double quotes.
func astValueString(_ value: String) -> String {
    return "\"" + astEscapeString(value) + "\""
}

func astValueOptString(_ value: String?) -> String {
    if let v = value { return astValueString(v) }
    return "null"
}

func astValueBool(_ value: Bool) -> String {
    return value ? "true" : "false"
}

func astValueInt(_ value: Int) -> String {
    return String(value)
}

// ---------------------------------------------------------------------------
// Owner payload base (see the file comment)
// ---------------------------------------------------------------------------

// Base class for the declaration `owner` back-references.  `types.sw` (M3)
// defines `class TypeInfo: AstOwner`; a `TypeInfo` is deliberately not a `Node`
// so it never shows up as an AST child.  The default rendering keeps dumps
// deterministic for checked trees; parsed trees always have `owner == nil`.
class AstOwner {
    func dumpValue() -> String { return "<owner>" }
}

// ---------------------------------------------------------------------------
// Base
// ---------------------------------------------------------------------------

class Node {
    var line: Int = 0
    var col: Int = 0
    var nodeId: Int = 0

    // Assign a fresh id on first use and return it.  Nodes built outside the
    // parser (tests, hand-built trees) call this before using `nodeId` as a
    // map key; the parser may call `nextNodeId()` directly.
    func ensureNodeId() -> Int {
        if nodeId == 0 {
            nodeId = nextNodeId()
        }
        return nodeId
    }

    func kindName() -> String { return "Node" }

    // The node's own fields as `,\n  name=value` chunks (inherited Node fields
    // excluded).  Empty for a node with no own fields.
    func dumpFields() -> String { return "" }

    // Render this node relative to column zero; `dump()` is the public entry
    // point and `dumpAt()` prefixes an external indentation level.
    func dumpRelative() -> String {
        let head = kindName() + "(line=" + String(line) + ", col=" + String(col)
        let fields = dumpFields()
        if fields.isEmpty {
            return head + ")"
        }
        return head + fields + ")"
    }

    func dumpAt(_ level: Int) -> String {
        return astIndentAt(dumpRelative(), level)
    }

    func dump() -> String {
        return dumpRelative()
    }
}

// ---------------------------------------------------------------------------
// Dump value helpers (need Node; used by dumpFields implementations)
// ---------------------------------------------------------------------------

func astValueNode(_ node: Node) -> String {
    return node.dumpRelative()
}

func astValueOptNode(_ node: Node?) -> String {
    if let n = node { return astValueNode(n) }
    return "null"
}

func astValueOwner(_ owner: AstOwner?) -> String {
    if let o = owner { return o.dumpValue() }
    return "null"
}

// `[a, b, ...]`, one element per line; the enclosing field indents the whole
// array one level and each element's continuation lines one more.
func astValueStringArray(_ values: [String]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astValueString(value)
        first = false
    }
    return out + "\n]"
}

func astValueNodeArray<T: Node>(_ values: [T]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astIndentContinuation(astValueNode(value), 2)
        first = false
    }
    return out + "\n]"
}

// ---------------------------------------------------------------------------
// Field helpers: one own field of a dumpFields() result.
// ---------------------------------------------------------------------------

func astFieldHeader(_ name: String) -> String {
    return ",\n  " + name + "="
}

func astFieldString(_ name: String, _ value: String) -> String {
    return astFieldHeader(name) + astValueString(value)
}

func astFieldOptString(_ name: String, _ value: String?) -> String {
    return astFieldHeader(name) + astValueOptString(value)
}

func astFieldBool(_ name: String, _ value: Bool) -> String {
    return astFieldHeader(name) + astValueBool(value)
}

func astFieldInt(_ name: String, _ value: Int) -> String {
    return astFieldHeader(name) + astValueInt(value)
}

func astFieldNode(_ name: String, _ node: Node) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueNode(node), 2)
}

func astFieldOptNode(_ name: String, _ node: Node?) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueOptNode(node), 2)
}

func astFieldOwner(_ name: String, _ owner: AstOwner?) -> String {
    return astFieldHeader(name) + astValueOwner(owner)
}

func astFieldStringArray(_ name: String, _ values: [String]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueStringArray(values), 2)
}

func astFieldNodeArray<T: Node>(_ name: String, _ values: [T]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueNodeArray(values), 2)
}

// ---------------------------------------------------------------------------
// Tuple-shaped payloads (mixed-tuple fields)
// ---------------------------------------------------------------------------

// Render a 2- or 3-tuple inline: `(a, b)`.  Each element's continuation lines
// are indented one level, so nested nodes stay readable.
func astValueTuple2(_ a: String, _ b: String) -> String {
    return "(" + astIndentContinuation(a, 2) + ", " +
        astIndentContinuation(b, 2) + ")"
}

func astValueTuple3(_ a: String, _ b: String, _ c: String) -> String {
    return "(" + astIndentContinuation(a, 2) + ", " +
        astIndentContinuation(b, 2) + ", " +
        astIndentContinuation(c, 2) + ")"
}

// `TupleType.elements`: `(label or nil, TypeNode)`.
class AstTupleElem {
    var label: String? = nil
    var ty: TypeNode? = nil

    func dumpValue() -> String {
        return astValueTuple2(astValueOptString(label), astValueOptNode(ty))
    }
}

// `StringLit.parts`: `("text", str)` or `("expr", Expr)`.
class AstStringPart {
    var kind: String = "text"
    var text: String = ""
    var expr: Expr? = nil

    func dumpValue() -> String {
        if kind == "expr" {
            return astValueTuple2(astValueString("expr"), astValueOptNode(expr))
        }
        return astValueTuple2(astValueString("text"), astValueString(text))
    }
}

// `DictLit.pairs`: `(key Expr, value Expr)`.
class AstDictPair {
    var key: Expr? = nil
    var value: Expr? = nil

    func dumpValue() -> String {
        return astValueTuple2(astValueOptNode(key), astValueOptNode(value))
    }
}

// `TupleLit.items`: `(label or nil, Expr)`.
class AstTupleLitItem {
    var label: String? = nil
    var expr: Expr? = nil

    func dumpValue() -> String {
        return astValueTuple2(astValueOptString(label), astValueOptNode(expr))
    }
}

// `EnumCasePattern.bindings`: `(label or nil, name or nil, kind)`.
class AstCaseBinding {
    var label: String? = nil
    var name: String? = nil
    var kind: String = "let"

    func dumpValue() -> String {
        return astValueTuple3(astValueOptString(label),
                              astValueOptString(name), astValueString(kind))
    }
}

// Generic parameters: `(name, constraints)` pairs on
// FuncDecl/StructDecl/ClassDecl/EnumDecl/TypeAliasDecl.
class AstGenericParam {
    var name: String = ""
    var constraints: [String] = []

    func dumpValue() -> String {
        return astValueTuple2(astValueString(name),
                              astValueStringArray(constraints))
    }
}

// Array-of-tuple value helpers (one per tuple shape; Swim has no `Any`, so a
// generic "anything with dumpValue()" array renderer would need a protocol).
func astValueTupleElemArray(_ values: [AstTupleElem]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astIndentContinuation(value.dumpValue(), 2)
        first = false
    }
    return out + "\n]"
}

func astValueStringPartArray(_ values: [AstStringPart]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astIndentContinuation(value.dumpValue(), 2)
        first = false
    }
    return out + "\n]"
}

func astValueDictPairArray(_ values: [AstDictPair]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astIndentContinuation(value.dumpValue(), 2)
        first = false
    }
    return out + "\n]"
}

func astValueTupleLitItemArray(_ values: [AstTupleLitItem]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astIndentContinuation(value.dumpValue(), 2)
        first = false
    }
    return out + "\n]"
}

func astValueCaseBindingArray(_ values: [AstCaseBinding]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astIndentContinuation(value.dumpValue(), 2)
        first = false
    }
    return out + "\n]"
}

func astValueGenericParamArray(_ values: [AstGenericParam]) -> String {
    if values.isEmpty { return "[]" }
    var out = "["
    var first = true
    for value in values {
        if !first { out += "," }
        out += "\n  " + astIndentContinuation(value.dumpValue(), 2)
        first = false
    }
    return out + "\n]"
}

func astFieldTupleElemArray(_ name: String, _ values: [AstTupleElem]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueTupleElemArray(values), 2)
}

func astFieldStringPartArray(_ name: String, _ values: [AstStringPart]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueStringPartArray(values), 2)
}

func astFieldDictPairArray(_ name: String, _ values: [AstDictPair]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueDictPairArray(values), 2)
}

func astFieldTupleLitItemArray(_ name: String, _ values: [AstTupleLitItem]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueTupleLitItemArray(values), 2)
}

func astFieldCaseBindingArray(_ name: String, _ values: [AstCaseBinding]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueCaseBindingArray(values), 2)
}

func astFieldGenericParamArray(_ name: String, _ values: [AstGenericParam]) -> String {
    return astFieldHeader(name) + astIndentContinuation(astValueGenericParamArray(values), 2)
}


// ---------------------------------------------------------------------------
// Type nodes
// ---------------------------------------------------------------------------
class TypeNode: Node {
    override func kindName() -> String { "TypeNode" }

    override func dumpFields() -> String {
        return ""
    }
}

class NamedType: TypeNode {
    var name: String = ""
    var args: [TypeNode] = []

    override func kindName() -> String { "NamedType" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("name", name)
        out += astFieldNodeArray("args", args)
        return out
    }
}

class ArrayType: TypeNode {
    var elem: TypeNode? = nil

    override func kindName() -> String { "ArrayType" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("elem", elem)
        return out
    }
}

class DictType: TypeNode {
    var key: TypeNode? = nil
    var value: TypeNode? = nil

    override func kindName() -> String { "DictType" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("key", key)
        out += astFieldOptNode("value", value)
        return out
    }
}

class OptionalType: TypeNode {
    var inner: TypeNode? = nil

    override func kindName() -> String { "OptionalType" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("inner", inner)
        return out
    }
}

class TupleType: TypeNode {
    var elements: [AstTupleElem] = []

    override func kindName() -> String { "TupleType" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldTupleElemArray("elements", elements)
        return out
    }
}

class FuncType: TypeNode {
    var params: [TypeNode] = []
    var ret: TypeNode? = nil

    override func kindName() -> String { "FuncType" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("params", params)
        out += astFieldOptNode("ret", ret)
        return out
    }
}

class InoutType: TypeNode {
    var inner: TypeNode? = nil

    override func kindName() -> String { "InoutType" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("inner", inner)
        return out
    }
}


// ---------------------------------------------------------------------------
// Expressions
// ---------------------------------------------------------------------------
class Expr: Node {
    override func kindName() -> String { "Expr" }

    override func dumpFields() -> String {
        return ""
    }
}

class IntLit: Expr {
    var text: String = ""

    override func kindName() -> String { "IntLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("text", text)
        return out
    }
}

class FloatLit: Expr {
    var text: String = ""

    override func kindName() -> String { "FloatLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("text", text)
        return out
    }
}

class BoolLit: Expr {
    var value: Bool = true

    override func kindName() -> String { "BoolLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldBool("value", value)
        return out
    }
}

class StringLit: Expr {
    var parts: [AstStringPart] = []

    override func kindName() -> String { "StringLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringPartArray("parts", parts)
        return out
    }
}

class NilLit: Expr {
    override func kindName() -> String { "NilLit" }

    override func dumpFields() -> String {
        return ""
    }
}

class MagicLit: Expr {
    var kind: String = "file"

    override func kindName() -> String { "MagicLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("kind", kind)
        return out
    }
}

class Ident: Expr {
    var name: String = ""

    override func kindName() -> String { "Ident" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("name", name)
        return out
    }
}

class SelfExpr: Expr {
    override func kindName() -> String { "SelfExpr" }

    override func dumpFields() -> String {
        return ""
    }
}

class SuperExpr: Expr {
    override func kindName() -> String { "SuperExpr" }

    override func dumpFields() -> String {
        return ""
    }
}

class MemberExpr: Expr {
    var base: Expr? = nil
    var name: String = ""
    var optional: Bool = false

    override func kindName() -> String { "MemberExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("base", base)
        out += astFieldString("name", name)
        out += astFieldBool("optional", optional)
        return out
    }
}

class CallArg: Node {
    var label: String? = nil
    var expr: Expr? = nil

    override func kindName() -> String { "CallArg" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptString("label", label)
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class CallExpr: Expr {
    var callee: Expr? = nil
    var args: [CallArg] = []
    var trailing_closure: Expr? = nil
    var generic_args: [TypeNode] = []

    override func kindName() -> String { "CallExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("callee", callee)
        out += astFieldNodeArray("args", args)
        out += astFieldOptNode("trailing_closure", trailing_closure)
        out += astFieldNodeArray("generic_args", generic_args)
        return out
    }
}

class SubscriptExpr: Expr {
    var base: Expr? = nil
    var args: [CallArg] = []
    var optional: Bool = false

    override func kindName() -> String { "SubscriptExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("base", base)
        out += astFieldNodeArray("args", args)
        out += astFieldBool("optional", optional)
        return out
    }
}

class BinaryExpr: Expr {
    var op: String = ""
    var left: Expr? = nil
    var right: Expr? = nil

    override func kindName() -> String { "BinaryExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("op", op)
        out += astFieldOptNode("left", left)
        out += astFieldOptNode("right", right)
        return out
    }
}

class UnaryExpr: Expr {
    var op: String = ""
    var operand: Expr? = nil

    override func kindName() -> String { "UnaryExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("op", op)
        out += astFieldOptNode("operand", operand)
        return out
    }
}

class TernaryExpr: Expr {
    var cond: Expr? = nil
    var then_expr: Expr? = nil
    var else_expr: Expr? = nil

    override func kindName() -> String { "TernaryExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("cond", cond)
        out += astFieldOptNode("then_expr", then_expr)
        out += astFieldOptNode("else_expr", else_expr)
        return out
    }
}

class ForceExpr: Expr {
    var operand: Expr? = nil

    override func kindName() -> String { "ForceExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("operand", operand)
        return out
    }
}

class ClosureParam: Node {
    var name: String = ""
    var ty: TypeNode? = nil

    override func kindName() -> String { "ClosureParam" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("name", name)
        out += astFieldOptNode("ty", ty)
        return out
    }
}

class ClosureExpr: Expr {
    var params: [ClosureParam] = []
    var ret_type: TypeNode? = nil
    var body: [Stmt] = []
    var implicit_return: Bool = false
    var uses_implicit_params: Bool = false
    var has_signature: Bool = false

    override func kindName() -> String { "ClosureExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("params", params)
        out += astFieldOptNode("ret_type", ret_type)
        out += astFieldNodeArray("body", body)
        out += astFieldBool("implicit_return", implicit_return)
        out += astFieldBool("uses_implicit_params", uses_implicit_params)
        out += astFieldBool("has_signature", has_signature)
        return out
    }
}

class ArrayLit: Expr {
    var items: [Expr] = []

    override func kindName() -> String { "ArrayLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("items", items)
        return out
    }
}

class DictLit: Expr {
    var pairs: [AstDictPair] = []

    override func kindName() -> String { "DictLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldDictPairArray("pairs", pairs)
        return out
    }
}

class TupleLit: Expr {
    var items: [AstTupleLitItem] = []

    override func kindName() -> String { "TupleLit" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldTupleLitItemArray("items", items)
        return out
    }
}

class CastExpr: Expr {
    var expr: Expr? = nil
    var ty: TypeNode? = nil
    var mode: String = "as"

    override func kindName() -> String { "CastExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("expr", expr)
        out += astFieldOptNode("ty", ty)
        out += astFieldString("mode", mode)
        return out
    }
}

class TypeCheckExpr: Expr {
    var expr: Expr? = nil
    var ty: TypeNode? = nil

    override func kindName() -> String { "TypeCheckExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("expr", expr)
        out += astFieldOptNode("ty", ty)
        return out
    }
}

class TryExpr: Expr {
    var mode: String = "try"
    var expr: Expr? = nil

    override func kindName() -> String { "TryExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("mode", mode)
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class GenericRefExpr: Expr {
    var name: String = ""
    var args: [TypeNode] = []

    override func kindName() -> String { "GenericRefExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("name", name)
        out += astFieldNodeArray("args", args)
        return out
    }
}

class CaseRefExpr: Expr {
    var name: String = ""
    var args: [CallArg] = []

    override func kindName() -> String { "CaseRefExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("name", name)
        out += astFieldNodeArray("args", args)
        return out
    }
}

class AssignExpr: Expr {
    var target: Expr? = nil
    var op: String = "="
    var value: Expr? = nil

    override func kindName() -> String { "AssignExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("target", target)
        out += astFieldString("op", op)
        out += astFieldOptNode("value", value)
        return out
    }
}


// ---------------------------------------------------------------------------
// Patterns (switch / if case)
// ---------------------------------------------------------------------------
class Pattern: Node {
    override func kindName() -> String { "Pattern" }

    override func dumpFields() -> String {
        return ""
    }
}

class WildcardPattern: Pattern {
    override func kindName() -> String { "WildcardPattern" }

    override func dumpFields() -> String {
        return ""
    }
}

class LiteralPattern: Pattern {
    var expr: Expr? = nil

    override func kindName() -> String { "LiteralPattern" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class RangePattern: Pattern {
    var low: Expr? = nil
    var high: Expr? = nil
    var closed: Bool = true

    override func kindName() -> String { "RangePattern" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("low", low)
        out += astFieldOptNode("high", high)
        out += astFieldBool("closed", closed)
        return out
    }
}

class IsPattern: Pattern {
    var ty: TypeNode? = nil

    override func kindName() -> String { "IsPattern" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("ty", ty)
        return out
    }
}

class BindingPattern: Pattern {
    var kind: String = "let"
    var name: String = ""
    var optional_unwrap: Bool = false

    override func kindName() -> String { "BindingPattern" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("kind", kind)
        out += astFieldString("name", name)
        out += astFieldBool("optional_unwrap", optional_unwrap)
        return out
    }
}

class EnumCasePattern: Pattern {
    var case_name: String = ""
    var bindings: [AstCaseBinding] = []
    var has_parens: Bool = false
    var optional_unwrap: Bool = false

    override func kindName() -> String { "EnumCasePattern" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("case_name", case_name)
        out += astFieldCaseBindingArray("bindings", bindings)
        out += astFieldBool("has_parens", has_parens)
        out += astFieldBool("optional_unwrap", optional_unwrap)
        return out
    }
}


// ---------------------------------------------------------------------------
// Conditions (if let / case)
// ---------------------------------------------------------------------------
class CondBinding: Node {
    var kind: String = "let"
    var name: String = ""
    var expr: Expr? = nil

    override func kindName() -> String { "CondBinding" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("kind", kind)
        out += astFieldString("name", name)
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class CondExpr: Node {
    var expr: Expr? = nil

    override func kindName() -> String { "CondExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class CaseCond: Node {
    var pattern: Pattern? = nil
    var expr: Expr? = nil

    override func kindName() -> String { "CaseCond" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("pattern", pattern)
        out += astFieldOptNode("expr", expr)
        return out
    }
}


// ---------------------------------------------------------------------------
// Statements
// ---------------------------------------------------------------------------
class Stmt: Node {
    override func kindName() -> String { "Stmt" }

    override func dumpFields() -> String {
        return ""
    }
}

class ExprStmt: Stmt {
    var expr: Expr? = nil

    override func kindName() -> String { "ExprStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class VarStmt: Stmt {
    var name: String = ""
    var is_let: Bool = false
    var ty: TypeNode? = nil
    var `init`: Expr? = nil
    var names: [String] = []

    override func kindName() -> String { "VarStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("name", name)
        out += astFieldBool("is_let", is_let)
        out += astFieldOptNode("ty", ty)
        out += astFieldOptNode("init", `init`)
        out += astFieldStringArray("names", names)
        return out
    }
}

class IfStmt: Stmt {
    var conditions: [Node] = []
    var then_body: [Stmt] = []
    var else_body: [Stmt] = []

    override func kindName() -> String { "IfStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("conditions", conditions)
        out += astFieldNodeArray("then_body", then_body)
        out += astFieldNodeArray("else_body", else_body)
        return out
    }
}

class GuardStmt: Stmt {
    var conditions: [Node] = []
    var else_body: [Stmt] = []

    override func kindName() -> String { "GuardStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("conditions", conditions)
        out += astFieldNodeArray("else_body", else_body)
        return out
    }
}

class WhileStmt: Stmt {
    var conditions: [Node] = []
    var body: [Stmt] = []

    override func kindName() -> String { "WhileStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("conditions", conditions)
        out += astFieldNodeArray("body", body)
        return out
    }
}

class RepeatStmt: Stmt {
    var body: [Stmt] = []
    var condition: Expr? = nil

    override func kindName() -> String { "RepeatStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("body", body)
        out += astFieldOptNode("condition", condition)
        return out
    }
}

class ForStmt: Stmt {
    var names: [String] = []
    var iterable: Expr? = nil
    var where_cond: Expr? = nil
    var body: [Stmt] = []
    var pattern: Pattern? = nil

    override func kindName() -> String { "ForStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringArray("names", names)
        out += astFieldOptNode("iterable", iterable)
        out += astFieldOptNode("where_cond", where_cond)
        out += astFieldNodeArray("body", body)
        out += astFieldOptNode("pattern", pattern)
        return out
    }
}

class CaseClause: Node {
    var patterns: [Pattern] = []
    var where_cond: Expr? = nil
    var body: [Stmt] = []
    var is_default: Bool = false

    override func kindName() -> String { "CaseClause" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("patterns", patterns)
        out += astFieldOptNode("where_cond", where_cond)
        out += astFieldNodeArray("body", body)
        out += astFieldBool("is_default", is_default)
        return out
    }
}

class SwitchStmt: Stmt {
    var subject: Expr? = nil
    var cases: [CaseClause] = []

    override func kindName() -> String { "SwitchStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("subject", subject)
        out += astFieldNodeArray("cases", cases)
        return out
    }
}

class ReturnStmt: Stmt {
    var expr: Expr? = nil

    override func kindName() -> String { "ReturnStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class BreakStmt: Stmt {
    var label: String? = nil

    override func kindName() -> String { "BreakStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptString("label", label)
        return out
    }
}

class ContinueStmt: Stmt {
    var label: String? = nil

    override func kindName() -> String { "ContinueStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptString("label", label)
        return out
    }
}

class FallthroughStmt: Stmt {
    override func kindName() -> String { "FallthroughStmt" }

    override func dumpFields() -> String {
        return ""
    }
}

class ThrowStmt: Stmt {
    var expr: Expr? = nil

    override func kindName() -> String { "ThrowStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptNode("expr", expr)
        return out
    }
}

class DeferStmt: Stmt {
    var body: [Stmt] = []

    override func kindName() -> String { "DeferStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("body", body)
        return out
    }
}

class DoStmt: Stmt {
    var body: [Stmt] = []
    var catches: [CatchClause] = []

    override func kindName() -> String { "DoStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("body", body)
        out += astFieldNodeArray("catches", catches)
        return out
    }
}

class CatchClause: Node {
    var patterns: [Node] = []
    var name: String? = nil
    var body: [Stmt] = []
    var is_default: Bool = false

    override func kindName() -> String { "CatchClause" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("patterns", patterns)
        out += astFieldOptString("name", name)
        out += astFieldNodeArray("body", body)
        out += astFieldBool("is_default", is_default)
        return out
    }
}

class LabeledStmt: Stmt {
    var label: String = ""
    var stmt: Stmt? = nil

    override func kindName() -> String { "LabeledStmt" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("label", label)
        out += astFieldOptNode("stmt", stmt)
        return out
    }
}


// ---------------------------------------------------------------------------
// Declarations
// ---------------------------------------------------------------------------
class Decl: Node {
    var modifiers: [String] = []
    var attributes: [String] = []

    override func kindName() -> String { "Decl" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldStringArray("modifiers", modifiers)
        out += astFieldStringArray("attributes", attributes)
        return out
    }
}

class Param: Node {
    var label: String? = nil
    var name: String = ""
    var ty: TypeNode? = nil
    var `default`: Expr? = nil
    var is_inout: Bool = false
    var is_variadic: Bool = false

    override func kindName() -> String { "Param" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldOptString("label", label)
        out += astFieldString("name", name)
        out += astFieldOptNode("ty", ty)
        out += astFieldOptNode("default", `default`)
        out += astFieldBool("is_inout", is_inout)
        out += astFieldBool("is_variadic", is_variadic)
        return out
    }
}

class ImportDecl: Decl {
    var path: String = ""

    override func kindName() -> String { "ImportDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("path", path)
        return out
    }
}

class TypeAliasDecl: Decl {
    var name: String = ""
    var generic_params: [AstGenericParam] = []
    var ty: TypeNode? = nil

    override func kindName() -> String { "TypeAliasDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldOptNode("ty", ty)
        return out
    }
}

class FuncDecl: Decl {
    var name: String = ""
    var generic_params: [AstGenericParam] = []
    var params: [Param] = []
    var ret: TypeNode? = nil
    var body: [Stmt] = []
    var owner: AstOwner? = nil
    var is_operator: Bool = false
    var fixity: String? = nil

    override func kindName() -> String { "FuncDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldNodeArray("params", params)
        out += astFieldOptNode("ret", ret)
        out += astFieldNodeArray("body", body)
        out += astFieldOwner("owner", owner)
        out += astFieldBool("is_operator", is_operator)
        out += astFieldOptString("fixity", fixity)
        return out
    }
}

class OperatorDecl: Decl {
    var fixity: String = "infix"
    var symbol: String = ""
    var precedence_group: String? = nil

    override func kindName() -> String { "OperatorDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("fixity", fixity)
        out += astFieldString("symbol", symbol)
        out += astFieldOptString("precedence_group", precedence_group)
        return out
    }
}

class PrecedenceGroupDecl: Decl {
    var name: String = ""
    var associativity: String = "none"
    var higher_than: [String] = []
    var lower_than: [String] = []
    var assignment: Bool = false

    override func kindName() -> String { "PrecedenceGroupDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldString("associativity", associativity)
        out += astFieldStringArray("higher_than", higher_than)
        out += astFieldStringArray("lower_than", lower_than)
        out += astFieldBool("assignment", assignment)
        return out
    }
}

class PostfixExpr: Expr {
    var op: String = ""
    var operand: Expr? = nil

    override func kindName() -> String { "PostfixExpr" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("op", op)
        out += astFieldOptNode("operand", operand)
        return out
    }
}

class InitDecl: Decl {
    var params: [Param] = []
    var body: [Stmt] = []
    var failable: Bool = false
    var failable_mode: String? = nil
    var owner: AstOwner? = nil

    override func kindName() -> String { "InitDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldNodeArray("params", params)
        out += astFieldNodeArray("body", body)
        out += astFieldBool("failable", failable)
        out += astFieldOptString("failable_mode", failable_mode)
        out += astFieldOwner("owner", owner)
        return out
    }
}

class DeinitDecl: Decl {
    var body: [Stmt] = []
    var owner: AstOwner? = nil

    override func kindName() -> String { "DeinitDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldNodeArray("body", body)
        out += astFieldOwner("owner", owner)
        return out
    }
}

class AccessorDecl: Node {
    var kind: String = "get"
    var body: [Stmt] = []
    var param: String? = nil

    override func kindName() -> String { "AccessorDecl" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldString("kind", kind)
        out += astFieldNodeArray("body", body)
        out += astFieldOptString("param", param)
        return out
    }
}

class VarDecl: Decl {
    var name: String = ""
    var is_let: Bool = false
    var ty: TypeNode? = nil
    var `init`: Expr? = nil
    var accessors: [AccessorDecl] = []
    var property_observers: [AccessorDecl] = []
    var owner: AstOwner? = nil

    override func kindName() -> String { "VarDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldBool("is_let", is_let)
        out += astFieldOptNode("ty", ty)
        out += astFieldOptNode("init", `init`)
        out += astFieldNodeArray("accessors", accessors)
        out += astFieldNodeArray("property_observers", property_observers)
        out += astFieldOwner("owner", owner)
        return out
    }
}

class SubscriptDecl: Decl {
    var params: [Param] = []
    var ret: TypeNode? = nil
    var accessors: [AccessorDecl] = []
    var owner: AstOwner? = nil

    override func kindName() -> String { "SubscriptDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldNodeArray("params", params)
        out += astFieldOptNode("ret", ret)
        out += astFieldNodeArray("accessors", accessors)
        out += astFieldOwner("owner", owner)
        return out
    }
}

class EnumCase: Decl {
    var name: String = ""
    var assoc_params: [Param] = []
    var raw_value: Expr? = nil

    override func kindName() -> String { "EnumCase" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldNodeArray("assoc_params", assoc_params)
        out += astFieldOptNode("raw_value", raw_value)
        return out
    }
}

class StructDecl: Decl {
    var name: String = ""
    var generic_params: [AstGenericParam] = []
    var conformances: [String] = []
    var members: [Decl] = []
    var is_extension: Bool = false

    override func kindName() -> String { "StructDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldStringArray("conformances", conformances)
        out += astFieldNodeArray("members", members)
        out += astFieldBool("is_extension", is_extension)
        return out
    }
}

class ClassDecl: Decl {
    var name: String = ""
    var generic_params: [AstGenericParam] = []
    var superclass: String? = nil
    var conformances: [String] = []
    var members: [Decl] = []

    override func kindName() -> String { "ClassDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldOptString("superclass", superclass)
        out += astFieldStringArray("conformances", conformances)
        out += astFieldNodeArray("members", members)
        return out
    }
}

class EnumDecl: Decl {
    var name: String = ""
    var generic_params: [AstGenericParam] = []
    var raw_type: TypeNode? = nil
    var conformances: [String] = []
    var cases: [EnumCase] = []
    var members: [Decl] = []

    override func kindName() -> String { "EnumDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldGenericParamArray("generic_params", generic_params)
        out += astFieldOptNode("raw_type", raw_type)
        out += astFieldStringArray("conformances", conformances)
        out += astFieldNodeArray("cases", cases)
        out += astFieldNodeArray("members", members)
        return out
    }
}

class ProtocolDecl: Decl {
    var name: String = ""
    var inherits: [String] = []
    var members: [Decl] = []

    override func kindName() -> String { "ProtocolDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldString("name", name)
        out += astFieldStringArray("inherits", inherits)
        out += astFieldNodeArray("members", members)
        return out
    }
}

class ExtensionDecl: Decl {
    var target: TypeNode? = nil
    var conformances: [String] = []
    var members: [Decl] = []

    override func kindName() -> String { "ExtensionDecl" }

    override func dumpFields() -> String {
        var out = super.dumpFields()
        out += astFieldOptNode("target", target)
        out += astFieldStringArray("conformances", conformances)
        out += astFieldNodeArray("members", members)
        return out
    }
}


// The C symbol of an ``@extern("<symbol>")`` declaration, else nil.  The
// parser stores the attribute as
// ``extern("<symbol>")`` so the AST keeps the source spelling; this is the one
// place that reads it back.
func extern_symbol(_ attributes: [String]) -> String? {
    for attr in attributes {
        if attr.hasPrefix("extern(\"") && attr.hasSuffix("\")") {
            return attr[8..<(attr.count - 2)]
        }
    }
    return nil
}


// ---------------------------------------------------------------------------
// Module root
// ---------------------------------------------------------------------------
class Module: Node {
    var decls: [Decl] = []
    var statements: [Stmt] = []
    var top_items: [Node] = []
    var filename: String = ""

    override func kindName() -> String { "Module" }

    override func dumpFields() -> String {
        var out = ""
        out += astFieldNodeArray("decls", decls)
        out += astFieldNodeArray("statements", statements)
        out += astFieldNodeArray("top_items", top_items)
        out += astFieldString("filename", filename)
        return out
    }
}


// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

// Canonical flattened field list for every AST class, with inherited fields
// first.  The Swim-only `nodeId` sits after `line`/`col`, so a comparison
// against another object model drops that one token first.
func astSchemaLines() -> [String] {
    var lines: [String] = []
    lines.append("Node: line col nodeId")
    lines.append("TypeNode: line col nodeId")
    lines.append("NamedType: line col nodeId name args")
    lines.append("ArrayType: line col nodeId elem")
    lines.append("DictType: line col nodeId key value")
    lines.append("OptionalType: line col nodeId inner")
    lines.append("TupleType: line col nodeId elements")
    lines.append("FuncType: line col nodeId params ret")
    lines.append("InoutType: line col nodeId inner")
    lines.append("Expr: line col nodeId")
    lines.append("IntLit: line col nodeId text")
    lines.append("FloatLit: line col nodeId text")
    lines.append("BoolLit: line col nodeId value")
    lines.append("StringLit: line col nodeId parts")
    lines.append("NilLit: line col nodeId")
    lines.append("MagicLit: line col nodeId kind")
    lines.append("Ident: line col nodeId name")
    lines.append("SelfExpr: line col nodeId")
    lines.append("SuperExpr: line col nodeId")
    lines.append("MemberExpr: line col nodeId base name optional")
    lines.append("CallArg: line col nodeId label expr")
    lines.append("CallExpr: line col nodeId callee args trailing_closure generic_args")
    lines.append("SubscriptExpr: line col nodeId base args optional")
    lines.append("BinaryExpr: line col nodeId op left right")
    lines.append("UnaryExpr: line col nodeId op operand")
    lines.append("TernaryExpr: line col nodeId cond then_expr else_expr")
    lines.append("ForceExpr: line col nodeId operand")
    lines.append("ClosureParam: line col nodeId name ty")
    lines.append("ClosureExpr: line col nodeId params ret_type body implicit_return uses_implicit_params has_signature")
    lines.append("ArrayLit: line col nodeId items")
    lines.append("DictLit: line col nodeId pairs")
    lines.append("TupleLit: line col nodeId items")
    lines.append("CastExpr: line col nodeId expr ty mode")
    lines.append("TypeCheckExpr: line col nodeId expr ty")
    lines.append("TryExpr: line col nodeId mode expr")
    lines.append("GenericRefExpr: line col nodeId name args")
    lines.append("CaseRefExpr: line col nodeId name args")
    lines.append("AssignExpr: line col nodeId target op value")
    lines.append("Pattern: line col nodeId")
    lines.append("WildcardPattern: line col nodeId")
    lines.append("LiteralPattern: line col nodeId expr")
    lines.append("RangePattern: line col nodeId low high closed")
    lines.append("IsPattern: line col nodeId ty")
    lines.append("BindingPattern: line col nodeId kind name optional_unwrap")
    lines.append("EnumCasePattern: line col nodeId case_name bindings has_parens optional_unwrap")
    lines.append("CondBinding: line col nodeId kind name expr")
    lines.append("CondExpr: line col nodeId expr")
    lines.append("CaseCond: line col nodeId pattern expr")
    lines.append("Stmt: line col nodeId")
    lines.append("ExprStmt: line col nodeId expr")
    lines.append("VarStmt: line col nodeId name is_let ty init names")
    lines.append("IfStmt: line col nodeId conditions then_body else_body")
    lines.append("GuardStmt: line col nodeId conditions else_body")
    lines.append("WhileStmt: line col nodeId conditions body")
    lines.append("RepeatStmt: line col nodeId body condition")
    lines.append("ForStmt: line col nodeId names iterable where_cond body pattern")
    lines.append("CaseClause: line col nodeId patterns where_cond body is_default")
    lines.append("SwitchStmt: line col nodeId subject cases")
    lines.append("ReturnStmt: line col nodeId expr")
    lines.append("BreakStmt: line col nodeId label")
    lines.append("ContinueStmt: line col nodeId label")
    lines.append("FallthroughStmt: line col nodeId")
    lines.append("ThrowStmt: line col nodeId expr")
    lines.append("DeferStmt: line col nodeId body")
    lines.append("DoStmt: line col nodeId body catches")
    lines.append("CatchClause: line col nodeId patterns name body is_default")
    lines.append("LabeledStmt: line col nodeId label stmt")
    lines.append("Decl: line col nodeId modifiers attributes")
    lines.append("Param: line col nodeId label name ty default is_inout is_variadic")
    lines.append("ImportDecl: line col nodeId modifiers attributes path")
    lines.append("TypeAliasDecl: line col nodeId modifiers attributes name generic_params ty")
    lines.append("FuncDecl: line col nodeId modifiers attributes name generic_params params ret body owner is_operator fixity")
    lines.append("OperatorDecl: line col nodeId modifiers attributes fixity symbol precedence_group")
    lines.append("PrecedenceGroupDecl: line col nodeId modifiers attributes name associativity higher_than lower_than assignment")
    lines.append("PostfixExpr: line col nodeId op operand")
    lines.append("InitDecl: line col nodeId modifiers attributes params body failable failable_mode owner")
    lines.append("DeinitDecl: line col nodeId modifiers attributes body owner")
    lines.append("AccessorDecl: line col nodeId kind body param")
    lines.append("VarDecl: line col nodeId modifiers attributes name is_let ty init accessors property_observers owner")
    lines.append("SubscriptDecl: line col nodeId modifiers attributes params ret accessors owner")
    lines.append("EnumCase: line col nodeId modifiers attributes name assoc_params raw_value")
    lines.append("StructDecl: line col nodeId modifiers attributes name generic_params conformances members is_extension")
    lines.append("ClassDecl: line col nodeId modifiers attributes name generic_params superclass conformances members")
    lines.append("EnumDecl: line col nodeId modifiers attributes name generic_params raw_type conformances cases members")
    lines.append("ProtocolDecl: line col nodeId modifiers attributes name inherits members")
    lines.append("ExtensionDecl: line col nodeId modifiers attributes target conformances members")
    lines.append("Module: line col nodeId decls statements top_items filename")
    return lines
}
