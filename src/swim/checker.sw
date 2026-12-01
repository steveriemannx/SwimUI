// checker.sw -- static semantic checking for Swim programs.
//
// The checker maps every name to a `Binding` in a scope stack, walks the AST
// and reports the first problem it finds: the public entry point is
// `check_program`, which throws `CompileError` on the first diagnostic.  It
// emits no code and returns nothing.
//
// ---------------------------------------------------------------------------
// Language adaptations (see docs/bootstrap.md section 3)
// ---------------------------------------------------------------------------
// * String sets are `[String]` arrays tested with `.contains`.
// * Function identity sets (`checked_funcs`) are `[Int]` arrays keyed by the
//   declaring node's `ensureNodeId()`, because class instances cannot be used
//   as dictionary keys.  The registry creates exactly one `FuncInfo` per
//   declaration and only registry-owned `FuncInfo`s reach `check_func`, so the
//   declaration identity is stable here (documented in `ck_func_key`).
// * A node-kind test uses `x as? Kind`; optional
//   operands are unwrapped *before* the downcast (writing `opt as? Kind`
//   directly would double-wrap the optional on Stage 0, see the note at
//   `ck_cast_opt`).
// * Field access is direct when the static type is known: a direct field
//   access, `??` for optional fields, or a downcast when the field only
//   exists on one node kind (`ty_decl_*` helpers in types.sw).
// * `self.error(msg, node)` takes no `hint` argument;
//   `CompileError` carries no hint field, so no message text is lost.
// * `_collect_return_types` / `walk_unknown` cannot reflect over node fields,
//   so the explicit child traversal `ck_children` lists the
//   node-valued fields of every AST class in declaration order (inherited
//   `line`/`col`/`modifiers`/`attributes` are scalars or string lists and hold
//   no nodes).  A field that holds a tuple (e.g. `StringLit.parts`) is
//   traversed through the node inside the tuple.
//   The parser wraps declarations that appear in statement position in
//   `DeclStmt`; that wrapper is not traversed here.  It is invisible to
//   `check_stmt` either way
//   (declarations are skipped); the only observable difference would be a
//   `return` inside a nested declaration leaking into an inferred *closure*
//   return type.
// * `decl.ty` / `decl.init` / `f.default` / `info.deinit` use backticks because
//   `init`/`default`/`deinit` are Swim keywords.
// * Two module constants are renamed with a `CK_` prefix because the
//   flat module namespace already owns those names: `BUILTIN_FUNCS` is defined
//   by `codegen.sw` (identical list) and `ASSIGN_OPS` by `parser.sw`.  The
//   checker keeps its own copies as `CK_BUILTIN_FUNCS` / `CK_ASSIGN_OPS`.
// * Restoration of `self.ctx` uses `defer` (which
//   runs on scope exit and on error propagation), except in functions that take
//   `inout` parameters (`_collect_return_nodes`), where Stage 0 miscompiles
//   `defer`.
import Foundation
import ast
import types
import errors

// ---------------------------------------------------------------------------
// Module constants
// ---------------------------------------------------------------------------

// The checker's spelling of the `float` primitive.  `src/swim/types.sw`
// exposes the same primitive as `FLOAT`; this module calls it `DOUBLE`.
let DOUBLE = Ty.prim("float")

// Assignment operators: ``+=`` etc. only work as built-ins, user-defined
// assignment operators are rejected at the use site.
//
// The name `ASSIGN_OPS` is already taken by `parser.sw` in
// the flat module namespace, so the checker uses `CK_ASSIGN_OPS`; the contents
// are identical.
let CK_ASSIGN_OPS: [String] = [
    "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=",
]

let COMPARISON_OPS: [String] = ["==", "!=", "<", "<=", ">", ">=", "===", "!=="]
let LOGICAL_OPS: [String] = ["&&", "||"]
let ARITH_OPS: [String] = ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>"]

// Free functions implemented by the C runtime.
//
// `codegen.sw` already defines an identical
// `BUILTIN_FUNCS` global in the flat namespace, so this copy is renamed.
let CK_BUILTIN_FUNCS: [String] = [
    "print", "debugPrint", "min", "max", "abs", "sqrt", "pow", "floor",
    "ceil", "round", "zip", "readLine", "exit", "fatalError",
    "preconditionFailure", "precondition", "assert", "stride", "random",
    "swap", "type", "isKnownUniquelyReferenced", "withUnsafePointer",
    // OS integration (runtime/swimrt_system.c)
    "readFile", "writeFile", "fileExists", "isDirectory", "listDirectory",
    "createDirectory", "removePath", "getEnv", "setEnv",
    "commandLineArguments", "currentDirectory", "temporaryDirectory",
    "runCommand", "writeStderr", "hostOS", "hostArch",
]

// Names of the retired native GUI module.  Using one of them is a compile
// error now that native modules are gone.
let NIMX_FUNCS: [String] = [
    "nimxWindow", "nimxPanel", "nimxLabel", "nimxButton", "nimxProgressBar",
    "nimxOnTap", "nimxSetText", "nimxSetColor", "nimxSetFrame", "nimxRun",
    "nimxStack", "nimxImage", "nimxTextField", "nimxSlider", "nimxFree",
]

// Member names implemented by the C runtime standard library.  Generated from
// ``runtime/swimrt_builtin.c``; members outside this set on built-in values are
// reported as unknown (user-defined types are checked against their metadata).
let BUILTIN_MEMBERS: [String] = [
    "String", "__convert__", "abs", "advanced", "allCases", "allSatisfy",
    "append", "asciiValue", "assert", "capitalized", "ceil", "compactMap",
    "components", "contains", "count", "debugPrint", "description",
    "dropFirst", "dropLast", "elementsEqual", "enumerated", "exit",
    "fatalError", "filter", "first", "firstIndex", "flatMap", "floor",
    "forEach", "formIntersection", "formSymmetricDifference", "formUnion",
    "fromRaw", "hasPrefix", "hasSuffix", "hashValue", "index", "init",
    "insert", "intersection", "isDisjoint", "isEmpty", "isFinite",
    "isInfinite", "isLetter", "isLowercase", "isMultiple", "isNaN",
    "isNumber", "isSubset", "isSuperset", "isUppercase", "isWhitespace",
    "joined", "keys", "last", "lastIndex", "lowerBound", "lowercased",
    "magnitude", "map", "mapValues", "max", "min", "pi", "popLast", "pow",
    "precondition", "preconditionFailure", "prefix", "print", "random",
    "randomElement", "rawValue", "readLine", "reduce", "remove", "removeAll",
    "removeFirst", "removeLast", "removeValue", "repeat",
    "replacingOccurrences", "reversed", "round", "rounded", "shuffle",
    "shuffled", "sign", "signum", "sort", "sorted", "split", "sqrt",
    "starts", "stride", "subtracting", "suffix", "swapAt",
    "symmetricDifference", "trimmingCharacters", "truncatingRemainder",
    "type", "union", "updateValue", "upperBound", "uppercased", "values",
    "wholeNumberValue", "zip",
]

let PROTOCOL_NAMES: [String] = [
    "Comparable", "Equatable", "Hashable", "CustomStringConvertible",
    "CaseIterable", "Error", "AdditiveArithmetic", "Numeric",
    "BinaryInteger", "FloatingPoint", "StringProtocol", "AnyObject",
    "RootObj", "Any",
]

// ---------------------------------------------------------------------------
// Small model classes (Binding / FuncCtx)
// ---------------------------------------------------------------------------

class Binding {
    var ty: Ty = UNKNOWN
    var mutable: Bool = true
    var kind: String = "local"  // local | global | field | static
    var field_info: FieldInfo? = nil
}

class FuncCtx {
    var type_info: TypeInfo? = nil
    var self_ty: Ty? = nil
    var ret_ty: Ty = UNKNOWN
    var is_static: Bool = false
    var is_init: Bool = false
    var failable_init: Bool = false
    var is_deinit: Bool = false
    var loop_depth: Int = 0
    var switch_depth: Int = 0
    var labels: [String] = []
}

// ---------------------------------------------------------------------------
// Helpers for the patterns used below
// ---------------------------------------------------------------------------

// Build a `FuncCtx` from optional pieces.
func ck_ctx(_ type_info: TypeInfo?, _ self_ty: Ty?,
            _ ret_ty: Ty = UNKNOWN, _ is_static: Bool = false,
            _ is_init: Bool = false, _ failable_init: Bool = false,
            _ is_deinit: Bool = false) -> FuncCtx {
    let ctx = FuncCtx()
    ctx.type_info = type_info
    ctx.self_ty = self_ty
    ctx.ret_ty = ret_ty
    ctx.is_static = is_static
    ctx.is_init = is_init
    ctx.failable_init = failable_init
    ctx.is_deinit = is_deinit
    return ctx
}

// `.param` or the fallback (an empty explicit name falls back too).
func ck_param_or(_ value: String?, _ fallback: String) -> String {
    if value == nil {
        return fallback
    }
    if value!.isEmpty {
        return fallback
    }
    return value!
}

// Is `text` all ASCII digits?  (the tuple-index case)
func ck_is_digit(_ text: String) -> Bool {
    if text.isEmpty {
        return false
    }
    for ch in text {
        let b = Int(ch)
        if b < 48 || b > 57 {
            return false
        }
    }
    return true
}

// Parse a string that passed `ck_is_digit` as a base-10 integer.
func ck_parse_int_digits(_ text: String) -> Int {
    var value = 0
    for ch in text {
        value = value * 10 + (Int(ch) - 48)
    }
    return value
}

// Position of `name` in `labels`, after a membership test.
func ck_label_index(_ labels: [String], _ name: String) -> Int {
    var i = 0
    while i < labels.count {
        if labels[i] == name {
            return i
        }
        i += 1
    }
    return -1
}

// `opt as? Kind` for a *non-nil* optional value.  The immediate `opt as? Kind`
// form is avoided in this file because Stage 0's `SwimCast` wraps the still
// optional operand (`Some(Some(v))`) when the static type is optional; callers
// therefore write `if let v = opt { if let d = v as? Kind { ... } }`.

// ---------------------------------------------------------------------------
// Explicit AST child traversal
// ---------------------------------------------------------------------------
//
// `_collect_return_types` and `walk_unknown` need every node-valued field of a
// node.  There is no reflection over fields, so those fields are listed
// explicitly, class by class, in declaration order (inherited `line`/`col`
// first, then the fields as declared; only node-valued fields are listed here).
func ck_children(_ node: Node) -> [Node] {
    var out: [Node] = []

    // -- type nodes --------------------------------------------------------
    if let n = node as? NamedType {
        for a in n.args { out.append(a) }
        return out
    }
    if let n = node as? ArrayType {
        if let e = n.elem { out.append(e) }
        return out
    }
    if let n = node as? DictType {
        if let k = n.key { out.append(k) }
        if let v = n.value { out.append(v) }
        return out
    }
    if let n = node as? OptionalType {
        if let i = n.inner { out.append(i) }
        return out
    }
    if let n = node as? TupleType {
        for e in n.elements {
            if let t = e.ty { out.append(t) }
        }
        return out
    }
    if let n = node as? FuncType {
        for p in n.params { out.append(p) }
        if let r = n.ret { out.append(r) }
        return out
    }
    if let n = node as? InoutType {
        if let i = n.inner { out.append(i) }
        return out
    }

    // -- expressions -------------------------------------------------------
    if let n = node as? StringLit {
        for p in n.parts {
            if let e = p.expr { out.append(e) }
        }
        return out
    }
    if let n = node as? MemberExpr {
        if let b = n.base { out.append(b) }
        return out
    }
    if let n = node as? CallExpr {
        if let c = n.callee { out.append(c) }
        for a in n.args {
            if let e = a.expr { out.append(e) }
        }
        if let tc = n.trailing_closure { out.append(tc) }
        for g in n.generic_args { out.append(g) }
        return out
    }
    if let n = node as? SubscriptExpr {
        if let b = n.base { out.append(b) }
        for a in n.args {
            if let e = a.expr { out.append(e) }
        }
        return out
    }
    if let n = node as? BinaryExpr {
        if let l = n.left { out.append(l) }
        if let r = n.right { out.append(r) }
        return out
    }
    if let n = node as? UnaryExpr {
        if let o = n.operand { out.append(o) }
        return out
    }
    if let n = node as? PostfixExpr {
        if let o = n.operand { out.append(o) }
        return out
    }
    if let n = node as? TernaryExpr {
        if let c = n.cond { out.append(c) }
        if let t = n.then_expr { out.append(t) }
        if let e = n.else_expr { out.append(e) }
        return out
    }
    if let n = node as? ForceExpr {
        if let o = n.operand { out.append(o) }
        return out
    }
    if let n = node as? ClosureExpr {
        for p in n.params { out.append(p) }
        if let r = n.ret_type { out.append(r) }
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? ArrayLit {
        for i in n.items { out.append(i) }
        return out
    }
    if let n = node as? DictLit {
        for pair in n.pairs {
            if let k = pair.key { out.append(k) }
            if let v = pair.value { out.append(v) }
        }
        return out
    }
    if let n = node as? TupleLit {
        for item in n.items {
            if let e = item.expr { out.append(e) }
        }
        return out
    }
    if let n = node as? CastExpr {
        if let e = n.expr { out.append(e) }
        if let t = n.ty { out.append(t) }
        return out
    }
    if let n = node as? TypeCheckExpr {
        if let e = n.expr { out.append(e) }
        if let t = n.ty { out.append(t) }
        return out
    }
    if let n = node as? TryExpr {
        if let e = n.expr { out.append(e) }
        return out
    }
    if let n = node as? GenericRefExpr {
        for a in n.args { out.append(a) }
        return out
    }
    if let n = node as? CaseRefExpr {
        for a in n.args {
            if let e = a.expr { out.append(e) }
        }
        return out
    }
    if let n = node as? AssignExpr {
        if let t = n.target { out.append(t) }
        if let v = n.value { out.append(v) }
        return out
    }
    // IntLit / FloatLit / BoolLit / NilLit / MagicLit / Ident / SelfExpr /
    // SuperExpr have no node-valued fields.

    // -- patterns ----------------------------------------------------------
    if let n = node as? LiteralPattern {
        if let e = n.expr { out.append(e) }
        return out
    }
    if let n = node as? RangePattern {
        if let l = n.low { out.append(l) }
        if let h = n.high { out.append(h) }
        return out
    }
    if let n = node as? IsPattern {
        if let t = n.ty { out.append(t) }
        return out
    }
    // WildcardPattern / BindingPattern have no node-valued fields;
    // EnumCasePattern.bindings holds AstCaseBinding (labels and names only).

    // -- conditions --------------------------------------------------------
    if let n = node as? CondBinding {
        if let e = n.expr { out.append(e) }
        return out
    }
    if let n = node as? CondExpr {
        if let e = n.expr { out.append(e) }
        return out
    }
    if let n = node as? CaseCond {
        if let p = n.pattern { out.append(p) }
        if let e = n.expr { out.append(e) }
        return out
    }

    // -- statements --------------------------------------------------------
    if let n = node as? ExprStmt {
        if let e = n.expr { out.append(e) }
        return out
    }
    if let n = node as? VarStmt {
        if let t = n.ty { out.append(t) }
        if let i = n.`init` { out.append(i) }
        return out
    }
    if let n = node as? IfStmt {
        for c in n.conditions { out.append(c) }
        for s in n.then_body { out.append(s) }
        for s in n.else_body { out.append(s) }
        return out
    }
    if let n = node as? GuardStmt {
        for c in n.conditions { out.append(c) }
        for s in n.else_body { out.append(s) }
        return out
    }
    if let n = node as? WhileStmt {
        for c in n.conditions { out.append(c) }
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? RepeatStmt {
        for s in n.body { out.append(s) }
        if let c = n.condition { out.append(c) }
        return out
    }
    if let n = node as? ForStmt {
        if let i = n.iterable { out.append(i) }
        if let w = n.where_cond { out.append(w) }
        for s in n.body { out.append(s) }
        if let p = n.pattern { out.append(p) }
        return out
    }
    if let n = node as? CaseClause {
        for p in n.patterns { out.append(p) }
        if let w = n.where_cond { out.append(w) }
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? SwitchStmt {
        if let s = n.subject { out.append(s) }
        for c in n.cases { out.append(c) }
        return out
    }
    if let n = node as? ReturnStmt {
        if let e = n.expr { out.append(e) }
        return out
    }
    if let n = node as? ThrowStmt {
        if let e = n.expr { out.append(e) }
        return out
    }
    if let n = node as? DeferStmt {
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? DoStmt {
        for s in n.body { out.append(s) }
        for c in n.catches { out.append(c) }
        return out
    }
    if let n = node as? CatchClause {
        for p in n.patterns { out.append(p) }
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? LabeledStmt {
        if let s = n.stmt { out.append(s) }
        return out
    }
    // BreakStmt / ContinueStmt / FallthroughStmt have no node-valued fields.

    // -- declarations ------------------------------------------------------
    if let n = node as? Param {
        if let t = n.ty { out.append(t) }
        if let d = n.`default` { out.append(d) }
        return out
    }
    if let n = node as? TypeAliasDecl {
        if let t = n.ty { out.append(t) }
        return out
    }
    if let n = node as? FuncDecl {
        for p in n.params { out.append(p) }
        if let r = n.ret { out.append(r) }
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? InitDecl {
        for p in n.params { out.append(p) }
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? DeinitDecl {
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? VarDecl {
        if let t = n.ty { out.append(t) }
        if let i = n.`init` { out.append(i) }
        for a in n.accessors { out.append(a) }
        for a in n.property_observers { out.append(a) }
        return out
    }
    if let n = node as? AccessorDecl {
        for s in n.body { out.append(s) }
        return out
    }
    if let n = node as? SubscriptDecl {
        for p in n.params { out.append(p) }
        if let r = n.ret { out.append(r) }
        for a in n.accessors { out.append(a) }
        return out
    }
    if let n = node as? EnumCase {
        for p in n.assoc_params { out.append(p) }
        if let r = n.raw_value { out.append(r) }
        return out
    }
    if let n = node as? StructDecl {
        for m in n.members { out.append(m) }
        return out
    }
    if let n = node as? ClassDecl {
        for m in n.members { out.append(m) }
        return out
    }
    if let n = node as? EnumDecl {
        if let r = n.raw_type { out.append(r) }
        for c in n.cases { out.append(c) }
        for m in n.members { out.append(m) }
        return out
    }
    if let n = node as? ProtocolDecl {
        for m in n.members { out.append(m) }
        return out
    }
    if let n = node as? ExtensionDecl {
        if let t = n.target { out.append(t) }
        for m in n.members { out.append(m) }
        return out
    }
    if let n = node as? Module {
        for d in n.decls { out.append(d) }
        for s in n.statements { out.append(s) }
        for i in n.top_items { out.append(i) }
        return out
    }
    // ImportDecl / OperatorDecl / PrecedenceGroupDecl / ClosureParam: the only
    // node-valued field is ClosureParam.ty (closures list their ClosureParam
    // nodes above, so the traversal reaches it there).
    if let n = node as? ClosureParam {
        if let t = n.ty { out.append(t) }
        return out
    }
    return out
}

// ---------------------------------------------------------------------------
// Checker
// ---------------------------------------------------------------------------

class Checker {
    var module: Module
    var reg: Registry
    var filename: String
    var scopes: [[String: Binding]] = []
    var ctx: FuncCtx = FuncCtx()
    var checked_funcs: [Int] = []
    var global_syms: [String: Binding] = [:]
    var diags: [CompileError] = []

    init(module: Module, registry: Registry, filename: String = "<input>") {
        self.module = module
        self.reg = registry
        self.filename = filename
        self.scopes.append([:])
    }

    // ------------------------------------------------------------------ util
    func error(_ msg: String, _ node: Node? = nil) throws {
        var line = -1
        var col = -1
        if let n = node {
            line = n.line
            col = n.col
        }
        throw CompileError(message: msg, filename: self.filename, line: line,
                           col: col)
    }

    func push_scope() {
        self.scopes.append([:])
    }

    func pop_scope() {
        self.scopes.remove(at: self.scopes.count - 1)
    }

    func declare(_ name: String, _ ty: Ty, _ mutable: Bool = true,
                 _ kind: String = "local", _ field_info: FieldInfo? = nil) {
        let binding = Binding()
        binding.ty = ty
        binding.mutable = mutable
        binding.kind = kind
        binding.field_info = field_info
        var scope = self.scopes[self.scopes.count - 1]
        scope[name] = binding
        self.scopes[self.scopes.count - 1] = scope
    }

    func lookup(_ name: String) -> Binding? {
        var i = self.scopes.count - 1
        while i >= 0 {
            if let binding = self.scopes[i][name] {
                return binding
            }
            i -= 1
        }
        return self.global_syms[name]
    }

    func resolve_ty(_ node: TypeNode?, _ env: [String: Ty]? = nil) throws -> Ty {
        if node == nil {
            return UNKNOWN
        }
        do {
            return try self.reg.resolve_type(node, env ?? [:])
        } catch let e as CompileError {
            throw e
        } catch {
            return UNKNOWN
        }
    }

    func type_name_of(_ name: String) -> String? {
        if PRIM_KINDS[name] != nil {
            return name
        }
        if name == "Any" || name == "AnyObject" || name == "Self" {
            return name
        }
        if let info = self.reg.types[name] {
            return info.name
        }
        return nil
    }

    func _func_type(_ fi: FuncInfo) -> Ty {
        var params: [Ty] = []
        for ty in fi.param_types {
            params.append(ty)
        }
        return Ty.func_ty(params, fi.ret)
    }

    // `checked_funcs` holds node ids: the registry creates one
    // `FuncInfo` per declaration and only those registry-owned instances reach
    // `check_func`, so the declaration's node identity is the stable
    // equivalent.  `ensureNodeId()` assigns an id on first use.
    func ck_func_key(_ fi: FuncInfo) -> Int {
        if let decl = fi.decl {
            return decl.ensureNodeId()
        }
        return -1 - fi.line
    }

    // ------------------------------------------------------------- entry point
    func run() throws {
        self.predeclare_globals()
        try self.check_all_types()
        for item in self.module.top_items {
            if item is Decl {
                continue
            }
            try self.check_stmt(item)
        }
        for decl in self.module.decls {
            if let var_decl = decl as? VarDecl {
                try self.check_global_decl(var_decl)
            }
        }
    }

    // ---------------------------------------------------------------- globals
    func predeclare_globals() throws {
        for decl in self.module.decls {
            if let var_decl = decl as? VarDecl {
                if var_decl.owner != nil {
                    continue
                }
                var ty = UNKNOWN
                if var_decl.ty != nil {
                    ty = try self.resolve_ty(var_decl.ty)
                }
                if ty.kind == "unknown" && var_decl.`init` != nil {
                    ty = self.safe_infer(var_decl.`init`)
                }
                let binding = Binding()
                binding.ty = ty
                binding.mutable = !var_decl.is_let
                binding.kind = "global"
                self.global_syms[var_decl.name] = binding
            }
        }
    }

    func check_global_decl(_ decl: VarDecl) throws {
        var want = UNKNOWN
        if decl.ty != nil {
            want = try self.resolve_ty(decl.ty)
        }
        if decl.`init` == nil {
            return
        }
        let got = try self.infer(decl.`init`, want)
        if want.kind != "unknown" {
            try self.check_convert(decl.`init`, got, want)
        }
    }

    // ----------------------------------------------------- declarations/types
    func check_all_types() throws {
        for (_, info) in self.reg.types {
            if info.decl == nil {
                continue
            }
            try self.check_type_info(info)
        }
        for (_, ext) in self.reg.extensions {
            let info = self.reg.types[ext.target_name]
            try self.check_extension(ext, info)
        }
        for (_, funcs) in self.reg.global_funcs {
            for fi in funcs {
                try self.check_func(fi, nil)
            }
        }
    }

    func check_type_info(_ info: TypeInfo) throws {
        let self_ty = Ty.named(info.name)
        for f in info.fields {
            if f.`default` != nil {
                try self.check_field_default(info, f, self_ty)
            }
            for acc in f.observers {
                try self.check_observer(info, f, acc)
            }
        }
        for (_, sv) in info.static_vars {
            if let cp = sv as? ComputedProp {
                try self.check_accessors(cp.accessors, info, cp.ty, true)
            } else if let fi = sv as? FieldInfo {
                if fi.`default` != nil {
                    try self.check_default_expr(fi.`default`!, fi.ty, info)
                }
            }
        }
        for (_, cp) in info.computed {
            try self.check_accessors(cp.accessors, info, cp.ty, cp.is_static)
        }
        for (_, funcs) in info.methods {
            for fi in funcs {
                try self.check_func(fi, info)
            }
        }
        for (_, funcs) in info.static_funcs {
            for fi in funcs {
                try self.check_func(fi, info)
            }
        }
        for fi in info.inits {
            try self.check_func(fi, info)
        }
        if info.`deinit` != nil {
            try self.check_deinit(info)
        }
        for si in info.subscripts {
            try self.check_subscript(si, info)
        }
    }

    func check_field_default(_ info: TypeInfo, _ f: FieldInfo,
                             _ self_ty: Ty) throws {
        let save = self.ctx
        self.ctx = ck_ctx(info, self_ty, UNKNOWN, f.is_static)
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        self.declare("self", self_ty, false, "field")
        let got = try self.infer(f.`default`, f.ty)
        if f.ty.kind != "unknown" && !f.is_static {
            try self.check_convert(f.`default`, got, f.ty)
        }
    }

    func check_extension(_ ext: ExtensionInfo, _ info: TypeInfo?) throws {
        for (_, funcs) in ext.methods {
            for fi in funcs {
                try self.check_func(fi, info)
            }
        }
        for (_, funcs) in ext.static_funcs {
            for fi in funcs {
                try self.check_func(fi, info)
            }
        }
        for (_, cp) in ext.computed {
            if info != nil {
                try self.check_accessors(cp.accessors, info!, cp.ty,
                                         cp.is_static)
            }
        }
        for fi in ext.inits {
            try self.check_func(fi, info)
        }
        for si in ext.subscripts {
            if info != nil {
                try self.check_subscript(si, info!)
            }
        }
    }

    func check_default_expr(_ expr: Expr, _ want: Ty,
                            _ info: TypeInfo?) throws {
        let save = self.ctx
        var self_ty: Ty? = nil
        if info != nil {
            self_ty = Ty.named(info!.name)
        }
        self.ctx = ck_ctx(info, self_ty)
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        let got = try self.infer(expr, want)
        if want.kind != "unknown" {
            try self.check_convert(expr, got, want)
        }
    }

    func check_deinit(_ info: TypeInfo) throws {
        let save = self.ctx
        self.ctx = ck_ctx(info, Ty.named(info.name), UNKNOWN, false, false,
                          false, true)
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        self.declare("self", Ty.named(info.name), false, "field")
        if let decl = info.`deinit` {
            try self.check_stmts(decl.body)
        }
    }

    func check_accessors(_ accessors: [AccessorDecl], _ info: TypeInfo,
                         _ prop_ty: Ty, _ is_static: Bool = false) throws {
        let self_ty = Ty.named(info.name)
        for acc in accessors {
            try self.check_one_accessor(info, acc, prop_ty, is_static, self_ty)
        }
    }

    func check_one_accessor(_ info: TypeInfo, _ acc: AccessorDecl,
                            _ prop_ty: Ty, _ is_static: Bool,
                            _ self_ty: Ty) throws {
        let save = self.ctx
        var ret_ty = VOID
        if acc.kind == "get" {
            ret_ty = prop_ty
        }
        self.ctx = ck_ctx(info, self_ty, ret_ty, is_static)
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        if !is_static {
            self.declare("self", self_ty, false, "field")
        }
        if acc.kind == "set" {
            self.declare(ck_param_or(acc.param, "newValue"), prop_ty, true)
        } else if acc.kind == "willSet" {
            self.declare(ck_param_or(acc.param, "newValue"), prop_ty, false)
        } else if acc.kind == "didSet" {
            self.declare(ck_param_or(acc.param, "oldValue"), prop_ty, false)
        }
        let body = acc.body
        if acc.kind == "get" && body.count == 1 && body[0] is ExprStmt {
            let stmt = body[0] as! ExprStmt
            let got = try self.infer(stmt.expr, prop_ty)
            if prop_ty.kind != "unknown" {
                try self.check_convert(stmt.expr, got, prop_ty)
            }
        } else {
            try self.check_stmts(body)
        }
    }

    func check_observer(_ info: TypeInfo, _ f: FieldInfo,
                        _ acc: AccessorDecl) throws {
        let save = self.ctx
        self.ctx = ck_ctx(info, Ty.named(info.name))
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        self.declare("self", Ty.named(info.name), false, "field")
        if acc.kind == "didSet" {
            self.declare(ck_param_or(acc.param, "oldValue"), f.ty, false)
        } else {
            self.declare(ck_param_or(acc.param, "newValue"), f.ty, false)
        }
        try self.check_stmts(acc.body)
    }

    func check_subscript(_ si: SubscriptInfo, _ info: TypeInfo) throws {
        let save = self.ctx
        self.ctx = ck_ctx(info, Ty.named(info.name), si.ret, si.is_static)
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        if !si.is_static {
            self.declare("self", Ty.named(info.name), false, "field")
        }
        var i = 0
        while i < si.params.count && i < si.param_types.count {
            self.declare(si.params[i].name, si.param_types[i], false)
            i += 1
        }
        for acc in si.accessors {
            if acc.kind == "set" {
                self.declare(ck_param_or(acc.param, "newValue"), si.ret, true)
            }
        }
        for acc in si.accessors {
            let body = acc.body
            if acc.kind == "get" && body.count == 1 && body[0] is ExprStmt {
                let stmt = body[0] as! ExprStmt
                let got = try self.infer(stmt.expr, si.ret)
                if si.ret.kind != "unknown" {
                    try self.check_convert(stmt.expr, got, si.ret)
                }
            } else {
                try self.check_stmts(body)
            }
        }
    }

    func check_func(_ fi: FuncInfo, _ info: TypeInfo?) throws {
        if fi.body.isEmpty {
            return
        }
        let key = self.ck_func_key(fi)
        if self.checked_funcs.contains(key) {
            return
        }
        self.checked_funcs.append(key)
        var self_ty: Ty? = nil
        if info != nil {
            self_ty = Ty.named(info!.name)
        }
        let save = self.ctx
        self.ctx = ck_ctx(info, self_ty, fi.ret, fi.is_static, fi.is_init,
                          fi.failable, false)
        if fi.ret.kind == "unknown" {
            self.ctx.ret_ty = UNKNOWN
        }
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        if info != nil && !fi.is_static {
            self.declare("self", self_ty!, false, "field")
        }
        var i = 0
        while i < fi.params.count && i < fi.param_types.count {
            let p = fi.params[i]
            let ty = fi.param_types[i]
            if p.is_variadic {
                self.declare(p.name, Ty.array(ty), false)
            } else {
                self.declare(p.name, ty, p.is_inout)
            }
            i += 1
        }
        i = 0
        while i < fi.params.count && i < fi.param_types.count {
            let p = fi.params[i]
            let ty = fi.param_types[i]
            if p.`default` != nil {
                let got = try self.infer(p.`default`, ty)
                if ty.kind != "unknown" {
                    try self.check_convert(p.`default`, got, ty)
                }
            }
            i += 1
        }
        let ret = self.ctx.ret_ty
        if ret.kind == "unknown" && !fi.is_init {
            self.ctx.ret_ty = try self.infer_return_type(fi.body, VOID)
        }
        let body = fi.body
        var implicit = false
        if !fi.is_init && body.count == 1 && body[0] is ExprStmt {
            implicit = true
        }
        if implicit && !self.ctx.ret_ty.is_void {
            let stmt = body[0] as! ExprStmt
            let got = try self.infer(stmt.expr, self.ctx.ret_ty)
            if self.ctx.ret_ty.kind != "unknown" {
                try self.check_convert(stmt.expr, got, self.ctx.ret_ty)
            }
        } else {
            try self.check_stmts(body)
        }
    }

    func infer_return_type(_ body: [Stmt], _ default_ty: Ty) throws -> Ty {
        var types: [Ty] = []
        var nodes: [Node] = []
        for stmt in body {
            nodes.append(stmt)
        }
        try self._collect_return_nodes(nodes, &types)
        for ty in types {
            if ty.kind != "unknown" {
                return ty
            }
        }
        return default_ty
    }

    // `_collect_return_types` equivalent.  It recurses through every child
    // field; `ck_children` supplies the child nodes in that order.  The `inout`
    // accumulator collects one return type per node.
    func _collect_return_nodes(_ nodes: [Node], _ out: inout [Ty]) throws {
        for node in nodes {
            if let ret = node as? ReturnStmt {
                if ret.expr == nil {
                    out.append(VOID)
                } else {
                    out.append(self.safe_infer(ret.expr))
                }
                continue
            }
            try self._collect_return_nodes(ck_children(node), &out)
        }
    }

    // ------------------------------------------------------------ statements
    func check_stmts(_ stmts: [Stmt]) throws {
        for stmt in stmts {
            try self.check_stmt(stmt)
        }
    }

    func check_stmt(_ stmt: Node?) throws {
        if stmt == nil {
            return
        }
        let s = stmt!
        if let var_stmt = s as? VarStmt {
            var want = UNKNOWN
            if var_stmt.ty != nil {
                want = try self.resolve_ty(var_stmt.ty)
            }
            var got = UNKNOWN
            if var_stmt.`init` != nil {
                got = try self.infer(var_stmt.`init`, want)
            }
            if var_stmt.ty != nil && want.kind != "unknown" &&
                var_stmt.`init` != nil {
                try self.check_convert(var_stmt.`init`, got, want)
            }
            var ty = got
            if var_stmt.ty != nil {
                ty = want
            }
            if !var_stmt.names.isEmpty {
                let elem = self.tuple_elements(ty)
                var i = 0
                for name in var_stmt.names {
                    var elem_ty = UNKNOWN
                    if i < elem.count {
                        elem_ty = elem[i]
                    }
                    self.declare(name, elem_ty, !var_stmt.is_let)
                    i += 1
                }
            } else if !var_stmt.name.isEmpty {
                self.declare(var_stmt.name, ty, !var_stmt.is_let)
            }
            return
        }
        if let expr_stmt = s as? ExprStmt {
            let _ = try self.infer(expr_stmt.expr)
            return
        }
        if let if_stmt = s as? IfStmt {
            self.push_scope()
            try self.check_conditions(if_stmt.conditions)
            try self.check_stmts(if_stmt.then_body)
            self.pop_scope()
            if !if_stmt.else_body.isEmpty {
                if if_stmt.else_body.count == 1 &&
                    if_stmt.else_body[0] is IfStmt {
                    try self.check_stmt(if_stmt.else_body[0])
                } else {
                    self.push_scope()
                    try self.check_stmts(if_stmt.else_body)
                    self.pop_scope()
                }
            }
            return
        }
        if let guard_stmt = s as? GuardStmt {
            try self.check_conditions(guard_stmt.conditions)
            try self._validate_guard_exit(guard_stmt)
            self.push_scope()
            try self.check_stmts(guard_stmt.else_body)
            self.pop_scope()
            return
        }
        if let while_stmt = s as? WhileStmt {
            let save = self.ctx.loop_depth
            self.ctx.loop_depth += 1
            self.push_scope()
            try self.check_conditions(while_stmt.conditions)
            try self.check_stmts(while_stmt.body)
            self.pop_scope()
            self.ctx.loop_depth = save
            return
        }
        if let repeat_stmt = s as? RepeatStmt {
            let save = self.ctx.loop_depth
            self.ctx.loop_depth += 1
            self.push_scope()
            try self.check_stmts(repeat_stmt.body)
            self.pop_scope()
            if repeat_stmt.condition != nil {
                let _ = try self.infer(repeat_stmt.condition)
            }
            self.ctx.loop_depth = save
            return
        }
        if let for_stmt = s as? ForStmt {
            let iter_ty = try self.infer(for_stmt.iterable)
            let elem = self.iter_element(iter_ty)
            let save = self.ctx.loop_depth
            self.ctx.loop_depth += 1
            self.push_scope()
            let names = for_stmt.names
            var i = 0
            for name in names {
                if !name.isEmpty {
                    if names.count > 1 {
                        let parts = self.tuple_elements(elem)
                        var part_ty = UNKNOWN
                        if i < parts.count {
                            part_ty = parts[i]
                        }
                        self.declare(name, part_ty)
                    } else {
                        self.declare(name, elem)
                    }
                }
                i += 1
            }
            if for_stmt.pattern != nil {
                try self.check_pattern(for_stmt.pattern, elem)
            }
            if for_stmt.where_cond != nil {
                let _ = try self.infer(for_stmt.where_cond)
            }
            try self.check_stmts(for_stmt.body)
            self.pop_scope()
            self.ctx.loop_depth = save
            return
        }
        if let switch_stmt = s as? SwitchStmt {
            let subject = try self.infer(switch_stmt.subject)
            let save = self.ctx.switch_depth
            self.ctx.switch_depth += 1
            let cases = switch_stmt.cases
            var idx = 0
            for case_clause in cases {
                self.push_scope()
                for pat in case_clause.patterns {
                    try self.check_pattern(pat, subject)
                }
                if case_clause.where_cond != nil {
                    let _ = try self.infer(case_clause.where_cond)
                }
                try self.check_stmts(case_clause.body)
                if !case_clause.body.isEmpty &&
                    case_clause.body[case_clause.body.count - 1] is FallthroughStmt {
                    if idx + 1 >= cases.count {
                        try self.error(
                            "'fallthrough' cannot transfer control out of the " +
                            "switch (no following case)",
                            case_clause.body[case_clause.body.count - 1])
                    }
                }
                self.pop_scope()
                idx += 1
            }
            self.ctx.switch_depth = save
            return
        }
        if let do_stmt = s as? DoStmt {
            self.push_scope()
            try self.check_stmts(do_stmt.body)
            self.pop_scope()
            for clause in do_stmt.catches {
                self.push_scope()
                if clause.name != nil {
                    if !clause.name!.isEmpty {
                        self.declare(clause.name!, UNKNOWN, false)
                    }
                }
                for pat in clause.patterns {
                    try self.check_pattern(pat as? Pattern, Ty.named("Error"))
                }
                try self.check_stmts(clause.body)
                self.pop_scope()
            }
            return
        }
        if let defer_stmt = s as? DeferStmt {
            self.push_scope()
            try self.check_stmts(defer_stmt.body)
            self.pop_scope()
            return
        }
        if let return_stmt = s as? ReturnStmt {
            try self.check_return(return_stmt)
            return
        }
        if let throw_stmt = s as? ThrowStmt {
            let _ = try self.infer(throw_stmt.expr)
            return
        }
        if s is BreakStmt || s is ContinueStmt {
            return
        }
        if let fallthrough_stmt = s as? FallthroughStmt {
            if self.ctx.switch_depth == 0 {
                try self.error(
                    "'fallthrough' cannot transfer control out of the " +
                    "switch (no following case)", fallthrough_stmt)
            }
            return
        }
        if let labeled_stmt = s as? LabeledStmt {
            try self.check_stmt(labeled_stmt.stmt)
            return
        }
        if s is Decl {
            return
        }
        try self.walk_unknown(s)
    }

    func check_return(_ stmt: ReturnStmt) throws {
        if self.ctx.failable_init {
            if stmt.expr == nil || stmt.expr is NilLit {
                return
            }
            try self.error("a failable initializer can only return nil or fall " +
                           "through to the end of the body", stmt)
        }
        let ret = self.ctx.ret_ty
        if stmt.expr == nil {
            if !ret.is_void && ret.kind != "unknown" {
                try self.error("non-void function must return a value", stmt)
            }
            return
        }
        let got = try self.infer(stmt.expr, ret)
        if ret.kind != "unknown" && !ret.is_void {
            try self.check_convert(stmt.expr, got, ret)
        }
    }

    func _validate_guard_exit(_ stmt: GuardStmt) throws {
        let body = stmt.else_body
        if body.isEmpty {
            try self.error("guard body must not be empty", stmt)
        }
        let last = body[body.count - 1]
        var ok = false
        if last is ReturnStmt || last is BreakStmt || last is ContinueStmt ||
            last is ThrowStmt {
            ok = true
        }
        if let expr_stmt = last as? ExprStmt {
            if let e = expr_stmt.expr {
                if let call = e as? CallExpr {
                    if let c = call.callee {
                        if let callee = c as? Ident {
                            if callee.name == "fatalError" ||
                                callee.name == "preconditionFailure" {
                                ok = true
                            }
                        }
                    }
                }
            }
        }
        if !ok {
            try self.error("guard body must end with return, break, continue, " +
                           "throw or fatalError", stmt)
        }
    }

    func check_conditions(_ conditions: [Node]) throws {
        for cond in conditions {
            if let c = cond as? CondExpr {
                let _ = try self.infer(c.expr)
            } else if let c = cond as? CondBinding {
                let ty = try self.infer(c.expr)
                var inner = ty
                if ty.is_optional {
                    inner = ty.inner
                }
                self.declare(c.name, inner, c.kind == "var")
            } else if let c = cond as? CaseCond {
                let ty = try self.infer(c.expr)
                try self.check_pattern(c.pattern, ty)
            } else {
                let _ = try self.infer(cond as? Expr)
            }
        }
    }

    // --------------------------------------------------------------- patterns
    func check_pattern(_ pat: Pattern?, _ subject: Ty) throws {
        if pat == nil {
            try self.walk_unknown(nil)
            return
        }
        let p = pat!
        if p is WildcardPattern {
            return
        }
        if let literal = p as? LiteralPattern {
            let _ = try self.infer(literal.expr)
            return
        }
        if let binding = p as? BindingPattern {
            if !binding.name.isEmpty && binding.name != "_" {
                var ty = subject
                if binding.optional_unwrap {
                    ty = subject.inner
                }
                self.declare(binding.name, ty, binding.kind == "var")
            }
            return
        }
        if let is_pat = p as? IsPattern {
            let _ = try self.resolve_ty(is_pat.ty)
            return
        }
        if let range_pat = p as? RangePattern {
            let _ = try self.infer(range_pat.low)
            let _ = try self.infer(range_pat.high)
            return
        }
        if let enum_pat = p as? EnumCasePattern {
            let info = self.reg.type_info(subject)
            if info != nil && info!.kind == "enum" {
                let case_info = info!.enum_case(enum_pat.case_name)
                if case_info == nil {
                    try self.error("type '\(info!.name)' has no case " +
                                   "'\(enum_pat.case_name)'", enum_pat)
                }
                self.ck_declare_enum_bindings(enum_pat)
            } else {
                self.ck_declare_enum_bindings(enum_pat)
            }
            return
        }
        try self.walk_unknown(p)
    }

    func ck_declare_enum_bindings(_ pat: EnumCasePattern) {
        for binding in pat.bindings {
            if let name = binding.name {
                if !name.isEmpty && name != "_" {
                    self.declare(name, UNKNOWN)
                }
            }
        }
    }

    // ------------------------------------------------------------ expressions
    func safe_infer(_ node: Expr?) -> Ty {
        do {
            return try self.infer(node)
        } catch {
            return UNKNOWN
        }
    }

    func infer(_ node: Expr?, _ expected: Ty? = nil) throws -> Ty {
        if node == nil {
            return UNKNOWN
        }
        let n = node!
        if n is IntLit {
            return INT
        }
        if n is FloatLit {
            return DOUBLE
        }
        if n is BoolLit {
            return BOOL
        }
        if let lit = n as? StringLit {
            try self.infer_string_parts(lit)
            return STRING
        }
        if n is NilLit {
            return Ty.optional(UNKNOWN)
        }
        if let magic = n as? MagicLit {
            if magic.kind == "line" || magic.kind == "column" {
                return INT
            }
            return STRING
        }
        if let ident = n as? Ident {
            return try self.infer_ident(ident)
        }
        if n is SelfExpr {
            return self.ctx.self_ty ?? UNKNOWN
        }
        if n is SuperExpr {
            if let info = self.ctx.type_info {
                if let sup = info.superclass {
                    return Ty.named(sup.name)
                }
            }
            return self.ctx.self_ty ?? UNKNOWN
        }
        if let member = n as? MemberExpr {
            return try self.infer_member(member, expected)
        }
        if let call = n as? CallExpr {
            return try self.infer_call(call, expected)
        }
        if let sub = n as? SubscriptExpr {
            return try self.infer_subscript(sub)
        }
        if let binary = n as? BinaryExpr {
            return try self.infer_binary(binary)
        }
        if let unary = n as? UnaryExpr {
            let _ = try self.infer(unary.operand)
            if unary.op == "!" {
                return BOOL
            }
            return self.safe_infer(unary.operand)
        }
        if let postfix = n as? PostfixExpr {
            let _ = try self.infer(postfix.operand)
            return self.safe_infer(postfix.operand)
        }
        if let ternary = n as? TernaryExpr {
            let _ = try self.infer(ternary.cond)
            let then_ty = try self.infer(ternary.then_expr, expected)
            let else_ty = try self.infer(ternary.else_expr, expected)
            if then_ty.kind != "unknown" {
                return then_ty
            }
            return else_ty
        }
        if let force = n as? ForceExpr {
            let ty = try self.infer(force.operand)
            if ty.is_optional {
                return ty.inner
            }
            return ty
        }
        if let cast = n as? CastExpr {
            let ty = try self.resolve_ty(cast.ty)
            let _ = try self.infer(cast.expr)
            if cast.mode == "as?" {
                return Ty.optional(ty)
            }
            return ty
        }
        if let check = n as? TypeCheckExpr {
            let _ = try self.infer(check.expr)
            let _ = try self.resolve_ty(check.ty)
            return BOOL
        }
        if let try_expr = n as? TryExpr {
            let ty = try self.infer(try_expr.expr)
            if try_expr.mode == "try?" {
                return Ty.optional(ty)
            }
            return ty
        }
        if let closure = n as? ClosureExpr {
            return try self.infer_closure(closure)
        }
        if let array = n as? ArrayLit {
            var elem = UNKNOWN
            var elem_expected: Ty? = nil
            if expected != nil && expected!.kind == "array" {
                elem_expected = expected!.elem
            }
            for item in array.items {
                let ty = try self.infer(item, elem_expected)
                if ty.kind != "unknown" {
                    elem = ty
                }
            }
            return Ty.array(elem)
        }
        if let dict = n as? DictLit {
            var key_ty = UNKNOWN
            var val_ty = UNKNOWN
            for pair in dict.pairs {
                let kt = try self.infer(pair.key)
                let vt = try self.infer(pair.value)
                if kt.kind != "unknown" {
                    key_ty = kt
                }
                if vt.kind != "unknown" {
                    val_ty = vt
                }
            }
            return Ty.dict(key_ty, val_ty)
        }
        if let tuple_lit = n as? TupleLit {
            var types: [Ty] = []
            var labels: [String] = []
            for item in tuple_lit.items {
                var label = ""
                if let l = item.label {
                    label = l
                }
                labels.append(label)
                types.append(try self.infer(item.expr))
            }
            var any_label = false
            for l in labels {
                if !l.isEmpty {
                    any_label = true
                }
            }
            if any_label {
                return Ty.tuple(types, labels)
            }
            return Ty.tuple(types)
        }
        if let case_ref = n as? CaseRefExpr {
            return try self.infer_case_ref(case_ref, expected)
        }
        if let generic_ref = n as? GenericRefExpr {
            return Ty(kind: "type", name: generic_ref.name)
        }
        if let assign = n as? AssignExpr {
            try self.check_assign(assign)
            return VOID
        }
        try self.walk_unknown(n)
        return UNKNOWN
    }

    func infer_string_parts(_ node: StringLit) throws {
        for part in node.parts {
            if part.kind == "expr" && part.expr != nil {
                let _ = try self.infer(part.expr)
            }
        }
    }

    func infer_ident(_ node: Ident) throws -> Ty {
        let name = node.name
        if let binding = self.lookup(name) {
            return binding.ty
        }
        if let info = self.ctx.type_info {
            let self_ty = Ty.named(info.name)
            if !self.ctx.is_static {
                if let fld = self.reg.field_info(self_ty, name) {
                    return self.reg.field_type(self_ty, name) ?? fld.ty
                }
                if let cp = self.reg.computed_prop(self_ty, name) {
                    return cp.ty
                }
                let methods = self.reg.find_methods(self_ty, name)
                if !methods.isEmpty {
                    return self._func_type(methods[0])
                }
            } else {
                if let sv = info.static_vars[name] {
                    return sv.ty
                }
                let funcs = info.static_funcs[name] ?? []
                if !funcs.isEmpty {
                    return self._func_type(funcs[0])
                }
            }
        }
        if let tname = self.type_name_of(name) {
            return Ty(kind: "type", name: tname)
        }
        let funcs = self.reg.find_functions(name)
        if !funcs.isEmpty {
            return self._func_type(funcs[0])
        }
        if CK_BUILTIN_FUNCS.contains(name) || BUILTIN_MEMBERS.contains(name) {
            return UNKNOWN
        }
        return UNKNOWN
    }

    func infer_member(_ node: MemberExpr, _ expected: Ty?) throws -> Ty {
        let base = node.base
        let name = node.name
        // Static access through a type name / generic reference.
        var type_base: String? = nil
        if let b = base {
            if let ident = b as? Ident {
                if self.lookup(ident.name) == nil {
                    type_base = self.type_name_of(ident.name)
                }
            } else if let generic = b as? GenericRefExpr {
                type_base = generic.name
            } else if b is SelfExpr {
                type_base = nil
            }
        }
        if type_base != nil {
            return try self.static_member(type_base!, name, node)
        }
        let bty = try self.infer(base, expected)
        if bty.kind == "type" {
            return try self.static_member(bty.name, name, node)
        }
        var recv_ty = bty
        if recv_ty.is_optional && !node.optional {
            recv_ty = recv_ty.inner
        }
        let result = try self.instance_member(recv_ty, name, node)
        if node.optional {
            return Ty.optional(result)
        }
        return result
    }

    func static_member(_ type_name: String, _ name: String,
                       _ node: Node?) throws -> Ty {
        if let info = self.reg.types[type_name] {
            if let nested = info.nested[name] {
                return Ty(kind: "type", name: nested.name)
            }
            if let sv = info.static_vars[name] {
                return sv.ty
            }
            let funcs = info.static_funcs[name] ?? []
            if !funcs.isEmpty {
                return self._func_type(funcs[0])
            }
            if name == "allCases" {
                return Ty.array(Ty.named(info.name))
            }
            if name == "rawValue" || name == "fromRaw" {
                return UNKNOWN
            }
            if info.kind == "enum" {
                if let case_info = info.enum_case(name) {
                    if case_info.has_assoc {
                        var param_tys: [Ty] = []
                        for entry in case_info.assoc {
                            param_tys.append(entry.ty)
                        }
                        return Ty.func_ty(param_tys, Ty.named(info.name))
                    }
                    return Ty.named(info.name)
                }
                try self.error("enum '\(info.name)' has no case '\(name)'", node)
            }
            try self.error("type '\(info.name)' has no static member '\(name)'",
                           node)
        }
        if PRIM_KINDS[type_name] != nil || type_name == "Any" ||
            type_name == "AnyObject" {
            return UNKNOWN
        }
        return UNKNOWN
    }

    func instance_member(_ ty: Ty, _ name: String, _ node: Node?) throws -> Ty {
        if ty.kind == "named" {
            if let info = self.reg.type_info(ty) {
                if info.kind == "protocol" {
                    return self.protocol_member(info, name)
                }
                if let fld = self.reg.field_info(ty, name) {
                    return self.reg.field_type(ty, name) ?? fld.ty
                }
                if let cp = self.reg.computed_prop(ty, name) {
                    return cp.ty
                }
                if info.kind == "enum" {
                    if let case_info = info.enum_case(name) {
                        if !case_info.has_assoc {
                            return Ty.named(info.name)
                        }
                    }
                    if name == "rawValue" && info.raw_type != nil {
                        return info.raw_type!
                    }
                }
                let methods = self.reg.find_methods(ty, name)
                if !methods.isEmpty {
                    return self._func_type(methods[0])
                }
                if name == "description" || name == "hashValue" ||
                    name == "debugDescription" {
                    if name != "hashValue" {
                        return STRING
                    }
                    return INT
                }
                if PROTOCOL_NAMES.contains(name) {
                    return UNKNOWN
                }
                try self.error("type '\(info.name)' has no member '\(name)'",
                               node)
            }
            if PROTOCOL_NAMES.contains(name) {
                return UNKNOWN
            }
            return UNKNOWN
        }
        if ty.kind == "tuple" {
            if ck_is_digit(name) {
                let idx = ck_parse_int_digits(name)
                if idx < ty.args.count {
                    return ty.args[idx]
                }
                try self.error("tuple has no element \(idx)", node)
            }
            if ty.labels.contains(name) {
                let idx = ck_label_index(ty.labels, name)
                return ty.args[idx]
            }
            try self.error("tuple has no member '\(name)'", node)
        }
        if ty.kind == "unknown" || ty.kind == "any" || ty.kind == "generic" ||
            ty.kind == "type" || ty.kind == "func" {
            return UNKNOWN
        }
        if ty.kind == "optional" {
            return try self.instance_member(ty.inner, name, node)
        }
        if BUILTIN_MEMBERS.contains(name) {
            return UNKNOWN
        }
        try self.error("value of type '\(ty_to_str(ty))' has no member '\(name)'",
                       node)
        return UNKNOWN
    }

    func protocol_member(_ info: TypeInfo, _ name: String) -> Ty {
        if let fld = info.field(name) {
            return fld.ty
        }
        if let cp = info.computed[name] {
            return cp.ty
        }
        let funcs = info.methods[name] ?? []
        if !funcs.isEmpty {
            return self._func_type(funcs[0])
        }
        return UNKNOWN
    }

    func infer_subscript(_ node: SubscriptExpr) throws -> Ty {
        let base_ty = try self.infer(node.base)
        let args = node.args
        for arg in args {
            let _ = try self.infer(arg.expr)
        }
        let user = self.reg.find_subscripts(base_ty)
        if !user.isEmpty {
            if let si = self.pick_overload(user, args) {
                return si.ret
            }
        }
        if base_ty.kind == "array" {
            return base_ty.elem
        }
        if base_ty.kind == "dict" {
            return Ty.optional(base_ty.value)
        }
        if base_ty.kind == "string" {
            return CHAR
        }
        return UNKNOWN
    }

    func infer_case_ref(_ node: CaseRefExpr, _ expected: Ty?) throws -> Ty {
        for arg in node.args {
            let _ = try self.infer(arg.expr)
        }
        if expected != nil {
            var ty = expected!
            if ty.is_optional {
                ty = ty.inner
            }
            let info = self.reg.type_info(ty)
            if info != nil && info!.kind == "enum" {
                let case_info = info!.enum_case(node.name)
                if case_info == nil {
                    try self.error("type '\(info!.name)' has no case " +
                                   "'\(node.name)'", node)
                }
                return ty
            }
        }
        return UNKNOWN
    }

    func infer_binary(_ node: BinaryExpr) throws -> Ty {
        let op = node.op
        let left = try self.infer(node.left)
        let right = try self.infer(node.right)
        if COMPARISON_OPS.contains(op) || LOGICAL_OPS.contains(op) {
            return BOOL
        }
        if op == "??" {
            if left.is_optional {
                if right.kind == "unknown" {
                    return left.inner
                }
                return right
            }
            return right
        }
        if op == "..." || op == "..<" {
            if left.kind != "unknown" {
                return Ty.range(left)
            }
            return Ty.range(INT)
        }
        let user = self.reg.find_operators("infix", op)
        if !user.isEmpty {
            return user[0].ret
        }
        if op == "+" && (left.kind == "string" || right.kind == "string") {
            return STRING
        }
        if op == "+" && left.kind == "array" {
            return left
        }
        if ARITH_OPS.contains(op) {
            if left.kind == "float" || left.kind == "float32" ||
                left.kind == "float64" || right.kind == "float" ||
                right.kind == "float32" || right.kind == "float64" {
                return DOUBLE
            }
            if left.is_numeric && right.is_numeric {
                return INT
            }
            return UNKNOWN
        }
        return UNKNOWN
    }

    func infer_closure(_ node: ClosureExpr) throws -> Ty {
        let save = self.ctx
        self.push_scope()
        defer {
            self.pop_scope()
            self.ctx = save
        }
        var params: [Ty] = []
        for p in node.params {
            var ty = UNKNOWN
            if p.ty != nil {
                ty = try self.resolve_ty(p.ty)
            }
            params.append(ty)
            var name = "$0"
            if !p.name.isEmpty {
                name = p.name
            }
            self.declare(name, ty, false)
        }
        if node.uses_implicit_params {
            for i in 0..<10 {
                self.declare("$\(i)", UNKNOWN, false)
            }
        }
        var ret = UNKNOWN
        if node.ret_type != nil {
            ret = try self.resolve_ty(node.ret_type)
        }
        self.ctx = ck_ctx(self.ctx.type_info, self.ctx.self_ty, UNKNOWN)
        let body = node.body
        var implicit = false
        if node.implicit_return && body.count == 1 && body[0] is ExprStmt {
            implicit = true
        }
        if implicit {
            let stmt = body[0] as! ExprStmt
            var ret_expected: Ty? = nil
            if ret.kind != "unknown" {
                ret_expected = ret
            }
            let got = try self.infer(stmt.expr, ret_expected)
            if ret.kind == "unknown" {
                ret = got
            }
        } else {
            try self.check_stmts(body)
            if ret.kind == "unknown" {
                ret = try self.infer_return_type(body, VOID)
            }
        }
        return Ty.func_ty(params, ret)
    }

    // ----------------------------------------------------------------- calls
    func infer_call(_ node: CallExpr, _ expected: Ty?) throws -> Ty {
        var args = node.args
        if let trailing = node.trailing_closure {
            let arg = CallArg()
            arg.label = "__trailing__"
            arg.expr = trailing
            args.append(arg)
        }
        if let callee = node.callee {
            if let ident = callee as? Ident {
                let name = ident.name
                if NIMX_FUNCS.contains(name) {
                    try self.error("'\(name)' was provided by the retired Nimx " +
                                   "native module; import the 'Dui' module of " +
                                   "SwimUI (examples/ui/Dui.sw) for the dui " +
                                   "binding instead",
                                   node)
                }
                if let tname = self.type_name_of(name) {
                    if name != "Any" && name != "AnyObject" {
                        return try self.construct(tname, node, args)
                    }
                }
                let funcs = self.reg.find_functions(name)
                if !funcs.isEmpty {
                    return try self.call_overloads(funcs, node, args)
                }
                if CK_BUILTIN_FUNCS.contains(name) {
                    for arg in args {
                        let _ = try self.infer(arg.expr)
                    }
                    return UNKNOWN
                }
                for arg in args {
                    let _ = try self.infer(arg.expr)
                }
                return UNKNOWN
            }
            if let member = callee as? MemberExpr {
                return try self.infer_method_call(member, node, args)
            }
            if callee is SubscriptExpr {
                for arg in args {
                    let _ = try self.infer(arg.expr)
                }
                return UNKNOWN
            }
            if callee is GenericRefExpr {
                for arg in args {
                    let _ = try self.infer(arg.expr)
                }
                return UNKNOWN
            }
        }
        let callee_ty = try self.infer(node.callee)
        for arg in args {
            let _ = try self.infer(arg.expr)
        }
        if callee_ty.kind == "func" {
            return callee_ty.ret
        }
        return UNKNOWN
    }

    func infer_method_call(_ callee: MemberExpr, _ node: Expr?,
                           _ args: [CallArg]) throws -> Ty {
        let base = callee.base
        let name = callee.name
        if let b = base {
            if let ident = b as? Ident {
                if self.lookup(ident.name) == nil {
                    if let tname = self.type_name_of(ident.name) {
                        return try self.static_call(tname, name, node, args)
                    }
                }
            }
        }
        var bty = try self.infer(base)
        if bty.kind == "type" {
            return try self.static_call(bty.name, name, node, args)
        }
        if bty.is_optional {
            bty = bty.inner
        }
        let info = self.reg.type_info(bty)
        if info != nil && info!.kind == "enum" {
            let case_info = info!.enum_case(name)
            if case_info != nil && case_info!.has_assoc {
                try self.bind_payload(case_info!, node, args)
                let ret = Ty.named(info!.name)
                if callee.optional {
                    return Ty.optional(ret)
                }
                return ret
            }
        }
        let methods = self.reg.find_methods(bty, name)
        if !methods.isEmpty {
            self.validate_defaults(methods)
            let ret = try self.call_overloads(methods, node, args)
            if callee.optional {
                return Ty.optional(ret)
            }
            return ret
        }
        if info != nil {
            if let fld = self.reg.field_info(bty, name) {
                let fty = self.reg.field_type(bty, name) ?? fld.ty
                for arg in args {
                    let _ = try self.infer(arg.expr)
                }
                if fty.kind == "func" {
                    return fty.ret
                }
                return UNKNOWN
            }
            if self.reg.computed_prop(bty, name) != nil {
                for arg in args {
                    let _ = try self.infer(arg.expr)
                }
                return UNKNOWN
            }
        }
        for arg in args {
            let _ = try self.infer(arg.expr)
        }
        if BUILTIN_MEMBERS.contains(name) {
            return UNKNOWN
        }
        // Method that does not exist: report the same message as a member read.
        return try self.instance_member(bty, name, callee)
    }

    func static_call(_ type_name: String, _ name: String, _ node: Expr?,
                     _ args: [CallArg]) throws -> Ty {
        if let info = self.reg.types[type_name] {
            if info.kind == "enum" {
                let case_info = info.enum_case(name)
                if case_info != nil && case_info!.has_assoc {
                    try self.bind_payload(case_info!, node, args)
                    return Ty.named(info.name)
                }
            }
            let funcs = info.static_funcs[name] ?? []
            if !funcs.isEmpty {
                self.validate_defaults(funcs)
                return try self.call_overloads(funcs, node, args)
            }
            if let sv = info.static_vars[name] {
                for arg in args {
                    let _ = try self.infer(arg.expr)
                }
                return sv.ty
            }
        }
        for arg in args {
            let _ = try self.infer(arg.expr)
        }
        return UNKNOWN
    }

    func construct(_ name: String, _ node: Expr?, _ args: [CallArg]) throws -> Ty {
        if let info = self.reg.types[name] {
            let ty = Ty.named(name)
            if info.kind == "struct" &&
                self.reg.has_synthesized_memberwise_init(info) {
                try self.check_memberwise_init(info, node, args)
                return ty
            }
            let inits = self.reg.find_inits(ty)
            if !inits.isEmpty {
                self.validate_defaults(inits)
                let _ = try self.call_overloads(inits, node, args, true)
            } else {
                for arg in args {
                    let _ = try self.infer(arg.expr)
                }
            }
            return ty
        }
        if PRIM_KINDS[name] != nil {
            for arg in args {
                let _ = try self.infer(arg.expr)
            }
            return UNKNOWN
        }
        for arg in args {
            let _ = try self.infer(arg.expr)
        }
        return UNKNOWN
    }

    func check_memberwise_init(_ info: TypeInfo, _ node: Expr?,
                               _ args: [CallArg]) throws {
        var params: [Param] = []
        var param_types: [Ty] = []
        for f in info.fields {
            if f.is_static {
                continue
            }
            let p = Param()
            p.label = f.name
            p.name = f.name
            p.ty = nil
            p.`default` = f.`default`
            p.line = f.line
            params.append(p)
            param_types.append(f.ty)
        }
        try self._bind_and_check(params, param_types, node, args)
    }

    func validate_defaults(_ funcs: [FuncInfo]) {
        return
    }

    func call_overloads(_ funcs: [FuncInfo], _ node: Expr?,
                        _ args: [CallArg], _ is_init: Bool = false) throws -> Ty {
        var errors: [CompileError] = []
        for fi in funcs {
            do {
                try self._bind_and_check(fi.params, fi.param_types, node, args)
                if !is_init {
                    return fi.ret
                }
                if let owner = fi.owner {
                    return Ty.named(owner.name)
                }
                return Ty.named("Self")
            } catch let e as CompileError {
                errors.append(e)
            }
        }
        // Prefer an arity diagnostic over a "no overload" message.
        for err in errors {
            if err.message.contains("missing argument") {
                throw err
            }
        }
        if !errors.isEmpty {
            throw errors[0]
        }
        for arg in args {
            let _ = try self.infer(arg.expr)
        }
        return UNKNOWN
    }

    func bind_payload(_ case_info: EnumCaseInfo, _ node: Expr?,
                      _ args: [CallArg]) throws {
        var expected: [Ty] = []
        for entry in case_info.assoc {
            expected.append(entry.ty)
        }
        if args.count < expected.count {
            var label = "value"
            if args.count < case_info.assoc.count {
                label = case_info.assoc[args.count].name
            }
            try self.error("missing argument '\(label)' for enum case " +
                           "'\(case_info.name)'", node)
        }
        var i = 0
        for arg in args {
            var ty = UNKNOWN
            if i < expected.count {
                ty = expected[i]
            }
            let got = try self.infer(arg.expr, ty)
            if ty.kind != "unknown" {
                try self.check_convert(arg.expr, got, ty)
            }
            i += 1
        }
    }

    func _bind_and_check(_ params: [Param], _ param_types: [Ty],
                         _ node: Expr?, _ args: [CallArg]) throws {
        var assigned: [Int: CallArg] = [:]
        var variadic_values: [CallArg] = []
        var variadic: Int? = nil
        var i = 0
        for p in params {
            if p.is_variadic {
                variadic = i
            }
            i += 1
        }
        var trailing_idx: Int? = variadic
        if trailing_idx == nil && !params.isEmpty {
            trailing_idx = params.count - 1
        }
        var free: [Int] = []
        i = 0
        for p in params {
            if !p.is_variadic {
                free.append(i)
            }
            i += 1
        }
        var variadic_filled = false
        var sure = true
        for arg in args {
            let label = arg.label
            if label != nil && label! == "__trailing__" {
                if trailing_idx != nil {
                    if variadic != nil && trailing_idx! == variadic! {
                        variadic_values.append(arg)
                        variadic_filled = true
                    }
                    assigned[trailing_idx!] = arg
                }
                continue
            }
            if label == nil {
                if variadic != nil && variadic_filled {
                    variadic_values.append(arg)
                } else if !free.isEmpty {
                    let idx = free[0]
                    free.remove(at: 0)
                    assigned[idx] = arg
                } else if variadic != nil {
                    variadic_values.append(arg)
                    variadic_filled = true
                } else {
                    sure = false
                }
                continue
            }
            var idx: Int? = nil
            i = 0
            for p in params {
                var ext = p.name
                if p.label != nil {
                    ext = p.label!
                }
                if ext == label! && assigned[i] == nil {
                    idx = i
                    break
                }
                i += 1
            }
            if idx == nil {
                sure = false
                continue
            }
            assigned[idx!] = arg
            if variadic != nil && idx! == variadic! {
                variadic_filled = true
            }
        }
        i = 0
        for p in params {
            if variadic != nil && i == variadic! {
                break
            }
            if assigned[i] == nil && p.`default` == nil && sure {
                try self.error("missing argument for parameter '\(p.name)'",
                               node)
            }
            i += 1
        }
        i = 0
        for _ in params {
            if variadic != nil && i == variadic! {
                var elem = UNKNOWN
                if i < param_types.count && param_types[i].kind == "array" {
                    elem = param_types[i].elem
                } else if i < param_types.count {
                    elem = param_types[i]
                }
                for a in variadic_values {
                    let got = try self.infer(a.expr, elem)
                    if elem.kind != "unknown" {
                        try self.check_convert(a.expr, got, elem)
                    }
                }
                i += 1
                continue
            }
            if assigned[i] == nil {
                i += 1
                continue
            }
            var ty = UNKNOWN
            if i < param_types.count {
                ty = param_types[i]
            }
            let arg = assigned[i]!
            let got = try self.infer(arg.expr, ty)
            if ty.kind != "unknown" {
                try self.check_convert(arg.expr, got, ty)
            }
            i += 1
        }
    }

    // `_variadic_args` is dead code: it is
    // kept for completeness.  The "not a `CallArg`" branch is unreachable
    // because the argument list is typed `[CallArg]` here.
    func _variadic_args(_ params: [Param], _ args: [CallArg],
                        _ variadic_param: Param?) -> [CallArg] {
        var out: [CallArg] = []
        var seen = false
        for arg in args {
            if arg.label == nil {
                if seen {
                    out.append(arg)
                } else {
                    seen = true
                }
            }
        }
        return out
    }

    // ------------------------------------------------------------ assignment
    func check_assign(_ node: AssignExpr) throws {
        let op = node.op
        if CK_ASSIGN_OPS.contains(op) && op != "=" &&
            !self.reg.find_operators("infix", op).isEmpty {
            try self.error("custom assignment operator '\(op)' is not supported " +
                           "by Swim", node)
        }
        let want = try self.assign_target(node.target, op)
        let got = try self.infer(node.value, want)
        if want != nil && want!.kind != "unknown" {
            try self.check_convert(node.value, got, want!)
        }
    }

    func assign_target(_ target: Expr?, _ op: String) throws -> Ty? {
        if target == nil {
            let _ = try self.infer(target)
            return nil
        }
        let t = target!
        if let ident = t as? Ident {
            let name = ident.name
            if name == "_" {
                return nil
            }
            if let binding = self.lookup(name) {
                if !binding.mutable {
                    if binding.kind == "field" {
                        try self.error("cannot assign to let property '\(name)'",
                                       ident)
                    }
                    try self.error("cannot assign to let constant '\(name)'",
                                   ident)
                }
                return binding.ty
            }
            if let info = self.ctx.type_info {
                let self_ty = Ty.named(info.name)
                if let fld = self.reg.field_info(self_ty, name) {
                    if fld.is_let && !self.ctx.is_init {
                        try self.error("cannot assign to let property '\(name)'",
                                       ident)
                    }
                    return self.reg.field_type(self_ty, name) ?? fld.ty
                }
                if let cp = self.reg.computed_prop(self_ty, name) {
                    return cp.ty
                }
                if let sv = info.static_vars[name] {
                    if let fi = sv as? FieldInfo {
                        if fi.is_let {
                            try self.error("cannot assign to static let " +
                                           "property '\(name)'", ident)
                        }
                    }
                    return sv.ty
                }
            }
            return nil
        }
        if let member = t as? MemberExpr {
            if member.optional {
                try self.error("cannot assign through an optional chain", member)
            }
            let base = member.base
            var type_base: String? = nil
            if let b = base {
                if let ident = b as? Ident {
                    if self.lookup(ident.name) == nil {
                        type_base = self.type_name_of(ident.name)
                    }
                } else if let generic = b as? GenericRefExpr {
                    type_base = generic.name
                }
            }
            if type_base != nil {
                if let info = self.reg.types[type_base!] {
                    let sv = info.static_vars[member.name]
                    if sv == nil {
                        try self.error("type '\(info.name)' has no static " +
                                       "member '\(member.name)'", member)
                    }
                    let sv_info = sv!
                    if let fi = sv_info as? FieldInfo {
                        if fi.is_let {
                            try self.error("cannot assign to static let " +
                                           "property '\(member.name)'", member)
                        }
                    }
                    if let cp = sv_info as? ComputedProp {
                        var has_set = false
                        for a in cp.accessors {
                            if a.kind == "set" {
                                has_set = true
                            }
                        }
                        if !has_set {
                            try self.error("cannot assign to read-only static " +
                                           "property '\(member.name)'", member)
                        }
                    }
                    return sv_info.ty
                }
                return nil
            }
            let bty = try self.infer(base)
            if let info = self.reg.type_info(bty) {
                if let fld = self.reg.field_info(bty, member.name) {
                    if fld.is_let && !self.ctx.is_init {
                        try self.error("cannot assign to let property " +
                                       "'\(member.name)'", member)
                    }
                    return self.reg.field_type(bty, member.name) ?? fld.ty
                }
                if let cp = self.reg.computed_prop(bty, member.name) {
                    var has_set = false
                    for a in cp.accessors {
                        if a.kind == "set" {
                            has_set = true
                        }
                    }
                    if !has_set {
                        try self.error("cannot assign to read-only property " +
                                       "'\(member.name)'", member)
                    }
                    return cp.ty
                }
                try self.error("cannot assign to '\(member.name)'", member)
            }
            return nil
        }
        if let sub = t as? SubscriptExpr {
            let base_ty = try self.infer(sub.base)
            let args = sub.args
            for arg in args {
                let _ = try self.infer(arg.expr)
            }
            let user = self.reg.find_subscripts(base_ty)
            if !user.isEmpty {
                if let si = self.pick_overload(user, args) {
                    if !si.has_setter() {
                        try self.error("cannot assign through a read-only " +
                                       "subscript", sub)
                    }
                    return si.ret
                }
            }
            if base_ty.kind == "array" {
                return base_ty.elem
            }
            if base_ty.kind == "dict" {
                return base_ty.value
            }
            if base_ty.kind == "string" {
                return CHAR
            }
            return nil
        }
        let _ = try self.infer(t)
        return nil
    }

    func pick_overload(_ items: [SubscriptInfo],
                       _ args: [CallArg]) -> SubscriptInfo? {
        for item in items {
            if item.params.count == args.count {
                return item
            }
        }
        if !items.isEmpty {
            return items[0]
        }
        return nil
    }

    // ------------------------------------------------------ type conversion
    func check_convert(_ node: Expr?, _ got: Ty?, _ want: Ty?) throws {
        if got == nil || want == nil {
            return
        }
        let g = got!
        let w = want!
        if g.kind == "unknown" || g.kind == "any" || g.kind == "generic" ||
            g.kind == "type" {
            return
        }
        if w.kind == "unknown" || w.kind == "any" || w.kind == "generic" ||
            w.kind == "type" || w.kind == "void" {
            return
        }
        if w.is_optional {
            if g.is_optional {
                try self.check_convert(node, g.inner, w.inner)
                return
            }
            if w.inner.kind != "unknown" {
                try self.check_convert(node, g, w.inner)
            }
            return
        }
        if g.is_optional {
            try self.error("optional value used where a non-optional " +
                           "'\(ty_to_str(w))' is expected; force-unwrap with " +
                           "'!' or unwrap with 'if let'/'guard let'", node)
        }
        if w.kind == "char" && g.kind == "string" {
            if let n = node {
                if n is StringLit &&
                    self._single_char_literal(n as? StringLit) {
                    return
                }
            }
            try self.error("a String cannot be used as a Character", node)
        }
        if g.kind == "string" && (w.is_numeric || w.kind == "bool") {
            try self.error("cannot implicitly convert 'String' to " +
                           "'\(ty_to_str(w))'; use an explicit conversion " +
                           "such as \(w.kind.capitalized())(...)", node)
        }
        if w.kind == "string" && (g.is_numeric || g.kind == "bool") {
            try self.error("cannot implicitly convert '" + ty_to_str(g) +
                           "' to 'String'; use String(...)", node)
        }
        if w.is_float && g.is_int {
            if let n = node {
                if n is IntLit {
                    return
                }
                if let unary = n as? UnaryExpr {
                    if unary.operand is IntLit {
                        return
                    }
                }
            }
            try self.error("cannot implicitly convert '\(ty_to_str(g))' to " +
                           "'\(ty_to_str(w))'; use " +
                           "'\(w.kind.capitalized())(...)'", node)
        }
        if w.kind == "named" && g.kind == "named" {
            if w.name == g.name {
                return
            }
            if PROTOCOL_NAMES.contains(w.name) ||
                PROTOCOL_NAMES.contains(g.name) {
                return
            }
            let want_info = self.reg.types[w.name]
            let got_info = self.reg.types[g.name]
            if want_info == nil || got_info == nil {
                return
            }
            if want_info!.kind == "protocol" || got_info!.kind == "protocol" {
                return
            }
            for anc in got_info!.ancestors() {
                if anc.name == w.name {
                    return
                }
            }
            try self.error("cannot implicitly convert '\(ty_to_str(g))' to " +
                           "'\(ty_to_str(w))'", node)
        }
    }

    // ----------------------------------------------------------------- misc
    func _single_char_literal(_ node: StringLit?) -> Bool {
        if node == nil {
            return false
        }
        let parts = node!.parts
        if parts.count != 1 {
            return false
        }
        let part = parts[0]
        if part.kind == "text" {
            return part.text.count == 1
        }
        return false
    }

    func tuple_elements(_ ty: Ty?) -> [Ty] {
        var out: [Ty] = []
        if ty != nil && ty!.kind == "tuple" {
            for arg in ty!.args {
                out.append(arg)
            }
            return out
        }
        if ty != nil && ty!.kind == "array" {
            out.append(ty!.elem)
            return out
        }
        return out
    }

    func iter_element(_ ty: Ty?) -> Ty {
        if ty == nil {
            return UNKNOWN
        }
        let t = ty!
        if t.kind == "array" || t.kind == "set" {
            return t.elem
        }
        if t.kind == "dict" {
            return Ty.tuple([t.key, t.value], ["key", "value"])
        }
        if t.kind == "string" {
            return CHAR
        }
        if t.kind == "range" {
            return t.elem
        }
        if t.kind == "optional" {
            return self.iter_element(t.inner)
        }
        return UNKNOWN
    }

    // Best-effort traversal of nodes the checker has no special case for.
    // `ck_children` supplies the node children in declaration order.
    func walk_unknown(_ node: Node?) throws {
        if node == nil {
            return
        }
        for child in ck_children(node!) {
            if child is Stmt {
                try self.check_stmt(child)
            } else if child is Expr {
                let _ = self.safe_infer(child as? Expr)
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

// Run all static checks for *module*; throws `CompileError` on the first
// diagnostic.  The flat namespace already has enough
// generic names, so the entry point is exported as `check_program`.
func check_program(_ module: Module, _ registry: Registry,
                   _ filename: String = "<input>") throws {
    let checker = Checker(module: module, registry: registry,
                          filename: filename)
    try checker.run()
}
