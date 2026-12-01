// types.sw -- Swim type representation and type registry.
//
// Two parts in one file:
//
//   * part 1 (top): the primitive-kind tables, the `Ty` value type and the pure
//     helpers (`ty_to_str`, optional helpers, substitution, comparison);
//   * part 2 (below): the model classes (`FieldInfo`, `SubscriptInfo`,
//     `FuncInfo`, `ComputedProp`, `EnumCaseInfo`, `TypeInfo`, `ExtensionInfo`),
//     `class Registry` and `build_registry`.
//
// Representation notes (see docs/bootstrap.md): `Ty` is a Swim `struct` (value
// semantics, synthesized `==`), recursive `args` work because arrays are
// reference-counted heap objects, and map entries that would be keyed by a
// `Ty` use the string produced by `ty_to_str` instead.
import Foundation
import ast

// ---------------------------------------------------------------------------
// Primitive mapping: Swift name -> internal kind
// ---------------------------------------------------------------------------
let PRIM_KINDS: [String: String] = [
    "Int": "int", "Int8": "int8", "Int16": "int16", "Int32": "int32",
    "Int64": "int64",
    "UInt": "uint", "UInt8": "uint8", "UInt16": "uint16",
    "UInt32": "uint32", "UInt64": "uint64",
    "Double": "float", "Float": "float32", "Float80": "float64",
    "Bool": "bool", "String": "string", "Character": "char", "Void": "void",
]

let NIM_PRIM: [String: String] = [
    "int": "int", "int8": "int8", "int16": "int16", "int32": "int32",
    "int64": "int64", "uint": "uint", "uint8": "uint8", "uint16": "uint16",
    "uint32": "uint32", "uint64": "uint64", "float": "float",
    "float32": "float32", "float64": "float64", "bool": "bool",
    "string": "string", "char": "char", "void": "void",
]

let INT_KINDS: [String] = [
    "int", "int8", "int16", "int32", "int64",
    "uint", "uint8", "uint16", "uint32", "uint64",
]
let FLOAT_KINDS: [String] = ["float", "float32", "float64"]

// Attributes that are either harmless or implemented by Swim.
let ALLOWED_ATTRIBUTES: [String] = [
    "main", "discardableResult", "inlinable", "inline", "usableFromInline",
    "nonobjc", "objc", "available", "escaping", "autoclosure", "testable",
    "frozen", "extern",
]

// The C ABI of an @extern function: the compiler emits a call with every
// parameter and result as the dynamically typed `SwimValue`.  Symbols therefore
// have to follow the runtime's value ABI (docs/internals.md, "Extern
// declarations"); the C shim of a binding is where the typed ABI is adapted.
let EXTERN_ABI_NOTE: String =
    "'@extern' functions use the runtime value ABI: every parameter and the " +
    "result cross the boundary as a SwimValue"

let UNSUPPORTED_PROPERTY_MODIFIERS: [String] = ["lazy"]

let BUILTIN_CONFORMANCES: [String] = [
    "Equatable", "Comparable", "Hashable", "CustomStringConvertible",
    "CaseIterable", "Error", "AnyObject",
]

let RESERVED_TYPE_NAMES: [String] = [
    "Option", "Table", "TableRef", "HashSet", "HashSetRef", "seq", "array",
    "string", "int", "float", "bool", "char", "Result", "SomeInteger",
    "SomeFloat", "RootObj", "CatchableError", "Defect", "SortOrder", "Slice",
    "OpenArray", "untyped", "typed",
]

// ---------------------------------------------------------------------------
// Ty
// ---------------------------------------------------------------------------
// Function types use two explicit fields (`params`, `ret`) instead of an
// `args` entry, so every field stays single-typed; the container kinds keep
// the flat `args`.
struct Ty: Equatable {
    var kind: String = "unknown"
    var name: String = ""
    var args: [Ty] = []
    var labels: [String] = []
    var func_params: [Ty] = []
    var func_ret: Ty? = nil

    // -- constructors ------------------------------------------------------
    static func prim(_ kind: String) -> Ty {
        return Ty(kind: kind)
    }
    static func named(_ name: String, _ args: [Ty] = []) -> Ty {
        var t = Ty(kind: "named")
        t.name = name
        t.args = args
        return t
    }
    static func generic(_ name: String) -> Ty {
        var t = Ty(kind: "generic")
        t.name = name
        return t
    }
    static func array(_ elem: Ty) -> Ty {
        return Ty(kind: "array", args: [elem])
    }
    static func dict(_ key: Ty, _ value: Ty) -> Ty {
        return Ty(kind: "dict", args: [key, value])
    }
    static func set(_ elem: Ty) -> Ty {
        return Ty(kind: "set", args: [elem])
    }
    static func optional(_ inner: Ty) -> Ty {
        return Ty(kind: "optional", args: [inner])
    }
    static func tuple(_ types: [Ty], _ labels: [String] = []) -> Ty {
        var t = Ty(kind: "tuple")
        t.args = types
        t.labels = labels
        return t
    }
    static func func_ty(_ params: [Ty], _ ret: Ty) -> Ty {
        var t = Ty(kind: "func")
        t.func_params = params
        t.func_ret = ret
        return t
    }
    static func range(_ elem: Ty) -> Ty {
        return Ty(kind: "range", args: [elem])
    }

    // -- accessors ---------------------------------------------------------
    var elem: Ty { return args[0] }
    var key: Ty { return args[0] }
    var value: Ty { return args[1] }
    var inner: Ty { return args[0] }
    var ret: Ty { return func_ret! }
    var params: [Ty] { return func_params }

    // -- predicates --------------------------------------------------------
    var is_optional: Bool { return kind == "optional" }
    var is_void: Bool { return kind == "void" }
    var is_int: Bool { return INT_KINDS.contains(kind) }
    var is_float: Bool { return FLOAT_KINDS.contains(kind) }
    var is_numeric: Bool { return is_int || is_float }
    var is_named: Bool { return kind == "named" }
}

let UNKNOWN = Ty(kind: "unknown")
let VOID = Ty.prim("void")
let INT = Ty.prim("int")
let FLOAT = Ty.prim("float")
let BOOL = Ty.prim("bool")
let STRING = Ty.prim("string")
let CHAR = Ty.prim("char")
let ANY = Ty(kind: "any")

// ---------------------------------------------------------------------------
// Rendering and helpers
// ---------------------------------------------------------------------------
func ty_to_str(_ ty: Ty) -> String {
    if let mapped = NIM_PRIM[ty.kind] { return mapped }
    if ty.kind == "array" { return "[" + ty_to_str(ty.elem) + "]" }
    if ty.kind == "dict" {
        return "[" + ty_to_str(ty.key) + ": " + ty_to_str(ty.value) + "]"
    }
    if ty.kind == "set" { return "Set<" + ty_to_str(ty.elem) + ">" }
    if ty.kind == "optional" { return ty_to_str(ty.inner) + "?" }
    if ty.kind == "tuple" {
        if !ty.labels.isEmpty {
            var parts: [String] = []
            for i in 0..<ty.args.count {
                let label = i < ty.labels.count ? ty.labels[i] : ""
                parts.append(label + ": " + ty_to_str(ty.args[i]))
            }
            return "(" + parts.joined(separator: ", ") + ")"
        }
        return "(" + ty.args.map { ty_to_str($0) }.joined(separator: ", ") + ")"
    }
    if ty.kind == "func" {
        return "(" + ty.params.map { ty_to_str($0) }.joined(separator: ", ") +
            ") -> " + ty_to_str(ty.ret)
    }
    if ty.kind == "named" {
        if ty.args.isEmpty { return ty.name }
        return ty.name + "<" +
            ty.args.map { ty_to_str($0) }.joined(separator: ", ") + ">"
    }
    if ty.kind == "generic" { return ty.name }
    if ty.kind == "range" { return "Range<" + ty_to_str(ty.elem) + ">" }
    return ty.kind
}

func unwrap_optional(_ ty: Ty) -> Ty {
    return ty.is_optional ? ty.inner : ty
}

func make_optional(_ ty: Ty) -> Ty {
    return ty.is_optional ? ty : Ty.optional(ty)
}

func substitute(_ ty: Ty, _ mapping: [String: Ty]) -> Ty {
    if ty.kind == "generic" {
        return mapping[ty.name] ?? ty
    }
    if ty.kind == "array" || ty.kind == "optional" || ty.kind == "set" ||
        ty.kind == "range" {
        return Ty(kind: ty.kind, args: [substitute(ty.elem, mapping)],
                  labels: ty.labels)
    }
    if ty.kind == "dict" {
        return Ty.dict(substitute(ty.key, mapping),
                       substitute(ty.value, mapping))
    }
    if ty.kind == "named" {
        if ty.args.isEmpty { return ty }
        var out = ty
        out.args = ty.args.map { substitute($0, mapping) }
        return out
    }
    if ty.kind == "tuple" {
        return Ty.tuple(ty.args.map { substitute($0, mapping) }, ty.labels)
    }
    if ty.kind == "func" {
        return Ty.func_ty(ty.params.map { substitute($0, mapping) },
                          substitute(ty.ret, mapping))
    }
    return ty
}

func types_equal(_ a: Ty?, _ b: Ty?) -> Bool {
    if a == nil || b == nil { return false }
    if a!.kind == "unknown" || b!.kind == "unknown" { return true }
    return a! == b!
}

// ---------------------------------------------------------------------------
// Part 2: the type registry (`FieldInfo` downwards)
// ---------------------------------------------------------------------------
//
// Implementation notes:
//
// * Errors are thrown as
//   `CompileError(message:filename:line:col:)`.  `CompileError.line`/
//   `.col` are `Int`, so "no node" is `-1` (see
//   `Registry.error`).  `error()` has no `hint` argument: no call site
//   needs one.
// * Sets are `[String]` with `.contains`; `dict.get(k)` is `d[k] ??
//   default`; `dict.setdefault(k, []).append(v)` is the dictionary-of-arrays
//   append idiom of docs/bootstrap.md section 4.5.
// * Swim dictionaries are value types
//   (docs/bootstrap.md section 4.5), so every place that mutates a
//   dictionary owned by its caller takes it `inout` here (`_fill_type`'s
//   `env`, `_collect_member_aliases`).  Fields that hold a dictionary
//   (`FuncInfo.generic_env`, ...) are copied on assignment -- nothing in the
//   registry mutates them afterwards.
// * `TypeInfo.static_vars` holds either a `FieldInfo` (static stored property)
//   or a `ComputedProp` (static computed property).  Both derive
//   from the base class `StaticVarInfo` (they both have `ty`);
//   consumers downcast with `as?`.
// * `EnumCaseInfo.raw_value` holds an int, a string or an `Expr`;
//   `EnumRawValue` tags the three cases with `kind`.  `EnumCaseInfo.assoc`
//   holds `(field_name, Ty)` pairs -> `EnumCaseAssoc`.
// * `TypeInfo.superclass_name` is a
//   declared field here.
// * `_validate_weak_property`'s `(weak_kind, ty)` result becomes the small
//   class `WeakPropertyCheck` (optional tuple elements do not survive a copy
//   into a local in this compiler).
// * `TypeInfo.all_conformances()` returns a
//   `[String]` de-duplicated in first-seen order (own conformances, then the
//   superclass chain) so that it is deterministic.
// * `Registry.operators` is
//   `[String: [FuncInfo]]` keyed by the canonical `fixity + " " + symbol`
//   (docs/bootstrap.md section 3.1).
// * The `ty_decl_*` helpers below replace dynamic attribute lookup
//   (`members`, `generic_params`, `conformances`) on a declaration,
//   because the Swim AST has no dynamic attributes.
// * `fi.throws` and `FieldInfo.default` / `TypeInfo.deinit` are Swim keywords,
//   so those field names are declared with backticks; use `` x.`throws` `` at
//   use sites.

// ---------------------------------------------------------------------------
// Helpers for the patterns used below
// ---------------------------------------------------------------------------

// The last dot-separated component of `name`.
func ty_last_component(_ name: String) -> String {
    let parts = name.components(separatedBy: ".")
    if parts.isEmpty { return name }
    return parts[parts.count - 1]
}

// The fixity, defaulting to "infix" when absent or empty.
func ty_fixity_or_infix(_ fixity: String?) -> String {
    if fixity == nil { return "infix" }
    if fixity!.isEmpty { return "infix" }
    return fixity!
}

// The first unsupported property modifier in `mods` (sorted), or nil when
// there is none.
func ty_first_unsupported_modifier(_ mods: [String]) -> String? {
    var bad: [String] = []
    for name in UNSUPPORTED_PROPERTY_MODIFIERS {
        if mods.contains(name) { bad.append(name) }
    }
    if bad.isEmpty { return nil }
    bad.sort()
    return bad[0]
}

// Parse an integer with `_` separators removed, returning nil when the text
// is not a valid literal.
// Base 0 recognises `0x`/`0o`/`0b` prefixes; decimal digits must not start
// with a zero.
func ty_parse_int_base0(_ text: String) -> Int? {
    let s = text.replacingOccurrences(of: "_", with: "")
    if s.isEmpty { return nil }
    var i = 0
    var negative = false
    let first = s[0]
    if first == "+" || first == "-" {
        negative = first == "-"
        i = 1
    }
    let prefix_len = s.count - i
    var base = 10
    if prefix_len >= 2 {
        let c0 = s[i]
        let c1 = s[i + 1]
        if c0 == "0" && (c1 == "x" || c1 == "X") {
            base = 16
            i += 2
        } else if c0 == "0" && (c1 == "o" || c1 == "O") {
            base = 8
            i += 2
        } else if c0 == "0" && (c1 == "b" || c1 == "B") {
            base = 2
            i += 2
        }
    }
    if i >= s.count { return nil }
    var value = 0
    var first_digit = true
    while i < s.count {
        let b = Int(s[i])
        var digit = -1
        if b >= 48 && b <= 57 {
            digit = b - 48
        } else if b >= 97 && b <= 102 {
            digit = b - 87
        } else if b >= 65 && b <= 70 {
            digit = b - 55
        }
        if digit < 0 || digit >= base { return nil }
        if base == 10 && first_digit && digit == 0 && s.count - i > 1 {
            return nil
        }
        value = value * base + digit
        first_digit = false
        i += 1
    }
    return negative ? -value : value
}

// The `members` of a declaration: all type-declaration kinds
// (and extensions) keep their members in a `members` field.
//
// Each helper force-unwraps its optional argument before casting.  `x as? T`
// applied to an *optional* expression is not reliable in this compiler: it
// "succeeds" for the payload's own class but binds an object whose fields are
// nil, so the payload is unwrapped into a local first.
func ty_decl_members(_ decl: Decl?) -> [Decl] {
    if decl == nil { return [] }
    let node = decl!
    if let d = node as? StructDecl { return d.members }
    if let d = node as? ClassDecl { return d.members }
    if let d = node as? EnumDecl { return d.members }
    if let d = node as? ProtocolDecl { return d.members }
    if let d = node as? ExtensionDecl { return d.members }
    return []
}

// The `generic_params` of a declaration.  `ProtocolDecl` has
// no generic parameters in the AST, so the result is empty there.
func ty_decl_generic_params(_ decl: Decl?) -> [AstGenericParam] {
    if decl == nil { return [] }
    let node = decl!
    if let d = node as? StructDecl { return d.generic_params }
    if let d = node as? ClassDecl { return d.generic_params }
    if let d = node as? EnumDecl { return d.generic_params }
    if let d = node as? TypeAliasDecl { return d.generic_params }
    return []
}

// The `conformances` of a declaration.
func ty_decl_conformances(_ decl: Decl?) -> [String] {
    if decl == nil { return [] }
    let node = decl!
    if let d = node as? StructDecl { return d.conformances }
    if let d = node as? ClassDecl { return d.conformances }
    if let d = node as? EnumDecl { return d.conformances }
    if let d = node as? ExtensionDecl { return d.conformances }
    return []
}

// ---------------------------------------------------------------------------
// Model classes
// ---------------------------------------------------------------------------

// Base class for the two kinds of value stored in
// `TypeInfo.static_vars`: a `FieldInfo` (static stored property) or a
// `ComputedProp` (static computed property).  Both carry `ty`, which is what
// most consumers need; `as?` reaches the rest.
class StaticVarInfo {
    var ty: Ty = UNKNOWN
}

// A field's registry entry.  `ty` is inherited from `StaticVarInfo`.
class FieldInfo: StaticVarInfo {
    var name: String = ""
    var is_let: Bool = false
    var `default`: Expr? = nil
    var owner: TypeInfo? = nil
    var order: Int = 0
    var is_static: Bool = false
    var line: Int = 0
    // Property observers (willSet/didSet).  When non-empty the stored value
    // lives in a mangled backing field and access goes through generated
    // getter/setter procs.
    var observers: [AccessorDecl] = []
    // Weak / unowned stored reference semantics (only valid for class types).
    var weak: Bool = false
    var unowned: Bool = false

    var is_observed: Bool { return !self.observers.isEmpty }
}

// A subscript's registry entry.
class SubscriptInfo {
    var params: [Param] = []  // list[A.Param]
    var param_types: [Ty] = []
    var ret: Ty = UNKNOWN
    var accessors: [AccessorDecl] = []
    var owner: TypeInfo? = nil
    var is_static: Bool = false
    var decl: SubscriptDecl? = nil
    var nim_get: String = ""  // generated proc names for static subscripts
    var nim_set: String = ""

    func has_setter() -> Bool {
        for accessor in self.accessors {
            if accessor.kind == "set" { return true }
        }
        return false
    }
}

// A function's registry entry.
class FuncInfo {
    var name: String = ""
    var params: [Param] = []  // list[A.Param]
    var param_types: [Ty] = []
    var ret: Ty = VOID
    var generics: [AstGenericParam] = []  // list[(name, constraints)]
    var body: [Stmt] = []
    var owner: TypeInfo? = nil  // TypeInfo or nil for free functions
    var is_method: Bool = false
    var is_static: Bool = false
    var is_mutating: Bool = false
    var is_init: Bool = false
    var failable: Bool = false
    var failable_mode: String? = nil
    var is_operator: Bool = false
    var operator_fixity: String? = nil
    var `throws`: Bool = false
    var decl: Decl? = nil
    var generic_env: [String: Ty] = [:]
    var line: Int = 0
    var extern_symbol: String = ""  // C symbol of an @extern declaration, else ""
}

// A computed property's registry entry.  `ty` is inherited from
// `StaticVarInfo`.
class ComputedProp: StaticVarInfo {
    var name: String = ""
    var accessors: [AccessorDecl] = []
    var owner: TypeInfo? = nil
    var is_static: Bool = false
    var decl: VarDecl? = nil
}

// The `(weak_kind, ty)` result of `_validate_weak_property`.  A
// class carries the two results here: copying an optional *tuple element* into
// a local is not reliable in this compiler (a class reference is).
class WeakPropertyCheck {
    var weak_kind: String? = nil
    var ty: Ty = UNKNOWN
}

// A `(field_name, Ty)` pair in `EnumCaseInfo.assoc`.
class EnumCaseAssoc {
    var name: String = ""
    var ty: Ty = UNKNOWN
}

// The value of `EnumCaseInfo.raw_value`: an int, a string or an `Expr`; this
// holder tags the three concrete cases with `kind` ("int", "string" or
// "expr").  A nil `raw_value` means no raw value.
class EnumRawValue {
    var kind: String = "int"
    var int_value: Int = 0
    var string_value: String = ""
    var expr: Expr? = nil

    static func from_int(_ value: Int) -> EnumRawValue {
        let out = EnumRawValue()
        out.kind = "int"
        out.int_value = value
        return out
    }

    static func from_string(_ value: String) -> EnumRawValue {
        let out = EnumRawValue()
        out.kind = "string"
        out.string_value = value
        return out
    }

    static func from_expr(_ value: Expr) -> EnumRawValue {
        let out = EnumRawValue()
        out.kind = "expr"
        out.expr = value
        return out
    }
}

// An enum case's registry entry.
class EnumCaseInfo {
    var name: String = ""
    var assoc: [EnumCaseAssoc] = []
    var raw_value: EnumRawValue? = nil
    var ordinal: Int = 0
    var has_assoc: Bool = false
    var decl: EnumCase? = nil
    var owner: TypeInfo? = nil
}

// A registered type.  A `TypeInfo` is deliberately not a `Node`; deriving
// from `AstOwner` lets declaration `owner` back-references hold one (see
// ast.sw).
class TypeInfo: AstOwner {
    var kind: String = "struct"  // 'struct' | 'class' | 'enum' | 'protocol'
    var name: String = ""
    var nim_name: String = ""
    var generic_params: [AstGenericParam] = []
    var fields: [FieldInfo] = []
    var methods: [String: [FuncInfo]] = [:]
    var inits: [FuncInfo] = []
    var computed: [String: ComputedProp] = [:]
    var subscripts: [SubscriptInfo] = []
    var static_funcs: [String: [FuncInfo]] = [:]
    var static_vars: [String: StaticVarInfo] = [:]
    var conformances: [String] = []
    var superclass: TypeInfo? = nil
    var raw_type: Ty? = nil
    var enum_cases: [EnumCaseInfo] = []
    var is_error: Bool = false
    var decl: Decl? = nil
    var is_builtin: Bool = false
    var parent: TypeInfo? = nil  // enclosing type for nested declarations
    var nested: [String: TypeInfo] = [:]  // leaf name -> TypeInfo
    var `deinit`: DeinitDecl? = nil  // A.DeinitDecl for classes that declare one
    // The superclass name as written, resolved to a `TypeInfo` by
    // `_resolve_inheritance`.
    var superclass_name: String? = nil

    // -- helpers -----------------------------------------------------------
    var is_generic: Bool { return !self.generic_params.isEmpty }

    func generic_env() -> [String: Ty] {
        var out: [String: Ty] = [:]
        for param in self.generic_params {
            out[param.name] = Ty.generic(param.name)
        }
        return out
    }

    func field(_ name: String) -> FieldInfo? {
        for f in self.fields {
            if f.name == name { return f }
        }
        return nil
    }

    func method(_ name: String) -> [FuncInfo] {
        return self.methods[name] ?? []
    }

    func enum_case(_ name: String) -> EnumCaseInfo? {
        for c in self.enum_cases {
            if c.name == name { return c }
        }
        return nil
    }

    // Duplicates are dropped in first-seen order (own
    // conformances, then the superclass chain) so the result is deterministic.
    func all_conformances() -> [String] {
        var out: [String] = []
        for name in self.conformances {
            if !out.contains(name) { out.append(name) }
        }
        if let sup = self.superclass {
            for name in sup.all_conformances() {
                if !out.contains(name) { out.append(name) }
            }
        }
        return out
    }

    func ancestors() -> [TypeInfo] {
        var out: [TypeInfo] = []
        var cur: TypeInfo? = self
        while let t = cur {
            out.append(t)
            cur = t.superclass
        }
        return out
    }
}

// A registered extension.
class ExtensionInfo {
    var target_name: String = ""
    var methods: [String: [FuncInfo]] = [:]
    var static_funcs: [String: [FuncInfo]] = [:]
    var computed: [String: ComputedProp] = [:]
    var inits: [FuncInfo] = []
    var subscripts: [SubscriptInfo] = []
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

// Collects declarations from a module and resolves type references.
class Registry {
    var module: Module = Module()
    var filename: String = "<input>"
    var types: [String: TypeInfo] = [:]
    var aliases: [String: TypeAliasDecl] = [:]
    var global_funcs: [String: [FuncInfo]] = [:]
    // The map is keyed by the canonical Swim
    // key `fixity + " " + symbol` (docs/bootstrap.md section 3.1).
    var operators: [String: [FuncInfo]] = [:]
    var global_vars: [String: VarDecl] = [:]
    var extensions: [String: ExtensionInfo] = [:]
    var protocols: [String: TypeInfo] = [:]
    var main_type: String? = nil
    var _extern_symbols: [String: String] = [:]
    var _extern_names: [String] = []

    init(module: Module, filename: String = "<input>") throws {
        self.module = module
        self.filename = filename
        try self._build()
    }

    // --------------------------------------------------------- diagnostics
    // `error(msg, node)`.  `CompileError` carries
    // `Int` coordinates, so a nil node reports `-1`/`-1`.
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

    func validate_attributes(_ node: Decl) throws {
        for attr in node.attributes {
            // Attribute arguments are kept in the string (``extern("sym")``),
            // so the base name stops at both ``(`` and ``.``.
            var base = attr
            let paren_parts = attr.components(separatedBy: "(")
            if !paren_parts.isEmpty { base = paren_parts[0] }
            let parts = base.components(separatedBy: ".")
            if !parts.isEmpty { base = parts[0] }
            if !ALLOWED_ATTRIBUTES.contains(base) {
                try self.error(
                    "attribute '@\(attr)' is not supported by Swim " +
                    "(property wrappers and custom attributes have no " +
                    "semantics)", node)
            }
        }
    }

    // ``@extern`` is only meaningful on a top-level, bodyless function.
    //
    // Everything the C call cannot express (generics, `inout`, variadic
    // parameters, defaults) is rejected here rather than failing in codegen.
    func _validate_extern_decls(_ decls: [Decl], _ top_level: Bool) throws {
        for decl in decls {
            var members: [Decl]? = nil
            if let struct_decl = decl as? StructDecl {
                members = struct_decl.members
            } else if let class_decl = decl as? ClassDecl {
                members = class_decl.members
            } else if let enum_decl = decl as? EnumDecl {
                members = enum_decl.members
            } else if let protocol_decl = decl as? ProtocolDecl {
                members = protocol_decl.members
            } else if let extension_decl = decl as? ExtensionDecl {
                members = extension_decl.members
            }
            if let member_decls = members {
                try self._validate_extern_decls(member_decls, false)
            }
            if !(decl is FuncDecl) {
                continue
            }
            let func_decl = decl as! FuncDecl
            let maybe_symbol = extern_symbol(func_decl.attributes)
            if maybe_symbol == nil {
                continue
            }
            let symbol = maybe_symbol!
            if !top_level {
                try self.error(
                    "'@extern' is only allowed on a top-level function; a " +
                    "declared type's members are defined by the type", decl)
            }
            if !func_decl.body.isEmpty {
                try self.error("an '@extern' declaration has no body", decl)
            }
            if !func_decl.generic_params.isEmpty {
                try self.error("'@extern' functions cannot be generic", decl)
            }
            if let prev = self._extern_symbols[symbol] {
                try self.error("the C symbol '" + symbol + "' is already " +
                               "bound by '" + prev + "'", decl)
            }
            self._extern_symbols[symbol] = func_decl.name
            if self._extern_names.contains(func_decl.name) {
                try self.error("'@extern' function '" + func_decl.name +
                               "' is declared more than once; extern names " +
                               "cannot be overloaded", decl)
            }
            self._extern_names.append(func_decl.name)
            for param in func_decl.params {
                if param.`default` != nil {
                    try self.error("'@extern' parameters cannot have default " +
                                   "values", decl)
                }
                if param.is_variadic {
                    try self.error("'@extern' functions cannot be variadic",
                                   decl)
                }
                var inout_param = param.is_inout
                if let ty = param.ty {
                    if ty is InoutType {
                        inout_param = true
                    }
                }
                if inout_param {
                    try self.error("'@extern' parameters cannot be 'inout': " +
                                   "the value crosses the C boundary by " +
                                   "value (" + EXTERN_ABI_NOTE + ")", decl)
                }
            }
        }
    }

    func _validate_conformance(_ name: String, _ node: Node?) throws {
        if let info = self.types[name] {
            if info.kind != "protocol" {
                try self.error("'\(name)' is a \(info.kind), not a protocol",
                               node)
            }
            return
        }
        if BUILTIN_CONFORMANCES.contains(name) {
            return
        }
        try self.error(
            "unknown protocol '\(name)'; Swim supports user-declared protocols " +
            "and Equatable, Comparable, Hashable, " +
            "CustomStringConvertible, CaseIterable, Error",
            node)
    }

    // ---------------------------------------------------------------- build
    func _build() throws {
        // Pass 0: reject attributes that would be silently ignored
        for decl in self.module.decls {
            try self.validate_attributes(decl)
        }
        try self._validate_extern_decls(self.module.decls, true)
        // Pass 1: create TypeInfos (recursively for nested types) and aliases
        try self._register_type_decls(self.module.decls, nil)
        // Pass 2: fill in members
        for info in self._type_values() {
            if info.kind == "struct" || info.kind == "class" ||
                info.kind == "enum" || info.kind == "protocol" {
                if let decl = info.decl {
                    try self._fill_type(info, decl)
                }
            }
        }
        for decl in self.module.decls {
            if let ext = decl as? ExtensionDecl {
                try self._add_extension(ext)
            } else if let func_decl = decl as? FuncDecl {
                let fi = try self._func_info(func_decl, nil, nil)
                var funcs = self.global_funcs[fi.name] ?? []
                funcs.append(fi)
                self.global_funcs[fi.name] = funcs
                if fi.is_operator {
                    let key = ty_fixity_or_infix(fi.operator_fixity) + " " +
                        fi.name
                    var ops = self.operators[key] ?? []
                    ops.append(fi)
                    self.operators[key] = ops
                }
            } else if let var_decl = decl as? VarDecl {
                if var_decl.modifiers.contains("weak") ||
                    var_decl.modifiers.contains("unowned") {
                    try self.error("'weak'/'unowned' are only supported on " +
                                   "stored properties of classes", var_decl)
                }
                self.global_vars[var_decl.name] = var_decl
            }
        }
        // Pass 3: resolve superclass / conformances / extensions superclass
        for info in self._type_values() {
            try self._resolve_inheritance(info)
        }
        // detect @main (top level only)
        for decl in self.module.decls {
            if let struct_decl = decl as? StructDecl {
                if struct_decl.attributes.contains("main") {
                    self.main_type = struct_decl.name
                }
            }
        }
    }

    // The `TypeInfo` values in insertion order.
    func _type_values() -> [TypeInfo] {
        var out: [TypeInfo] = []
        for (_, info) in self.types {
            out.append(info)
        }
        return out
    }

    func _register_type_decls(_ decls: [Decl], _ parent: TypeInfo?) throws {
        for decl in decls {
            var kind = ""
            var leaf = ""
            var members: [Decl] = []
            if let d = decl as? StructDecl {
                kind = "struct"
                leaf = d.name
                members = d.members
            } else if let d = decl as? ClassDecl {
                kind = "class"
                leaf = d.name
                members = d.members
            } else if let d = decl as? EnumDecl {
                kind = "enum"
                leaf = d.name
                members = d.members
            } else if let d = decl as? ProtocolDecl {
                kind = "protocol"
                leaf = d.name
                members = d.members
            }
            if !kind.isEmpty {
                var name = leaf
                if let p = parent {
                    name = p.name + "." + leaf
                }
                let info = self._add_type(name, kind, decl, parent)
                if kind == "protocol" {
                    self.protocols[name] = info
                }
                try self._register_type_decls(members, info)
            } else if let alias = decl as? TypeAliasDecl {
                if parent == nil {
                    self.aliases[alias.name] = alias
                }
            }
        }
    }

    func _add_type(_ name: String, _ kind: String, _ decl: Decl,
                   _ parent: TypeInfo?) -> TypeInfo {
        let leaf = ty_last_component(name)
        var nim_name = leaf
        if let p = parent {
            nim_name = p.nim_name + "_" + leaf
        } else if RESERVED_TYPE_NAMES.contains(leaf) {
            nim_name = "Swim" + leaf
        }
        let info = TypeInfo()
        info.kind = kind
        info.name = name
        info.nim_name = nim_name
        info.generic_params = ty_decl_generic_params(decl)
        info.decl = decl
        info.parent = parent
        self.types[name] = info
        if let p = parent {
            p.nested[leaf] = info
        }
        return info
    }

    func _fill_type(_ info: TypeInfo, _ decl: Decl) throws {
        var env = info.generic_env()
        let nested_env = try self._nested_type_env(info, env)
        for (name, ty) in nested_env {
            env[name] = ty
        }
        let members = ty_decl_members(decl)
        try self._collect_member_aliases(members, &env)
        if let enum_decl = decl as? EnumDecl {
            try self._fill_enum(info, enum_decl, env)
        }
        if let class_decl = decl as? ClassDecl {
            if let superclass = class_decl.superclass {
                // Heuristic: if the name is a protocol, treat as conformance
                if self.protocols[superclass] != nil {
                    info.conformances.append(superclass)
                } else {
                    info.superclass_name = superclass
                }
            }
            for name in class_decl.conformances {
                info.conformances.append(name)
            }
        } else {
            for name in ty_decl_conformances(decl) {
                info.conformances.append(name)
            }
        }
        var relative: [String] = []
        for name in info.conformances {
            relative.append(self._relative_type_name(name, info))
        }
        info.conformances = relative
        for conformance in info.conformances {
            try self._validate_conformance(conformance, decl)
        }
        if info.kind == "protocol" {
            if let protocol_decl = decl as? ProtocolDecl {
                for inherited in protocol_decl.inherits {
                    try self._validate_conformance(inherited, decl)
                }
            }
        }
        for member in members {
            try self._add_member(info, member, env)
        }
    }

    func _add_member(_ info: TypeInfo, _ member: Decl,
                     _ env: [String: Ty]) throws {
        try self.validate_attributes(member)
        let mods = member.modifiers
        if let deinit_decl = member as? DeinitDecl {
            if info.kind != "class" {
                try self.error("deinit is only allowed in classes " +
                               "(ARC releases value types automatically)",
                               deinit_decl)
            }
            if info.`deinit` != nil {
                try self.error("a class may declare at most one deinit",
                               deinit_decl)
            }
            info.`deinit` = deinit_decl
            return
        }
        if let var_decl = member as? VarDecl {
            if let bad = ty_first_unsupported_modifier(mods) {
                try self.error("'\(bad)' properties are not supported " +
                               "by Swim yet", var_decl)
            }
        } else if let sub_decl = member as? SubscriptDecl {
            if let bad = ty_first_unsupported_modifier(mods) {
                try self.error("'\(bad)' properties are not supported " +
                               "by Swim yet", sub_decl)
            }
        }
        var is_static = mods.contains("static") || mods.contains("class")
        if let var_decl = member as? VarDecl {
            let weak_result = try self._validate_weak_property(
                var_decl, info, env, mods, is_static)
            // `optional == "literal"` is not reliable in this compiler, so
            // the optional is unwrapped into a plain local first.
            var weak_kind = ""
            if let declared_weak = weak_result.weak_kind {
                weak_kind = declared_weak
            }
            var observers: [AccessorDecl] = []
            var accessors: [AccessorDecl] = []
            for accessor in var_decl.accessors {
                if accessor.kind == "willSet" || accessor.kind == "didSet" {
                    observers.append(accessor)
                }
                if accessor.kind == "get" || accessor.kind == "set" {
                    accessors.append(accessor)
                }
            }
            if !observers.isEmpty {
                if var_decl.is_let {
                    try self.error("a 'let' constant cannot have property " +
                                   "observers (willSet/didSet)", var_decl)
                }
                if !accessors.isEmpty {
                    try self.error("a property cannot have both get/set " +
                                   "accessors and willSet/didSet observers",
                                   var_decl)
                }
                if is_static {
                    try self.error("property observers on static properties are " +
                                   "not supported by Swim yet", var_decl)
                }
                var ty = UNKNOWN
                if let ty_node = var_decl.ty {
                    ty = try self.resolve_type(ty_node, env)
                }
                let fi = FieldInfo()
                fi.name = var_decl.name
                fi.ty = ty
                fi.is_let = var_decl.is_let
                fi.`default` = var_decl.`init`
                fi.owner = info
                fi.order = info.fields.count
                fi.is_static = false
                fi.line = var_decl.line
                fi.observers = observers
                info.fields.append(fi)
            } else if !var_decl.accessors.isEmpty {
                let cp = ComputedProp()
                cp.name = var_decl.name
                cp.ty = UNKNOWN
                cp.owner = info
                cp.accessors = var_decl.accessors
                cp.is_static = is_static
                cp.decl = var_decl
                if let ty_node = var_decl.ty {
                    cp.ty = try self.resolve_type(ty_node, env)
                }
                if is_static {
                    info.static_vars[var_decl.name] = cp
                } else {
                    info.computed[var_decl.name] = cp
                }
            } else {
                var ty = UNKNOWN
                if let ty_node = var_decl.ty {
                    ty = try self.resolve_type(ty_node, env)
                }
                let fi = FieldInfo()
                fi.name = var_decl.name
                fi.ty = ty
                fi.is_let = var_decl.is_let
                fi.`default` = var_decl.`init`
                fi.owner = info
                fi.order = info.fields.count
                fi.is_static = is_static
                fi.line = var_decl.line
                if weak_kind == "weak" { fi.weak = true }
                if weak_kind == "unowned" { fi.unowned = true }
                if is_static {
                    info.static_vars[var_decl.name] = fi
                } else {
                    info.fields.append(fi)
                }
            }
        } else if let sub_decl = member as? SubscriptDecl {
            if sub_decl.accessors.isEmpty {
                try self.error("expected subscript accessors", sub_decl)
            }
            let si = SubscriptInfo()
            si.params = sub_decl.params
            si.param_types = try self._param_types(sub_decl.params, env)
            si.ret = try self.resolve_type(sub_decl.ret, env)
            si.accessors = sub_decl.accessors
            si.owner = info
            si.is_static = is_static
            si.decl = sub_decl
            info.subscripts.append(si)
        } else if let func_decl = member as? FuncDecl {
            let fi = try self._func_info(func_decl, info, env)
            if fi.is_operator {
                is_static = true
                let key = ty_fixity_or_infix(fi.operator_fixity) + " " + fi.name
                var ops = self.operators[key] ?? []
                ops.append(fi)
                self.operators[key] = ops
            }
            fi.is_static = is_static
            fi.is_mutating = mods.contains("mutating")
            if info.kind == "protocol" {
                fi.is_method = false
            } else {
                fi.is_method = !is_static
            }
            if is_static {
                var funcs = info.static_funcs[fi.name] ?? []
                funcs.append(fi)
                info.static_funcs[fi.name] = funcs
            } else {
                var funcs = info.methods[fi.name] ?? []
                funcs.append(fi)
                info.methods[fi.name] = funcs
            }
        } else if let init_decl = member as? InitDecl {
            let fi = FuncInfo()
            fi.name = "init"
            fi.params = init_decl.params
            fi.param_types = try self._param_types(init_decl.params, env)
            var ret_args: [Ty] = []
            if info.is_generic {
                for (_, ty) in env {
                    ret_args.append(ty)
                }
            }
            fi.ret = Ty.named(info.name, ret_args)
            fi.body = init_decl.body
            fi.owner = info
            fi.is_init = true
            fi.failable = init_decl.failable
            fi.failable_mode = init_decl.failable_mode
            fi.decl = init_decl
            fi.generic_env = env
            fi.line = init_decl.line
            info.inits.append(fi)
        } else if member is EnumCase {
            // Enum cases live in `EnumDecl.cases`, not in `members`, so this
            // branch is a no-op.
        } else if let alias = member as? TypeAliasDecl {
            // `info` is never nil here (the "no info" branch is unreachable
            // for a type member).
            self.aliases[info.name + "." + alias.name] = alias
        }
    }

    func _weak_modifier(_ mods: [String]) -> String? {
        if mods.contains("weak") { return "weak" }
        if mods.contains("unowned") { return "unowned" }
        return nil
    }

    func _validate_weak_property(_ member: VarDecl, _ info: TypeInfo,
                                 _ env: [String: Ty], _ mods: [String],
                                 _ is_static: Bool) throws -> WeakPropertyCheck {
        let out = WeakPropertyCheck()
        let weak_kind = self._weak_modifier(mods)
        if weak_kind == nil {
            out.ty = UNKNOWN
            return out
        }
        let kind = weak_kind!
        if is_static {
            try self.error("'\(kind)' cannot be applied to a static " +
                           "property", member)
        }
        if member.is_let {
            try self.error("a '\(kind)' property must be a 'var'", member)
        }
        if !member.accessors.isEmpty {
            try self.error("'\(kind)' requires a stored property " +
                           "(get/set accessors and property observers are not " +
                           "supported on weak/unowned properties yet)", member)
        }
        var ty = UNKNOWN
        if let ty_node = member.ty {
            ty = try self.resolve_type(ty_node, env)
        }
        let base = ty.is_optional ? ty.inner : ty
        let target = self.type_info(base)
        if target == nil || target!.kind != "class" {
            try self.error("'\(kind)' properties must have a class type",
                           member)
        }
        if kind == "weak" && !ty.is_optional {
            try self.error("a 'weak' property must be optional", member)
        }
        out.weak_kind = weak_kind
        out.ty = ty
        return out
    }

    func _fill_enum(_ info: TypeInfo, _ decl: EnumDecl,
                    _ env: [String: Ty]) throws {
        if let raw_type_node = decl.raw_type {
            info.raw_type = try self.resolve_type(raw_type_node, env)
        }
        for name in decl.conformances {
            info.conformances.append(name)
        }
        var relative: [String] = []
        for name in info.conformances {
            relative.append(self._relative_type_name(name, info))
        }
        info.conformances = relative
        info.is_error = info.conformances.contains("Error")
        var ordinal = 0
        for enum_case in decl.cases {
            var assoc: [EnumCaseAssoc] = []
            var index = 0
            for param in enum_case.assoc_params {
                // Swift enum case parameters: ``case foo(Int)`` has no label,
                // ``case foo(x: Int)`` uses x.  (The default name computed
                // here is overwritten when a label is present.)
                var fname = "arg" + String(index)
                if let label = param.label {
                    if !label.isEmpty { fname = label }
                }
                let assoc_ty = try self.resolve_type(param.ty, env)
                let entry = EnumCaseAssoc()
                entry.name = fname
                entry.ty = assoc_ty
                assoc.append(entry)
                index += 1
            }
            let raw = enum_case.raw_value
            if info.raw_type != nil && raw == nil {
                var raw_value: EnumRawValue? = nil
                let raw_type = info.raw_type!
                if raw_type.is_int {
                    raw_value = EnumRawValue.from_int(ordinal)
                } else if raw_type.kind == "string" {
                    raw_value = EnumRawValue.from_string(enum_case.name)
                }
                let ci = EnumCaseInfo()
                ci.name = enum_case.name
                ci.assoc = assoc
                ci.raw_value = raw_value
                ci.ordinal = ordinal
                ci.has_assoc = !assoc.isEmpty
                ci.decl = enum_case
                ci.owner = info
                info.enum_cases.append(ci)
                ordinal += 1
            } else {
                var raw_value: EnumRawValue? = nil
                if let expr = raw {
                    raw_value = EnumRawValue.from_expr(expr)
                }
                let ci = EnumCaseInfo()
                ci.name = enum_case.name
                ci.assoc = assoc
                ci.raw_value = raw_value
                ci.ordinal = ordinal
                ci.has_assoc = !assoc.isEmpty
                ci.decl = enum_case
                ci.owner = info
                info.enum_cases.append(ci)
                if let expr = raw {
                    if let int_lit = expr as? IntLit {
                        var parsed: Int? = nil
                        parsed = ty_parse_int_base0(int_lit.text)
                        if parsed == nil {
                            ordinal += 1
                        } else {
                            ordinal = parsed! + 1
                        }
                    }
                } else {
                    ordinal += 1
                }
            }
        }
    }

    // Make nested ``typealias`` declarations usable inside the type.
    func _collect_member_aliases(_ members: [Decl],
                                 _ env: inout [String: Ty]) throws {
        for member in members {
            if let alias = member as? TypeAliasDecl {
                let ty = try self.resolve_type(alias.ty, env)
                env[alias.name] = ty
            }
        }
    }

    // Resolve a nested type/protocol name relative to its enclosing type.
    func _relative_type_name(_ name: String, _ info: TypeInfo) -> String {
        if self.types[name] != nil || self.protocols[name] != nil {
            return name
        }
        var cur = info.parent
        while let ancestor = cur {
            let candidate = ancestor.name + "." + name
            if self.types[candidate] != nil ||
                self.protocols[candidate] != nil {
                return candidate
            }
            cur = ancestor.parent
        }
        return name
    }

    // Map unqualified sibling/nested type names to qualified Ty names.
    func _nested_type_env(_ info: TypeInfo,
                          _ env: [String: Ty]) throws -> [String: Ty] {
        var out: [String: Ty] = [:]
        var chain: [TypeInfo] = []
        var cur: TypeInfo? = info
        while let t = cur {
            chain.append(t)
            cur = t.parent
        }
        var i = chain.count - 1
        while i >= 0 {
            let anc = chain[i]
            for (leaf, child) in anc.nested {
                out[leaf] = Ty.named(child.name)
            }
            let anc_env = anc.generic_env()
            for member in ty_decl_members(anc.decl) {
                if let alias = member as? TypeAliasDecl {
                    if out[alias.name] == nil {
                        out[alias.name] = try self.resolve_type(alias.ty,
                                                               anc_env)
                    }
                }
            }
            i -= 1
        }
        var generic_names: [String] = []
        for param in info.generic_params {
            generic_names.append(param.name)
        }
        var filtered: [String: Ty] = [:]
        for (name, ty) in out {
            if !generic_names.contains(name) {
                filtered[name] = ty
            }
        }
        return filtered
    }

    // Resolve parameter types; variadic parameters become arrays.
    func _param_types(_ params: [Param],
                      _ env: [String: Ty]) throws -> [Ty] {
        var out: [Ty] = []
        for param in params {
            var ty = try self.resolve_type(param.ty, env)
            if param.is_variadic {
                ty = Ty.array(ty)
            }
            out.append(ty)
        }
        return out
    }

    func _func_info(_ decl: FuncDecl, _ owner: TypeInfo?,
                    _ env: [String: Ty]?) throws -> FuncInfo {
        let base_env = env ?? [:]
        var gen_env = base_env
        for param in decl.generic_params {
            gen_env[param.name] = Ty.generic(param.name)
        }
        var ret = VOID
        if let ret_node = decl.ret {
            ret = try self.resolve_type(ret_node, gen_env)
        }
        let fi = FuncInfo()
        fi.name = decl.name
        fi.params = decl.params
        fi.param_types = try self._param_types(decl.params, gen_env)
        fi.ret = ret
        fi.generics = decl.generic_params
        fi.body = decl.body
        fi.owner = owner
        fi.decl = decl
        fi.generic_env = gen_env
        fi.line = decl.line
        fi.is_operator = decl.is_operator
        fi.operator_fixity = decl.fixity
        fi.extern_symbol = extern_symbol(decl.attributes) ?? ""
        return fi
    }

    func _resolve_inheritance(_ info: TypeInfo) throws {
        if info.superclass_name != nil {
            var sup_name = info.superclass_name!
            if self.types[sup_name] == nil && info.parent != nil {
                var cur = info.parent
                while let ancestor = cur {
                    let candidate = ancestor.name + "." + sup_name
                    if self.types[candidate] != nil {
                        sup_name = candidate
                        break
                    }
                    cur = ancestor.parent
                }
            }
            var cur = info.parent
            while let ancestor = cur {
                let candidate = ancestor.name + "." + sup_name
                if self.protocols[candidate] != nil {
                    sup_name = candidate
                    break
                }
                cur = ancestor.parent
            }
            if self.protocols[sup_name] != nil {
                info.conformances.append(sup_name)
            } else if let target_info = self.types[sup_name] {
                if target_info.kind != "class" {
                    try self.error("'\(sup_name)' is a \(target_info.kind), not a " +
                                   "class", info.decl)
                }
                info.superclass = target_info
            } else {
                try self.error("unknown superclass or protocol '\(sup_name)'",
                               info.decl)
            }
        }
        // remove protocol names that were resolved as superclass already
        var kept: [String] = []
        for name in info.conformances {
            if self.types[name] == nil || self.types[name]!.kind == "protocol" {
                kept.append(name)
            }
        }
        info.conformances = kept
        info.is_error = info.is_error || info.conformances.contains("Error")
    }

    func _add_extension(_ decl: ExtensionDecl) throws {
        let target = decl.target
        var name: String? = nil
        var named_target: NamedType? = nil
        if target != nil {
            let target_node = target!
            if let named = target_node as? NamedType {
                named_target = named
                name = named.name
            } else if target_node is ArrayType {
                name = "Array"
            } else if target_node is DictType {
                name = "Dictionary"
            }
        }
        if name == nil {
            try self.error("unsupported extension target", decl)
        }
        let target_name = name!
        for conformance in decl.conformances {
            try self._validate_conformance(conformance, decl)
        }
        var ext: ExtensionInfo
        if let existing = self.extensions[target_name] {
            ext = existing
        } else {
            let fresh = ExtensionInfo()
            fresh.target_name = target_name
            self.extensions[target_name] = fresh
            ext = fresh
        }
        var env: [String: Ty] = [:]
        if named_target != nil {
            if let info = self.types[target_name] {
                env = info.generic_env()
            } else if target_name == "Array" {
                env = ["Element": Ty.generic("T")]
            } else if target_name == "Dictionary" {
                env = ["Key": Ty.generic("K"), "Value": Ty.generic("V")]
            } else if target_name == "Set" {
                env = ["Element": Ty.generic("T")]
            }
        }
        for member in decl.members {
            try self.validate_attributes(member)
            let mods = member.modifiers
            if let var_decl = member as? VarDecl {
                if let bad = ty_first_unsupported_modifier(mods) {
                    try self.error("'\(bad)' properties are not " +
                                   "supported by Swim yet", var_decl)
                }
            } else if let sub_decl = member as? SubscriptDecl {
                if let bad = ty_first_unsupported_modifier(mods) {
                    try self.error("'\(bad)' properties are not " +
                                   "supported by Swim yet", sub_decl)
                }
            }
            if let var_decl = member as? VarDecl {
                for accessor in var_decl.accessors {
                    if accessor.kind == "willSet" || accessor.kind == "didSet" {
                        try self.error("property observers are not allowed in " +
                                       "extensions (stored properties cannot be " +
                                       "added by an extension)", var_decl)
                    }
                }
            }
            if let deinit_decl = member as? DeinitDecl {
                try self.error("deinit is only allowed in class declarations, " +
                               "not in extensions", deinit_decl)
            }
            var is_static = mods.contains("static") || mods.contains("class")
            if let func_decl = member as? FuncDecl {
                let fi = try self._func_info(func_decl, nil, env)
                if fi.is_operator {
                    is_static = true
                    let key = ty_fixity_or_infix(fi.operator_fixity) + " " +
                        fi.name
                    var ops = self.operators[key] ?? []
                    ops.append(fi)
                    self.operators[key] = ops
                }
                fi.is_static = is_static
                fi.is_mutating = mods.contains("mutating")
                fi.is_method = !is_static
                if is_static {
                    var funcs = ext.static_funcs[fi.name] ?? []
                    funcs.append(fi)
                    ext.static_funcs[fi.name] = funcs
                } else {
                    var funcs = ext.methods[fi.name] ?? []
                    funcs.append(fi)
                    ext.methods[fi.name] = funcs
                }
            } else if let var_decl = member as? VarDecl {
                var ty = UNKNOWN
                if let ty_node = var_decl.ty {
                    ty = try self.resolve_type(ty_node, env)
                }
                if !var_decl.accessors.isEmpty {
                    let cp = ComputedProp()
                    cp.name = var_decl.name
                    cp.ty = ty
                    cp.owner = nil
                    cp.accessors = var_decl.accessors
                    cp.is_static = is_static
                    cp.decl = var_decl
                    ext.computed[var_decl.name] = cp
                } else {
                    // stored properties in extensions are not allowed in Swift
                    try self.error("stored properties are not allowed in " +
                                   "extensions", var_decl)
                }
            } else if let sub_decl = member as? SubscriptDecl {
                if sub_decl.accessors.isEmpty {
                    try self.error("expected subscript accessors", sub_decl)
                }
                let si = SubscriptInfo()
                si.params = sub_decl.params
                si.param_types = try self._param_types(sub_decl.params, env)
                si.ret = try self.resolve_type(sub_decl.ret, env)
                si.accessors = sub_decl.accessors
                si.is_static = is_static
                si.decl = sub_decl
                ext.subscripts.append(si)
            } else if let init_decl = member as? InitDecl {
                let fi = FuncInfo()
                fi.name = "init"
                fi.params = init_decl.params
                fi.param_types = try self._param_types(init_decl.params, env)
                fi.ret = UNKNOWN
                fi.body = init_decl.body
                fi.is_init = true
                fi.failable = init_decl.failable
                fi.failable_mode = init_decl.failable_mode
                fi.decl = init_decl
                fi.generic_env = env
                fi.line = init_decl.line
                ext.inits.append(fi)
            }
        }
    }

    // ------------------------------------------------------ type resolution
    func resolve_type(_ node: TypeNode?,
                      _ env: [String: Ty]? = nil) throws -> Ty {
        if node == nil {
            return UNKNOWN
        }
        let scope = env ?? [:]
        let n = node!
        if let named = n as? NamedType {
            let name = named.name
            if let mapped = scope[name] {
                return mapped
            }
            if let prim = PRIM_KINDS[name] {
                return Ty.prim(prim)
            }
            if name == "Optional" || name == "ImplicitlyUnwrappedOptional" {
                if !named.args.isEmpty {
                    return Ty.optional(try self.resolve_type(named.args[0],
                                                             scope))
                }
                return Ty.optional(UNKNOWN)
            }
            if name == "Array" {
                if !named.args.isEmpty {
                    return Ty.array(try self.resolve_type(named.args[0], scope))
                }
                return Ty.array(UNKNOWN)
            }
            if name == "Dictionary" {
                if named.args.count >= 2 {
                    return Ty.dict(try self.resolve_type(named.args[0], scope),
                                   try self.resolve_type(named.args[1], scope))
                }
                return Ty.dict(UNKNOWN, UNKNOWN)
            }
            if name == "Set" {
                if !named.args.isEmpty {
                    return Ty.set(try self.resolve_type(named.args[0], scope))
                }
                return Ty.set(UNKNOWN)
            }
            if name == "Any" {
                return ANY
            }
            if name == "AnyObject" {
                return Ty.named("RootObj")
            }
            if name == "Never" {
                return VOID
            }
            if name == "Self" {
                return UNKNOWN
            }
            if let alias = self.aliases[name] {
                if !alias.generic_params.isEmpty && !named.args.isEmpty {
                    var alias_env: [String: Ty] = [:]
                    var i = 0
                    while i < alias.generic_params.count &&
                        i < named.args.count {
                        alias_env[alias.generic_params[i].name] =
                            try self.resolve_type(named.args[i], scope)
                        i += 1
                    }
                    return try self.resolve_type(alias.ty, alias_env)
                }
                // Both branches resolve the alias body; the generic case just
                // supplies an environment.
                return try self.resolve_type(alias.ty, scope)
            }
            var args: [Ty] = []
            for arg in named.args {
                args.append(try self.resolve_type(arg, scope))
            }
            // `Comparable` and friends need no special case: they resolve to
            // `Ty.named(name, args)` like any other named type.
            return Ty.named(name, args)
        }
        if let optional = n as? OptionalType {
            return Ty.optional(try self.resolve_type(optional.inner, scope))
        }
        if let array = n as? ArrayType {
            return Ty.array(try self.resolve_type(array.elem, scope))
        }
        if let dict = n as? DictType {
            return Ty.dict(try self.resolve_type(dict.key, scope),
                           try self.resolve_type(dict.value, scope))
        }
        if let tuple = n as? TupleType {
            var types: [Ty] = []
            var labels: [String] = []
            var has_label = false
            for element in tuple.elements {
                types.append(try self.resolve_type(element.ty, scope))
                var label = ""
                if let explicit = element.label {
                    label = explicit
                }
                if !label.isEmpty { has_label = true }
                labels.append(label)
            }
            return Ty.tuple(types, has_label ? labels : [])
        }
        if let func_ty = n as? FuncType {
            var params: [Ty] = []
            for param in func_ty.params {
                params.append(try self.resolve_type(param, scope))
            }
            let ret = try self.resolve_type(func_ty.ret, scope)
            return Ty.func_ty(params, ret)
        }
        if let inout_ty = n as? InoutType {
            return try self.resolve_type(inout_ty.inner, scope)
        }
        return UNKNOWN
    }

    // ------------------------------------------------------------ lookups
    func type_info(_ ty: Ty?) -> TypeInfo? {
        if ty == nil || ty!.kind != "named" {
            return nil
        }
        return self.types[ty!.name]
    }

    func type_args_env(_ ty: Ty) -> [String: Ty] {
        let info = self.type_info(ty)
        if info == nil || !info!.is_generic {
            return [:]
        }
        var mapping: [String: Ty] = [:]
        var i = 0
        while i < info!.generic_params.count && i < ty.args.count {
            mapping[info!.generic_params[i].name] = ty.args[i]
            i += 1
        }
        return mapping
    }

    func field_type(_ ty: Ty, _ name: String) -> Ty? {
        let info = self.type_info(ty)
        if info == nil {
            return nil
        }
        let env = self.type_args_env(ty)
        var cur = info
        while let info_cur = cur {
            for f in info_cur.fields {
                if f.name == name {
                    return substitute(f.ty, env)
                }
            }
            cur = info_cur.superclass
        }
        return nil
    }

    func field_info(_ ty: Ty, _ name: String) -> FieldInfo? {
        let info = self.type_info(ty)
        if info == nil {
            return nil
        }
        var cur = info
        while let info_cur = cur {
            for f in info_cur.fields {
                if f.name == name {
                    return f
                }
            }
            cur = info_cur.superclass
        }
        return nil
    }

    func computed_prop(_ ty: Ty, _ name: String) -> ComputedProp? {
        let info = self.type_info(ty)
        if info == nil {
            return nil
        }
        let env = self.type_args_env(ty)
        var cur = info
        while let info_cur = cur {
            if let cp = info_cur.computed[name] {
                let out = ComputedProp()
                out.name = cp.name
                out.ty = substitute(cp.ty, env)
                out.accessors = cp.accessors
                out.owner = info_cur
                out.is_static = cp.is_static
                out.decl = cp.decl
                return out
            }
            if let ext = self.extensions[info_cur.name] {
                if let cp = ext.computed[name] {
                    let out = ComputedProp()
                    out.name = cp.name
                    out.ty = cp.ty
                    out.accessors = cp.accessors
                    out.owner = info_cur
                    out.is_static = cp.is_static
                    out.decl = cp.decl
                    return out
                }
            }
            cur = info_cur.superclass
        }
        return nil
    }

    func find_methods(_ ty: Ty, _ name: String) -> [FuncInfo] {
        let info = self.type_info(ty)
        var out: [FuncInfo] = []
        if let info = info {
            let env = self.type_args_env(ty)
            var cur: TypeInfo? = info
            while let info_cur = cur {
                if let funcs = info_cur.methods[name] {
                    for fi in funcs {
                        out.append(self._specialize(fi, env))
                    }
                }
                cur = info_cur.superclass
            }
        }
        var ext_key = ty.kind
        if ty.kind == "named" { ext_key = ty.name }
        if let ext = self.extensions[ext_key] {
            if let funcs = ext.methods[name] {
                for fi in funcs {
                    out.append(self._specialize(fi, [:]))
                }
            }
        }
        // builtin pseudo-types for primitive extensions are keyed by Swift name
        if let prim_key = self._prim_key(ty) {
            var skip = false
            if ty.kind == "named" && ty.name == prim_key { skip = true }
            if !skip {
                if let ext2 = self.extensions[prim_key] {
                    if let funcs = ext2.methods[name] {
                        for fi in funcs {
                            out.append(fi)
                        }
                    }
                }
            }
        }
        // methods provided by protocol extensions
        if let info = info {
            for conf in info.all_conformances() {
                if let ext3 = self.extensions[conf] {
                    if let funcs = ext3.methods[name] {
                        for fi in funcs {
                            out.append(fi)
                        }
                    }
                }
            }
        }
        return out
    }

    func _prim_key(_ ty: Ty) -> String? {
        if ty.kind == "string" { return "String" }
        if ty.kind == "int" { return "Int" }
        if ty.kind == "float" { return "Double" }
        if ty.kind == "bool" { return "Bool" }
        if ty.kind == "char" { return "Character" }
        if ty.kind == "array" { return "Array" }
        if ty.kind == "dict" { return "Dictionary" }
        return nil
    }

    func _specialize(_ fi: FuncInfo, _ env: [String: Ty]) -> FuncInfo {
        if env.isEmpty {
            return fi
        }
        let out = FuncInfo()
        out.name = fi.name
        out.params = fi.params
        var param_types: [Ty] = []
        for param_ty in fi.param_types {
            param_types.append(substitute(param_ty, env))
        }
        out.param_types = param_types
        out.ret = substitute(fi.ret, env)
        out.generics = fi.generics
        out.body = fi.body
        out.owner = fi.owner
        out.is_method = fi.is_method
        out.is_static = fi.is_static
        out.is_mutating = fi.is_mutating
        out.is_init = fi.is_init
        out.failable = fi.failable
        out.failable_mode = fi.failable_mode
        out.is_operator = fi.is_operator
        out.operator_fixity = fi.operator_fixity
        out.`throws` = fi.`throws`
        out.decl = fi.decl
        out.generic_env = fi.generic_env
        out.line = fi.line
        return out
    }

    func find_static_methods(_ ty: Ty, _ name: String) -> [FuncInfo] {
        let info = self.type_info(ty)
        var out: [FuncInfo] = []
        if let info = info {
            let env = self.type_args_env(ty)
            if let funcs = info.static_funcs[name] {
                for fi in funcs {
                    out.append(self._specialize(fi, env))
                }
            }
        }
        var ext_key: String? = nil
        if ty.kind == "named" {
            ext_key = ty.name
        } else {
            ext_key = self._prim_key(ty)
        }
        if let key = ext_key {
            if let ext = self.extensions[key] {
                if let funcs = ext.static_funcs[name] {
                    for fi in funcs {
                        out.append(fi)
                    }
                }
            }
        }
        return out
    }

    func find_operators(_ fixity: String, _ symbol: String) -> [FuncInfo] {
        return self.operators[fixity + " " + symbol] ?? []
    }

    func find_functions(_ name: String) -> [FuncInfo] {
        return self.global_funcs[name] ?? []
    }

    func find_inits(_ ty: Ty) -> [FuncInfo] {
        let info = self.type_info(ty)
        if info == nil {
            return []
        }
        let env = self.type_args_env(ty)
        var out: [FuncInfo] = []
        for fi in info!.inits {
            out.append(self._specialize(fi, env))
        }
        if let ext = self.extensions[info!.name] {
            for fi in ext.inits {
                out.append(fi)
            }
        }
        return out
    }

    func has_synthesized_memberwise_init(_ info: TypeInfo) -> Bool {
        return info.kind == "struct" && info.inits.isEmpty
    }

    // All subscript declarations available on ``ty`` (own + extension).
    func find_subscripts(_ ty: Ty) -> [SubscriptInfo] {
        var out: [SubscriptInfo] = []
        let info = self.type_info(ty)
        var env: [String: Ty] = [:]
        if let info = info {
            env = self.type_args_env(ty)
            for si in info.subscripts {
                out.append(self._specialize_subscript(si, env))
            }
        }
        var ext_key: String? = nil
        if let info = info {
            ext_key = info.name
        } else {
            ext_key = self._prim_key(ty)
        }
        if let key = ext_key {
            if let ext = self.extensions[key] {
                for si in ext.subscripts {
                    out.append(self._specialize_subscript(si, env))
                }
            }
        }
        return out
    }

    func _specialize_subscript(_ si: SubscriptInfo,
                               _ env: [String: Ty]) -> SubscriptInfo {
        if env.isEmpty {
            return si
        }
        let out = SubscriptInfo()
        out.params = si.params
        var param_types: [Ty] = []
        for param_ty in si.param_types {
            param_types.append(substitute(param_ty, env))
        }
        out.param_types = param_types
        out.ret = substitute(si.ret, env)
        out.accessors = si.accessors
        out.owner = si.owner
        out.is_static = si.is_static
        out.decl = si.decl
        out.nim_get = si.nim_get
        out.nim_set = si.nim_set
        return out
    }

    // ------------------------------------------------------- misc queries
    func is_error_type(_ ty: Ty?) -> Bool {
        let info = self.type_info(ty)
        if info == nil {
            return false
        }
        return info!.is_error || info!.conformances.contains("Error")
    }

    // Resolve a bare type name (used for superclass resolution).
    func resolve_type_str(_ name: String,
                          _ env: [String: Ty]? = nil) throws -> Ty {
        let named = NamedType()
        named.name = name
        return try self.resolve_type(named, env ?? [:])
    }
}

func build_registry(_ module: Module,
                    _ filename: String = "<input>") throws -> Registry {
    return try Registry(module: module, filename: filename)
}
