// codegen.sw -- direct C code generator: Swim AST -> C source (no Nim
// intermediate).
//
// The generated C targets the Swim runtime in `runtime/swimrt.h`, a dynamic
// object model with Swift-style atomic ARC and value semantics for value
// types.  Function/method dispatch, coercion, operators, collection algorithms
// and pattern helpers all live in the runtime; this module lowers the AST to
// calls.
//
// Emission is deterministic and stable, so Stage 1 and Stage 2 produce byte
// identical C: every emitted ordering, blank line, comment and indentation is
// preserved.  `%`-formatting is done by `swim_fmt(<template>, [<args>])` calls;
// node identity maps are keyed by `nodeId`; sets are arrays with `.contains`;
// and dictionary insertion order is explicit (a Swim Dictionary iterates in
// insertion order).
import ast
import errors
import parser
import types

// The version string used in the generated header line.
let SWIM_VERSION = "0.2.0"

// Cleanup kinds tracked per Ctx for the explicit MSVC cleanup calls (MSVC has
// no `__attribute__((cleanup))`; SWIM_SCOPE_CLEANUP/SWIM_TRY_CLEANUP are
// no-ops on GCC/Clang).
let CLEANUP_SCOPE = 0
let CLEANUP_TRY = 1

// Free functions implemented by the runtime; only membership is tested.
let BUILTIN_FUNCS: [String] = [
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

// C reserved words; only membership is tested.
let C_KEYWORDS: [String] = [
    "auto", "break", "case", "char", "const", "continue", "default", "do",
    "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline",
    "int", "long", "register", "restrict", "return", "short", "signed",
    "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned",
    "void", "volatile", "while", "bool", "true", "false", "NULL",
]

let KIND_TO_PRIMDESC: [String: String] = [
    "int": "SwimType_Int", "int8": "SwimType_Int8", "int16": "SwimType_Int16",
    "int32": "SwimType_Int32", "int64": "SwimType_Int64", "uint": "SwimType_UInt",
    "uint8": "SwimType_UInt8", "uint16": "SwimType_UInt16",
    "uint32": "SwimType_UInt32", "uint64": "SwimType_UInt64",
    "float": "SwimType_Double", "float32": "SwimType_Float32",
    "float64": "SwimType_Double", "bool": "SwimType_Bool",
    "string": "SwimType_String", "char": "SwimType_Char", "void": "SwimType_Void",
]

// ---------------------------------------------------------------------------
// Formatting helpers
// ---------------------------------------------------------------------------
// Repr-style quoting: type names only, so single quotes and no escaping are
// enough for the one diagnostic that uses `%r`.
func reprText(_ text: String) -> String {
    return "'" + text + "'"
}

// A two-digit lowercase hex byte.
func hex2(_ value: Int) -> String {
    let digits = "0123456789abcdef"
    return String(digits[(value >> 4) & 0xF]) + String(digits[value & 0xF])
}

// Minimal `%` string formatting for the directives the generator uses: `%s`,
// `%d`, `%r` and `%%`.  The arguments are
// already-rendered strings, so `%s` and `%d` are interchangeable here (every
// `%d` site passes the exact decimal text).
func swim_fmt(_ template: String, _ args: [String]) -> String {
    var out = ""
    var i = 0
    var ai = 0
    while i < template.count {
        let c = template[i]
        if Int(c) == 0x25 && i + 1 < template.count {
            let n = Int(template[i + 1])
            if n == 0x73 || n == 0x64 {
                if ai < args.count {
                    out += args[ai]
                    ai += 1
                }
                i += 2
                continue
            }
            if n == 0x72 {
                if ai < args.count {
                    out += reprText(args[ai])
                    ai += 1
                }
                i += 2
                continue
            }
            if n == 0x25 {
                out += "%"
                i += 2
                continue
            }
        }
        out += String(c)
        i += 1
    }
    return out
}

func c_ident(_ name: String) -> String {
    var out = ""
    var i = 0
    while i < name.count {
        let ch = name[i]
        let b = Int(ch)
        if b >= 0x80 {
            // A multi-byte UTF-8 sequence is one character and yields a
            // single "_".  (Approximation: a
            // non-ASCII code point is never treated as alphanumeric here.)
            var j = i + 1
            while j < name.count {
                let nb = Int(name[j])
                if nb >= 0x80 && nb < 0xC0 {
                    j += 1
                } else {
                    break
                }
            }
            out += "_"
            i = j
            continue
        }
        let alnum = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A) || b == 0x5F
        if alnum {
            out += String(ch)
        } else {
            out += "_"
        }
        i += 1
    }
    var text = out.isEmpty ? "_" : out
    let first = Int(text[0])
    if first >= 0x30 && first <= 0x39 {
        text = "_" + text
    }
    if C_KEYWORDS.contains(text) {
        text = "sw_" + text
    }
    return text
}

// A C string literal for arbitrary UTF-8 source text.  A Swim String is a byte
// buffer, so iterating bytes covers each code point's bytes (every byte of a
// multi-byte code point is >= 0x80 and is emitted as `\xHH`).
func c_string(_ text: String) -> String {
    var out = "\""
    var i = 0
    while i < text.count {
        let ch = text[i]
        let o = Int(ch)
        if o == 0x5C {
            out += "\\\\"
        } else if o == 0x22 {
            out += "\\\""
        } else if o == 0x3F {
            // C trigraphs turn "??=" (and seven other "??x" pairs) into a
            // different character inside a string literal, so escape '?'.
            out += "\\?"
        } else if o == 0x0A {
            out += "\\n"
        } else if o == 0x0D {
            out += "\\r"
        } else if o == 0x09 {
            out += "\\t"
        } else if o < 32 {
            out += "\\x" + hex2(o)
        } else if o < 128 {
            out += String(ch)
        } else {
            out += "\\x" + hex2(o)
        }
        i += 1
    }
    out += "\""
    return out
}

// ---------------------------------------------------------------------------
// Emitter
// ---------------------------------------------------------------------------
class Emitter {
    var lines: [String] = []
    var indent: Int = 1

    func line(_ text: String = "") {
        if !text.isEmpty {
            var pad = ""
            var i = 0
            while i < self.indent {
                pad += "    "
                i += 1
            }
            self.lines.append(pad + text)
        } else {
            self.lines.append("")
        }
    }

    func raw(_ text: String) {
        var body = text
        while body.hasSuffix("\n") {
            body = String(body.dropLast(1))
        }
        for ln in body.components(separatedBy: "\n") {
            self.line(ln)
        }
    }

    func push() {
        self.indent += 1
    }

    func pop() {
        self.indent -= 1
    }
}

// ---------------------------------------------------------------------------
// Small data classes
// ---------------------------------------------------------------------------
class JobParam {
    var name: String = ""
    var ty: Ty = UNKNOWN
    var label: String? = nil
    var is_inout: Bool = false
    var is_variadic: Bool = false
    var `default`: Expr? = nil
}

class VarRef {
    // kind: frame | global | inout | static | localfn
    var kind: String = "frame"
    var slot: Int = -1
    var depth: Int = 0
    var ty: Ty = UNKNOWN
    var decl: FuncDecl? = nil
    var decl_name: String = ""
    var cname: String = ""
    var type_info: TypeInfo? = nil

    init() {}

    init(_ kind: String, _ slot: Int, _ depth: Int, _ ty: Ty) {
        self.kind = kind
        self.slot = slot
        self.depth = depth
        self.ty = ty
    }

    init(_ kind: String, _ slot: Int, _ depth: Int, _ ty: Ty, _ fdecl: FuncDecl?) {
        self.kind = kind
        self.slot = slot
        self.depth = depth
        self.ty = ty
        self.decl = fdecl
    }
}

class Job {
    var cname: String = ""
    // func | method | static | init | prop_get | prop_set | sub_get | sub_set |
    // defaults | closure | defer | op | deinit
    var kind: String = ""
    var params: [JobParam] = []
    var body: [Stmt] = []
    var ret_ty: Ty = VOID
    var has_self: Bool = false
    var self_ty: Ty? = nil
    var type_info: TypeInfo? = nil
    var mutating: Bool = false
    var failable: Bool = false
    var defaults_cname: String = ""
    var label: String = ""
    var decl: Decl? = nil
    var parent_ctx: Ctx? = nil
    var is_init: Bool = false
    var is_static: Bool = false
    var is_operator: Bool = false
    var fixity: String? = nil
    var op_symbol: String = ""
    var owner_name: String = ""
    // Attributes set outside the class initializer.
    var display_name: String = ""
    var synth_init: Bool = false
    var closure_has_return: Bool = false
    var static_slot: Int = -1
    var observed_field: String = ""
    var observers: [AccessorDecl] = []
}

// `ctx.breaks` entries: (break_label, continue_label_or_nil, label).
class BreakTarget {
    var brk: String = ""
    var cont: String? = nil
    var label: String? = nil
}

// `ctx.temps` entries: (name, indent_depth).
class TempEntry {
    var name: String = ""
    var depth: Int = 0
    var block: Int = 0  // lexical block id where the temp was declared
}

// `init_jobs[name]` entries: (labels, cname, failable, param_types).
class InitJobEntry {
    var labels: String = ""
    var cname: String = ""
    var failable: Bool = false
    var param_tys: [Ty] = []
}

// `raw_regs` entries: (info, case_name, raw_expr) where `raw_expr` is an
// int, a string or an AST literal.  `types.sw` tags those three cases with
// `EnumRawValue`.
class RawReg {
    var info: TypeInfo? = nil
    var case_name: String = ""
    var raw_value: EnumRawValue? = nil
}

// `static_inits` entries: (info, name, sv).
class StaticInit {
    var info: TypeInfo? = nil
    var name: String = ""
    var sv: StaticVarInfo? = nil
}

// An (FieldInfo, Ty) pair, as returned by `all_fields()`.
class FieldAndTy {
    var field: FieldInfo = FieldInfo()
    var ty: Ty = UNKNOWN
}

// A (name, slot) entry produced by `pattern_condition`.
class BindingSlot {
    var name: String = ""
    var slot: Int = 0
}

// The (cond_code, bindings) result of `pattern_condition`.
class PatternCond {
    var code: String = "1"
    var bindings: [BindingSlot] = []
}

// (pat, name, slot) entries collected for `do`/`catch`.
class BindSpec {
    var pattern: Pattern? = nil
    var name: String = ""
    var slot: Int = 0
}

// The (pat, cond) pairs `gen_switch` evaluates first.
class EvalPattern {
    var pattern: Pattern? = nil
    var cond: PatternCond = PatternCond()
}

// The (labels, vals, posts) result of `gen_call_args`; a "post" is a
// deferred inout writeback.
class CallArgs {
    var labels: [String] = []
    var vals: [String] = []
    var posts: [PendingWriteback] = []
}

class PendingWriteback {
    var target: Expr? = nil
    var cell: String = ""
}

// The `on_success` / `on_fail` actions `emit_cond_chain` uses.
// Swim has no throwing closure types, so each callback is described instead.
class CondAction {
    // none | block | emit | block_emit
    var kind: String = "none"
    var body: [Stmt] = []
    var text: String = ""

    init() {}

    init(_ kind: String, _ body: [Stmt], _ text: String) {
        self.kind = kind
        self.body = body
        self.text = text
    }
}

// ---------------------------------------------------------------------------
// Ctx
// ---------------------------------------------------------------------------
// One parameter of a call, with the type it expects.  `arg_expectations`
// returns (label, Ty) pairs; a class avoids fixed-shape tuple handling
// (docs/bootstrap.md section 3).
class ExpectedParam {
    var label: String = ""
    var ty: Ty = UNKNOWN
    var variadic: Bool = false

    init(_ label: String, _ ty: Ty, _ variadic: Bool) {
        self.label = label
        self.ty = ty
        self.variadic = variadic
    }
}

class Ctx {
    var cg: CGen? = nil
    var cname: String = ""
    var kind: String = ""
    var parent: Ctx? = nil
    var ret_ty: Ty = VOID
    var self_ty: Ty? = nil
    var type_info: TypeInfo? = nil
    var is_init: Bool = false
    var failable: Bool = false
    var is_static: Bool = false
    var has_self: Bool = false
    var em: Emitter = Emitter()
    var scopes: [[String: VarRef]] = [[:]]
    var nslots: Int = 0
    var temp: Int = 0
    var label_n: Int = 0
    var breaks: [BreakTarget] = []
    var node_slots: [Int: Int] = [:]
    var pair_slots: [Int: Int] = [:]
    var temps: [TempEntry] = []
    var block_depth: Int = 0
    // MSVC has no `__attribute__((cleanup))`, so the generator tracks the open
    // defer scopes and try frames here and emits explicit cleanup calls that
    // are no-ops on GCC/Clang.  `cleanup_depths` stores `breaks.count` when the
    // entry was opened, so `break`/`continue` only unwind entries opened inside
    // the target loop.  The three arrays are kept in lockstep.
    var cleanup_names: [String] = []
    var cleanup_kinds: [Int] = []
    var cleanup_depths: [Int] = []
    // Lexical block ids: `block_parents[id]` is the enclosing block (-1 for the
    // function body).  Temps record the block they were declared in, so exit
    // cleanups never reference a temporary whose block has already closed
    // (MSVC expands SWIM_TEMP_CLEANUP to a real reference).
    var block_parents: [Int] = [-1]
    var block_stack: [Int] = []
    var block_id: Int = 0
    var block_seq: Int = 0
    // Active `SWIM_ITER_TEMP` loop iterators (name + `breaks.count` when the
    // loop was opened), so MSVC (no cleanup attribute) gets explicit frees.
    var iter_names: [String] = []
    var iter_depths: [Int] = []
    var is_main: Bool = false
    var proc_name: String = ""
    var res_n: Int = 0  // unique name counter for `return` result locals

    init() {}

    init(_ cg: CGen, _ cname: String, _ kind: String) {
        self.cg = cg
        self.cname = cname
        self.kind = kind
        self.is_main = kind == "main"
    }

    init(_ cg: CGen, _ cname: String, _ kind: String, _ parent: Ctx?,
         _ ret_ty: Ty, _ self_ty: Ty?, _ type_info: TypeInfo?,
         _ is_init: Bool, _ failable: Bool, _ is_static: Bool) {
        self.cg = cg
        self.cname = cname
        self.kind = kind
        self.parent = parent
        self.ret_ty = ret_ty
        self.self_ty = self_ty
        self.type_info = type_info
        self.is_init = is_init
        self.failable = failable
        self.is_static = is_static
        self.is_main = kind == "main"
    }

    // -- scopes ---------------------------------------------------------
    func push_scope() {
        self.scopes.append([:])
    }

    func pop_scope() {
        if !self.scopes.isEmpty {
            self.scopes.removeLast()
        }
    }

    func bind(_ name: String, _ ref: VarRef) {
        self.scopes[self.scopes.count - 1][name] = ref
    }

    func lookup(_ name: String) -> VarRef? {
        var i = self.scopes.count - 1
        while i >= 0 {
            if let ref = self.scopes[i][name] {
                return ref
            }
            i -= 1
        }
        return nil
    }

    func new_slot() -> Int {
        let idx = self.nslots
        self.nslots += 1
        return idx
    }

    func slot_for_node(_ node: Node) -> Int {
        let key = node.ensureNodeId()
        if let s = self.node_slots[key] {
            return s
        }
        let s = self.new_slot()
        self.node_slots[key] = s
        return s
    }

    // The slot for tuple destructuring: keyed by the node id and the element
    // index.
    func slot_for_node_at(_ node: Node, _ i: Int) -> Int {
        let key = node.ensureNodeId() * 4096 + i
        if let s = self.pair_slots[key] {
            return s
        }
        let s = self.new_slot()
        self.pair_slots[key] = s
        return s
    }

    func new_temp() -> String {
        self.temp += 1
        let name = "t" + String(self.temp)
        self.em.line("SWIM_TEMP(" + name + ");")
        let entry = TempEntry()
        entry.name = name
        entry.depth = self.em.indent
        entry.block = self.block_id
        self.temps.append(entry)
        return name
    }

    func new_label(_ prefix: String) -> String {
        self.label_n += 1
        return prefix + String(self.label_n)
    }

    func line(_ text: String = "") {
        self.em.line(text)
    }

    // -- explicit cleanups (MSVC) ---------------------------------------
    // Push an active cleanup (defer scope or try frame), tagged with the
    // current `breaks` depth.
    func push_cleanup(_ name: String, _ kind: Int) {
        self.cleanup_names.append(name)
        self.cleanup_kinds.append(kind)
        self.cleanup_depths.append(self.breaks.count)
    }

    func pop_cleanup() {
        if self.cleanup_names.isEmpty {
            return
        }
        self.cleanup_names.removeLast()
        self.cleanup_kinds.removeLast()
        self.cleanup_depths.removeLast()
    }

    // The innermost active defer scope, or "" when none is open.
    func current_defer_scope() -> String {
        var i = self.cleanup_names.count - 1
        while i >= 0 {
            if self.cleanup_kinds[i] == CLEANUP_SCOPE {
                return self.cleanup_names[i]
            }
            i -= 1
        }
        return ""
    }

    // Emit the explicit cleanup calls for every entry opened deeper than `stop`
    // break targets, innermost first.  `stop` is -1 to unwind everything (a
    // `return`) or the index of the loop/switch that `break`/`continue` leaves.
    // The macros are no-ops on GCC/Clang, where the cleanup attribute already
    // runs at the same point, so their behaviour is unchanged.
    func emit_cleanups(_ stop: Int) {
        // Function exit (`stop < 0`): release live temporaries and iterators
        // and the activation frame too.  No-ops on GCC/Clang (cleanup
        // attributes do it), required on MSVC.
        if stop < 0 {
            var t = self.temps.count - 1
            while t >= 0 {
                // Only temporaries lexically in scope here: one declared in a
                // closed inner block is no longer declared (MSVC expands the
                // cleanup to a real reference).
                if self.block_active(self.temps[t].block) {
                    self.line("SWIM_TEMP_CLEANUP(" + self.temps[t].name + ");")
                }
                t -= 1
            }
            var it = self.iter_names.count - 1
            while it >= 0 {
                self.line("SWIM_ITER_CLEANUP(" + self.iter_names[it] + ");")
                it -= 1
            }
        }
        var i = self.cleanup_names.count - 1
        while i >= 0 {
            if self.cleanup_depths[i] > stop {
                if self.cleanup_kinds[i] == CLEANUP_SCOPE {
                    self.line("SWIM_SCOPE_CLEANUP(" + self.cleanup_names[i]
                        + ");")
                } else {
                    self.line("SWIM_TRY_CLEANUP(" + self.cleanup_names[i]
                        + ");")
                }
            }
            i -= 1
        }
        if stop < 0 {
            self.line("SWIM_FRAME_CLEANUP(__fr);")
        }
    }

    // Explicit iterator frees when leaving nested loops on MSVC.
    func emit_iter_cleanups(_ stop: Int, _ include_self: Bool) {
        var i = self.iter_names.count - 1
        while i >= 0 {
            let depth = self.iter_depths[i]
            if depth > stop || (include_self && depth == stop) {
                self.line("SWIM_ITER_CLEANUP(" + self.iter_names[i] + ");")
            }
            i -= 1
        }
    }

    // A value-returning function exit: materialise the retained result into a
    // plain local first (`expr` may still read `__fr` or a temporary), then run
    // the exit cleanups and return it.  Keeps ARC balanced on MSVC, where the
    // cleanup attributes do not exist.
    func ret_value(_ expr: String) {
        self.res_n += 1
        let res = "__res" + String(self.res_n)
        self.line("SwimValue " + res + " = SwimRetainResult(" + expr + ");")
        self.emit_cleanups(-1)
        self.line("return " + res + ";")
    }

    // A void/bool function exit with the explicit MSVC cleanups.
    func ret_plain(_ text: String) {
        self.emit_cleanups(-1)
        self.line(text)
    }

    func push_indent() {
        self.block_seq += 1
        self.block_parents.append(self.block_id)
        self.block_stack.append(self.block_seq)
        self.block_id = self.block_seq
        self.em.push()
    }

    func pop_indent() {
        self.em.pop()
        if !self.block_stack.isEmpty {
            self.block_stack.removeLast()
            if self.block_stack.isEmpty {
                self.block_id = 0
            } else {
                self.block_id = self.block_stack[self.block_stack.count - 1]
            }
        }
    }

    // True when `block` is the current lexical block or one of its ancestors.
    func block_active(_ block: Int) -> Bool {
        var id = self.block_id
        while true {
            if id == block {
                return true
            }
            if id <= 0 {
                return false
            }
            id = self.block_parents[id]
        }
    }
}

// ---------------------------------------------------------------------------
// Static-vars compatibility helpers
// ---------------------------------------------------------------------------
// `TypeInfo.static_vars` is one insertion-ordered map holding either
// a `FieldInfo` or a `ComputedProp`.  `types.sw` exposes that ordering via
// a `StaticVarInfo` wrapper with optional `computed` / `field` members; these
// helpers keep the queries in one place.
func static_var_keys(_ info: TypeInfo) -> [String] {
    var out: [String] = []
    for (key, _) in info.static_vars {
        out.append(key)
    }
    return out
}

// Whether `p.ty` is an `InoutType`, for a possibly-absent type node.
func is_inout_type(_ node: TypeNode?) -> Bool {
    if let t = node {
        return t is InoutType
    }
    return false
}

// `JobParam(name:..., ty:..., label:...)` construction helper.
func make_job_param(_ name: String, _ ty: Ty, _ label: String?) -> JobParam {
    let p = JobParam()
    p.name = name
    p.ty = ty
    p.label = label
    return p
}

// `collect_free_func` needs AST node identity
// (`cand.decl is decl`).  Swim's `===` is not implemented by the runtime, but
// the same parsed node is always the unique (line, col) pair within a module.
func same_decl(_ a: Decl?, _ b: FuncDecl) -> Bool {
    if let a = a {
        return a.line == b.line && a.col == b.col
    }
    return false
}

// The (cname, failable) result of `find_init_cname`.
class InitMatch {
    var cname: String = ""
    var failable: Bool = false
}

// ---------------------------------------------------------------------------
// CGen
// ---------------------------------------------------------------------------
class CGen {
    var module: Module
    var reg: Registry
    var filename: String
    var ctx: Ctx = Ctx()
    var jobs: [Job] = []
    var fn_counter: Int = 0
    var tmp_counter: Int = 0
    var closure_counter: Int = 0
    // emitted pieces
    var prologues: [String] = []
    var data_defs: [String] = []
    var data_names: [String] = []
    var type_defs: [String: String] = [:]
    var ty_desc_names: [String: String] = [:]
    var fn_protos: [String] = []
    // @extern declarations: name -> FuncInfo.  Their calls go straight
    // to the C symbol (no runtime registry), the same way the old
    // hard-coded Dui table did.
    var extern_by_name: [String: FuncInfo] = [:]
    var fn_defs: [String] = []
    var registrations: [String] = []
    var global_count: Int = 0
    var global_slots: [String: Int] = [:]
    var static_slots: [String: Int] = [:]
    var static_inits: [StaticInit] = []
    var main_ctx: Ctx? = nil
    var main_type_info: TypeInfo? = nil
    var user_desc: [String: String] = [:]
    var type_infos: [TypeInfo] = []
    var raw_regs: [RawReg] = []
    var registration_needed: Bool = false
    var string_literals: [String: String] = [:]
    var main_stmts: [Stmt] = []
    var main_stmts_decls: [VarDecl] = []
    var init_jobs: [String: [InitJobEntry]] = [:]
    var globals_ty: [String: Ty] = [:]
    var registration_code: String = ""
    var main_code: String = ""

    init(_ module: Module, _ registry: Registry, _ filename: String) {
        self.module = module
        self.reg = registry
        self.filename = filename
    }

    // ================================================================ utils
    func error(_ msg: String, _ node: Node? = nil) throws {
        var line = -1
        var col = -1
        if let n = node {
            line = n.line
            col = n.col
        }
        throw CompileError(message: msg, filename: self.filename,
                           line: line, col: col)
    }

    func new_cname(_ hint: String) -> String {
        self.fn_counter += 1
        return "swf_" + c_ident(hint) + "_" + String(self.fn_counter)
    }

    func new_data_name(_ hint: String) -> String {
        self.fn_counter += 1
        return "swd_" + c_ident(hint) + "_" + String(self.fn_counter)
    }

    func resolve_ty(_ node: TypeNode?, _ env: [String: Ty] = [:]) -> Ty {
        if node == nil {
            return UNKNOWN
        }
        let out = try? self.reg.resolve_type(node, env)
        return out ?? UNKNOWN
    }

    func type_label(_ ty: Ty) -> String {
        return ty_to_str(ty)
    }

    // ---------------- type descriptors --------------------------------
    func ty_desc(_ ty: Ty?) throws -> String {
        if ty == nil {
            return "&SwimType_Generic"
        }
        let t = ty!
        if t.kind == "unknown" || t.kind == "any" || t.kind == "generic" {
            return t.kind == "generic" ? "&SwimType_Generic" : "&SwimType_Any"
        }
        if let prim = KIND_TO_PRIMDESC[t.kind] {
            return "&" + prim
        }
        if t.kind == "named" {
            if let info = self.reg.types[t.name] {
                if info.kind == "protocol" {
                    return "&SwimType_Any"
                }
                return "&" + (self.user_desc[info.name] ?? "")
            }
            return "&SwimType_Any"
        }
        let key = ty_to_str(t)
        if let existing = self.ty_desc_names[key] {
            return "&" + existing
        }
        let name = self.new_data_name("ty")
        self.ty_desc_names[key] = name
        self.data_names.append(name)
        // Positional initializers in SwimType field order (MSVC has no
        // designated initializers): name, kind, parent, elem, key, value,
        // field_count, fields, case_count, cases, is_error, is_protocol,
        // is_generic.  Omitted trailing members are zero.
        if t.kind == "array" {
            let def = swim_fmt("{ %s, SWIM_KIND_ARRAY, NULL, %s }",
                               [c_string(key), try self.ty_desc(t.elem)])
            self.type_defs[name] = def
        } else if t.kind == "set" {
            let def = swim_fmt("{ %s, SWIM_KIND_SET, NULL, %s }",
                               [c_string(key), try self.ty_desc(t.elem)])
            self.type_defs[name] = def
        } else if t.kind == "dict" {
            let def = swim_fmt("{ %s, SWIM_KIND_DICT, NULL, NULL, %s, %s }",
                               [c_string(key), try self.ty_desc(t.key),
                                try self.ty_desc(t.value)])
            self.type_defs[name] = def
        } else if t.kind == "optional" {
            let def = swim_fmt("{ %s, SWIM_KIND_OPTIONAL, NULL, %s }",
                               [c_string(key), try self.ty_desc(t.inner)])
            self.type_defs[name] = def
        } else if t.kind == "tuple" {
            var fdefs: [String] = []
            for (i, item) in t.args.enumerated() {
                var label = String(i)
                if i < t.labels.count {
                    label = t.labels[i]
                }
                fdefs.append(swim_fmt("{ %s, %s, 0, 0, 0 }",
                                      [c_string(label), try self.ty_desc(item)]))
            }
            var arr = "NULL"
            if !fdefs.isEmpty {
                arr = self.new_data_name("tupf")
                self.data_defs.append(swim_fmt(
                    "static const SwimFieldDesc %s[] = { %s };",
                    [arr, fdefs.joined(separator: ", ")]))
            }
            let def = swim_fmt(
                "{ %s, SWIM_KIND_TUPLE, NULL, NULL, NULL, NULL, %d, %s }",
                [c_string(key), String(t.args.count), arr])
            self.type_defs[name] = def
        } else if t.kind == "func" {
            let def = swim_fmt("{ %s, SWIM_KIND_CLOSURE }", [c_string(key)])
            self.type_defs[name] = def
        } else if t.kind == "range" {
            let def = swim_fmt("{ %s, SWIM_KIND_RANGE, NULL, %s }",
                               [c_string(key), try self.ty_desc(t.elem)])
            self.type_defs[name] = def
        } else {
            return "&SwimType_Any"
        }
        return "&" + name
    }

    func add_data(_ text: String) -> String {
        let name = self.new_data_name("d")
        self.data_defs.append(swim_fmt(
            "static const SwimType* const %s[] = { %s };", [name, text]))
        return name
    }

    func params_array(_ param_tys: [Ty]) throws -> String {
        if param_tys.isEmpty {
            return "NULL"
        }
        var items: [String] = []
        for t in param_tys {
            items.append(try self.ty_desc(t))
        }
        return self.add_data(items.joined(separator: ", "))
    }

    // ============================================================ collect
    func collect() throws {
        // 1. user type descriptors
        for (_, info) in self.reg.types {
            if info.kind == "protocol" {
                continue
            }
            let cname = "T_" + c_ident(info.name)
            self.user_desc[info.name] = cname
            self.data_names.append(cname)
            self.type_infos.append(info)
        }
        // 2. global slots: top-level vars, then static vars
        for decl in self.module.decls {
            if let v = decl as? VarDecl {
                if self.global_slots[v.name] == nil {
                    self.global_slots[v.name] = self.global_count
                    self.global_count += 1
                }
            }
        }
        for (_, info) in self.reg.types {
            if info.kind == "protocol" {
                continue
            }
            for name in static_var_keys(info) {
                let key = info.name + "." + name
                if self.static_slots[key] == nil {
                    self.static_slots[key] = self.global_count
                    self.global_count += 1
                }
            }
        }
        // 3. type metadata + member jobs
        for info in self.type_infos {
            try self.collect_type(info)
        }
        // 4. extensions
        for (key, ext) in self.reg.extensions {
            try self.collect_extension(key, ext)
        }
        // 5. top-level items
        for item in self.module.top_items {
            if let v = item as? VarDecl {
                self.main_stmts_decls.append(v)
            } else if let f = item as? FuncDecl {
                try self.collect_free_func(f)
            } else if item is Decl {
                continue
            } else if let s = item as? Stmt {
                self.main_stmts.append(s)
            }
        }
        // 6. static var initialisation
        for (_, info) in self.reg.types {
            if info.kind == "protocol" {
                continue
            }
            for (name, sv) in info.static_vars {
                if sv is ComputedProp {
                    continue
                }
                let si = StaticInit()
                si.info = info
                si.name = name
                si.sv = sv
                self.static_inits.append(si)
            }
        }
        if let main_type = self.reg.main_type {
            self.main_type_info = self.reg.types[main_type]
        }
    }

    // ---------------- member collection -------------------------------
    func param_types_of(_ fi: FuncInfo) -> [Ty] {
        var out: [Ty] = []
        for (i, _) in fi.params.enumerated() {
            var ty = UNKNOWN
            if i < fi.param_types.count {
                ty = fi.param_types[i]
            }
            out.append(ty)
        }
        return out
    }

    func job_params(_ fi: FuncInfo) -> [JobParam] {
        let tys = self.param_types_of(fi)
        var out: [JobParam] = []
        for (i, p) in fi.params.enumerated() {
            let jp = JobParam()
            jp.name = p.name
            jp.ty = tys[i]
            jp.label = p.label
            jp.is_inout = is_inout_type(p.ty)
            jp.is_variadic = p.is_variadic
            jp.`default` = p.`default`
            out.append(jp)
        }
        return out
    }

    func make_job(_ kind: String, _ hint: String, _ params: [JobParam],
                  _ body: [Stmt], _ ret_ty: Ty, has_self: Bool = false,
                  self_ty: Ty? = nil, type_info: TypeInfo? = nil,
                  mutating: Bool = false, failable: Bool = false,
                  decl: Decl? = nil, is_init: Bool = false,
                  is_static: Bool = false, is_operator: Bool = false,
                  fixity: String? = nil, op_symbol: String = "",
                  display_name: String = "") -> Job {
        let job = Job()
        job.cname = self.new_cname(hint)
        job.kind = kind
        job.params = params
        job.body = body
        job.ret_ty = ret_ty
        job.has_self = has_self
        job.self_ty = self_ty
        job.type_info = type_info
        job.mutating = mutating
        job.failable = failable
        job.decl = decl
        job.is_init = is_init
        job.is_static = is_static
        job.is_operator = is_operator
        job.fixity = fixity
        job.op_symbol = op_symbol
        job.display_name = display_name.isEmpty ? hint : display_name
        var has_default = false
        for p in job.params {
            if p.`default` != nil {
                has_default = true
            }
        }
        if has_default {
            let djob = Job()
            djob.cname = job.cname + "_def"
            djob.kind = "defaults"
            var dparams: [JobParam] = []
            for p in job.params {
                let q = JobParam()
                q.name = p.name
                q.ty = p.ty
                q.label = p.label
                q.is_inout = p.is_inout
                q.`default` = p.`default`
                dparams.append(q)
            }
            djob.params = dparams
            djob.ret_ty = VOID
            djob.has_self = has_self
            djob.self_ty = self_ty
            djob.type_info = type_info
            job.defaults_cname = djob.cname
            self.jobs.append(djob)
        }
        self.jobs.append(job)
        return job
    }

    func labels_for(_ params: [JobParam]) -> String {
        var out: [String] = []
        for p in params {
            out.append(p.label ?? "_")
        }
        return out.joined(separator: ",")
    }

    func collect_type(_ info: TypeInfo) throws {
        let self_ty = self.self_type(info)
        let env = self.type_env(info)
        // instance methods
        for (name, fis) in info.methods {
            for fi in fis {
                let params = self.job_params(fi)
                let job = self.make_job(
                    "method", name, params, fi.body, fi.ret, has_self: true,
                    self_ty: self_ty, type_info: info,
                    mutating: fi.is_mutating, decl: fi.decl)
                job.owner_name = info.name
                try self.register_method(info, job, name, fi)
            }
        }
        // static methods
        for (name, fis) in info.static_funcs {
            for fi in fis {
                let params = self.job_params(fi)
                let job = self.make_job(
                    "static", name, params, fi.body, fi.ret, type_info: info,
                    decl: fi.decl, is_static: true,
                    is_operator: fi.is_operator,
                    fixity: fi.operator_fixity, op_symbol: fi.name)
                job.owner_name = info.name
                if fi.is_operator {
                    try self.register_operator(job)
                } else {
                    try self.register_static(info, job, name)
                }
            }
        }
        // initializers
        if info.kind != "enum" {
            try self.collect_inits(info, env)
        }
        // computed properties
        for (name, cp) in info.computed {
            try self.collect_computed(info, cp, name)
        }
        // static computed / stored variables
        for (name, sv) in info.static_vars {
            if let cp = sv as? ComputedProp {
                try self.collect_static_computed(info, cp, name)
            } else if let field = sv as? FieldInfo {
                try self.collect_static_stored(info, name, field)
            }
        }
        // observed stored properties
        for f in info.fields {
            if !f.observers.isEmpty {
                try self.collect_observed(info, f, env)
            }
        }
        // subscripts
        for si in info.subscripts {
            try self.collect_subscript(info, si, env)
        }
        // deinitializers (classes only, inherited ones run from the runtime)
        if let decl_deinit = info.`deinit` {
            let job = self.make_job("deinit", "deinit", [], decl_deinit.body,
                                    VOID, has_self: true, self_ty: self_ty,
                                    type_info: info, decl: nil)
            try self.register_deinit(info, job)
        }
        // enum raw values
        if info.kind == "enum" {
            self.collect_enum_raws(info, env)
        }
    }

    func self_type(_ info: TypeInfo) -> Ty {
        if info.is_generic {
            var args: [Ty] = []
            for gp in info.generic_params {
                args.append(Ty.generic(gp.name))
            }
            return Ty.named(info.name, args)
        }
        return Ty.named(info.name)
    }

    func type_env(_ info: TypeInfo) -> [String: Ty] {
        var env: [String: Ty] = [:]
        for gp in info.generic_params {
            env[gp.name] = Ty.generic(gp.name)
        }
        return env
    }

    func collect_free_func(_ decl: FuncDecl) throws {
        var found: FuncInfo? = nil
        for cand in self.reg.global_funcs[decl.name] ?? [] {
            if same_decl(cand.decl, decl) {
                found = cand
                break
            }
        }
        if found == nil {
            return
        }
        let fi = found!
        if !fi.extern_symbol.isEmpty {
            self.collect_extern_func(fi)
            return
        }
        let params = self.job_params(fi)
        let job = self.make_job("func", decl.name, params, fi.body, fi.ret,
                                decl: decl, is_operator: fi.is_operator,
                                fixity: fi.operator_fixity, op_symbol: fi.name)
        if fi.is_operator {
            try self.register_operator(job)
        } else {
            try self.register_global(job)
        }
    }

    func collect_inits(_ info: TypeInfo, _ env: [String: Ty]) throws {
        let self_ty = self.self_type(info)
        if !info.inits.isEmpty {
            for fi in info.inits {
                let params = self.job_params(fi)
                let job = self.make_job(
                    "init", "init", params, fi.body, fi.failable ? BOOL : VOID,
                    has_self: true, self_ty: self_ty, type_info: info,
                    failable: fi.failable, decl: fi.decl, is_init: true)
                try self.register_init(info, job)
            }
        } else {
            // synthesized memberwise initializer for structs, default for classes
            var params: [JobParam] = []
            if info.kind == "struct" {
                for f in info.fields {
                    if f.is_static {
                        continue
                    }
                    let jp = JobParam()
                    jp.name = f.name
                    jp.ty = substitute(f.ty, env)
                    jp.label = f.name
                    jp.`default` = f.`default`
                    params.append(jp)
                }
            }
            let job = self.make_job("init", "new", params, [], VOID,
                                    has_self: true, self_ty: self_ty,
                                    type_info: info, is_init: true)
            job.synth_init = true
            try self.register_init(info, job)
        }
    }

    func collect_computed(_ info: TypeInfo, _ cp: ComputedProp,
                          _ name: String) throws {
        let self_ty = self.self_type(info)
        var getter_body: [Stmt] = []
        var setter_body: [Stmt] = []
        var setter_param = "newValue"
        var has_setter = false
        for acc in cp.accessors {
            if acc.kind == "get" {
                getter_body = acc.body
            } else if acc.kind == "set" {
                has_setter = true
                setter_body = acc.body
                if let p = acc.param {
                    if !p.isEmpty {
                        setter_param = p
                    }
                }
            }
        }
        if cp.is_static {
            let g = self.make_job("prop_get", name, [], getter_body, cp.ty,
                                  has_self: true, type_info: info)
            var s: Job? = nil
            if has_setter {
                let sp = [make_job_param(setter_param, cp.ty, nil)]
                s = self.make_job("prop_set", name, sp, setter_body, VOID,
                                  has_self: true, type_info: info)
            }
            try self.register_static_prop(info, name, g, s)
            return
        }
        let g = self.make_job("prop_get", name, [], getter_body, cp.ty,
                              has_self: true, self_ty: self_ty, type_info: info)
        var setter: Job? = nil
        if has_setter {
            let sp = [make_job_param(setter_param, cp.ty, nil)]
            setter = self.make_job("prop_set", name, sp, setter_body, VOID,
                                   has_self: true, self_ty: self_ty,
                                   type_info: info)
        }
        try self.register_prop(info, name, g, setter)
    }

    func collect_static_computed(_ info: TypeInfo, _ sv: ComputedProp,
                                 _ name: String) throws {
        var getter_body: [Stmt] = []
        var setter_body: [Stmt] = []
        var has_setter = false
        for acc in sv.accessors {
            if acc.kind == "get" {
                getter_body = acc.body
            } else if acc.kind == "set" {
                has_setter = true
                setter_body = acc.body
            }
        }
        let g = self.make_job("prop_get", name, [], getter_body, sv.ty,
                              has_self: true, type_info: info)
        var s: Job? = nil
        if has_setter {
            let sp = [make_job_param("newValue", sv.ty, nil)]
            s = self.make_job("prop_set", name, sp, setter_body, VOID,
                              has_self: true, type_info: info)
        }
        try self.register_static_prop(info, name, g, s)
    }

    func collect_static_stored(_ info: TypeInfo, _ name: String,
                               _ decl: FieldInfo) throws {
        var ty = decl.ty
        // A `FieldInfo` carries no `init` expression; only `default`.
        let literal_default = decl.`default`
        if ty.kind == "unknown" && literal_default != nil {
            ty = self.infer_literal_ty(literal_default!)
        }
        let g = self.make_job("prop_get", name, [], [], ty, has_self: true,
                              type_info: info)
        g.static_slot = self.static_slots[info.name + "." + name] ?? -1
        var s: Job? = nil
        if !decl.is_let {
            s = self.make_job("prop_set", name,
                              [make_job_param("newValue", ty, nil)], [], VOID,
                              has_self: true, type_info: info)
            s!.static_slot = self.static_slots[info.name + "." + name] ?? -1
        }
        try self.register_static_prop(info, name, g, s)
    }

    func collect_observed(_ info: TypeInfo, _ f: FieldInfo,
                          _ env: [String: Ty]) throws {
        var ty = f.ty
        if ty.kind == "unknown" && f.`default` != nil {
            ty = self.infer_literal_ty(f.`default`!)
        }
        let self_ty = self.self_type(info)
        let g = self.make_job("prop_get", f.name, [], [], ty, has_self: true,
                              self_ty: self_ty, type_info: info)
        g.observed_field = f.name
        let s = self.make_job("prop_set", f.name,
                              [make_job_param("newValue", ty, nil)], [], VOID,
                              has_self: true, self_ty: self_ty, type_info: info)
        s.observed_field = f.name
        s.observers = f.observers
        try self.register_prop(info, f.name, g, s)
    }

    func infer_literal_ty(_ expr: Expr) -> Ty {
        if expr is IntLit {
            return INT
        }
        if expr is FloatLit {
            return FLOAT
        }
        if expr is BoolLit {
            return BOOL
        }
        if expr is StringLit {
            return STRING
        }
        return UNKNOWN
    }

    func collect_subscript(_ info: TypeInfo?, _ si: SubscriptInfo,
                           _ env: [String: Ty], self_ty: Ty? = nil,
                           ext_key: String? = nil) throws {
        var self_ty = self_ty
        if self_ty == nil {
            self_ty = info != nil ? self.self_type(info!) : UNKNOWN
        }
        var params: [JobParam] = []
        for (i, p) in si.params.enumerated() {
            var ty = UNKNOWN
            if i < si.param_types.count {
                ty = si.param_types[i]
            }
            let jp = JobParam()
            jp.name = p.name
            jp.ty = ty
            jp.label = p.label
            jp.is_inout = is_inout_type(p.ty)
            jp.is_variadic = p.is_variadic
            params.append(jp)
        }
        var getter_body: [Stmt] = []
        var setter_body: [Stmt] = []
        var has_setter = false
        for acc in si.accessors {
            if acc.kind == "get" {
                getter_body = acc.body
            } else if acc.kind == "set" {
                has_setter = true
                setter_body = acc.body
            }
        }
        let g = self.make_job("sub_get", "sub", params, getter_body, si.ret,
                              has_self: !si.is_static, self_ty: self_ty,
                              type_info: info)
        try self.register_subscript(info, g, "__sub_get", si.is_static, ext_key)
        if has_setter {
            var sp = params
            sp.append(make_job_param("newValue", si.ret, nil))
            let s = self.make_job("sub_set", "sub", sp, setter_body, VOID,
                                  has_self: !si.is_static, self_ty: self_ty,
                                  type_info: info)
            try self.register_subscript(info, s, "__sub_set", si.is_static,
                                        ext_key)
        }
    }

    func collect_enum_raws(_ info: TypeInfo, _ env: [String: Ty]) {
        var running = 0
        var raw_kind = ""
        if let rt = info.raw_type {
            raw_kind = rt.kind
        }
        for enum_case in info.enum_cases {
            if enum_case.has_assoc {
                continue
            }
            if let raw_value = enum_case.raw_value {
                let reg = RawReg()
                reg.info = info
                reg.case_name = enum_case.name
                reg.raw_value = raw_value
                self.raw_regs.append(reg)
                if INT_KINDS.contains(raw_kind) && raw_value.expr != nil {
                    let raw_expr = raw_value.expr!
                    if let lit = raw_expr as? IntLit {
                        let text = lit.text.replacingOccurrences(of: "_",
                                                                 with: "")
                        if let v = Int(text) {
                            running = v
                        }
                    }
                }
                running += 1
            } else if INT_KINDS.contains(raw_kind) {
                let lit = IntLit()
                lit.text = String(running)
                let reg = RawReg()
                reg.info = info
                reg.case_name = enum_case.name
                reg.raw_value = EnumRawValue.from_expr(lit)
                self.raw_regs.append(reg)
                running += 1
            } else if raw_kind == "string" {
                let part = AstStringPart()
                part.kind = "text"
                part.text = enum_case.name
                let lit = StringLit()
                lit.parts = [part]
                let reg = RawReg()
                reg.info = info
                reg.case_name = enum_case.name
                reg.raw_value = EnumRawValue.from_expr(lit)
                self.raw_regs.append(reg)
            }
        }
    }

    // ---------------- extensions --------------------------------------
    func extension_self_ty(_ key: String) -> Ty {
        if let info = self.reg.types[key] {
            return self.self_type(info)
        }
        if key == "String" {
            return STRING
        }
        if key == "Int" {
            return INT
        }
        if key == "Double" {
            return FLOAT
        }
        if key == "Bool" {
            return BOOL
        }
        if key == "Character" {
            return CHAR
        }
        if key == "Array" {
            return Ty.array(Ty.generic("T"))
        }
        if key == "Dictionary" {
            return Ty.dict(Ty.generic("K"), Ty.generic("V"))
        }
        if key == "Set" {
            return Ty.set(Ty.generic("T"))
        }
        return UNKNOWN
    }

    func collect_extension(_ key: String, _ ext: ExtensionInfo) throws {
        if let info = self.reg.types[key] {
            if info.kind == "protocol" {
                var conformers: [TypeInfo] = []
                for (_, ty) in self.reg.types {
                    if ty.kind != "protocol" {
                        if ty.all_conformances().contains(key) {
                            conformers.append(ty)
                        }
                    }
                }
                for target in conformers {
                    try self.collect_extension_members(ext, target, key)
                }
                return
            }
        }
        try self.collect_extension_members(ext, self.reg.types[key], key)
    }

    func collect_extension_members(_ ext: ExtensionInfo, _ info: TypeInfo?,
                                   _ key: String) throws {
        var self_ty = UNKNOWN
        if info == nil {
            self_ty = self.extension_self_ty(key)
        } else {
            self_ty = self.self_type(info!)
        }
        for (name, fis) in ext.methods {
            for fi in fis {
                let params = self.job_params(fi)
                let job = self.make_job("method", name, params, fi.body, fi.ret,
                                        has_self: true, self_ty: self_ty,
                                        type_info: info,
                                        mutating: fi.is_mutating,
                                        decl: fi.decl)
                try self.register_method(info, job, name, fi, ext_key: key)
            }
        }
        for (name, fis) in ext.static_funcs {
            for fi in fis {
                let params = self.job_params(fi)
                let job = self.make_job("static", name, params, fi.body, fi.ret,
                                        type_info: info, is_static: true,
                                        is_operator: fi.is_operator,
                                        fixity: fi.operator_fixity,
                                        op_symbol: fi.name)
                if fi.is_operator {
                    try self.register_operator(job)
                } else {
                    try self.register_static(info, job, name, ext_key: key)
                }
            }
        }
        for (name, cp) in ext.computed {
            var getter_body: [Stmt] = []
            for acc in cp.accessors {
                if acc.kind == "get" {
                    getter_body = acc.body
                }
            }
            let g = self.make_job("prop_get", name, [], getter_body, cp.ty,
                                  has_self: true, self_ty: self_ty,
                                  type_info: info)
            try self.register_prop(info, name, g, nil, ext_key: key)
        }
        for si in ext.subscripts {
            try self.collect_subscript(info, si, [:], self_ty: self_ty,
                                       ext_key: key)
        }
        for fi in ext.inits {
            let params = self.job_params(fi)
            let job = self.make_job("init", "init", params, fi.body,
                                    fi.failable ? BOOL : VOID, has_self: true,
                                    self_ty: self_ty, type_info: info,
                                    failable: fi.failable, decl: fi.decl,
                                    is_init: true)
            try self.register_init(info, job)
        }
    }

    // ============================================================ register
    func target_desc(_ info: TypeInfo?, _ ext_key: String? = nil) -> String {
        if let info = info {
            return "&" + (self.user_desc[info.name] ?? "")
        }
        let key = ext_key ?? ""
        if key == "String" {
            return "&SwimType_String"
        }
        if key == "Int" {
            return "&SwimType_Int"
        }
        if key == "Double" {
            return "&SwimType_Double"
        }
        if key == "Bool" {
            return "&SwimType_Bool"
        }
        if key == "Character" {
            return "&SwimType_Char"
        }
        if key == "Array" {
            return "&SwimType_Array"
        }
        if key == "Dictionary" {
            return "&SwimType_Dict"
        }
        if key == "Set" {
            return "&SwimType_Set"
        }
        return "&SwimType_Any"
    }

    func variadic_index(_ params: [JobParam]) -> Int {
        for (i, p) in params.enumerated() {
            if p.is_variadic {
                return i
            }
        }
        return -1
    }

    func param_tys(_ params: [JobParam]) -> [Ty] {
        var out: [Ty] = []
        for p in params {
            out.append(p.ty)
        }
        return out
    }

    func defaults_ref(_ job: Job) -> String {
        return job.defaults_cname.isEmpty ? "NULL" : job.defaults_cname
    }

    func register_method(_ info: TypeInfo?, _ job: Job, _ name: String,
                         _ fi: FuncInfo, ext_key: String? = nil) throws {
        let target = self.target_desc(info, ext_key)
        let labels = self.labels_for(job.params)
        let arr = try self.params_array(self.param_tys(job.params))
        let mutating = fi.is_mutating ? "1" : "0"
        self.registrations.append(swim_fmt(
            "SwimRegisterMethod(%s, %s, %s, %s, %d, %s, %s, %d, %d, 0, 1);",
            [target, c_string(name), c_string(labels), arr,
             String(job.params.count), job.cname, self.defaults_ref(job),
             String(self.variadic_index(job.params)), mutating]))
    }

    func register_static(_ info: TypeInfo?, _ job: Job, _ name: String,
                         ext_key: String? = nil) throws {
        let target = self.target_desc(info, ext_key)
        let labels = self.labels_for(job.params)
        let arr = try self.params_array(self.param_tys(job.params))
        self.registrations.append(swim_fmt(
            "SwimRegisterMethod(%s, %s, %s, %s, %d, %s, %s, %d, 0, 1, 0);",
            [target, c_string(name), c_string(labels), arr,
             String(job.params.count), job.cname, self.defaults_ref(job),
             String(self.variadic_index(job.params))]))
    }

    func register_global(_ job: Job) throws {
        let labels = self.labels_for(job.params)
        let arr = try self.params_array(self.param_tys(job.params))
        var gname = job.cname
        if job.decl != nil {
            let decl = job.decl!
            if let func_decl = decl as? FuncDecl {
                gname = func_decl.name
            }
        }
        self.registrations.append(swim_fmt(
            "SwimRegisterGlobal(%s, %s, %s, %d, %s, %s, %d);",
            [c_string(gname), c_string(labels), arr,
             String(job.params.count), job.cname, self.defaults_ref(job),
             String(self.variadic_index(job.params))]))
        self.registration_needed = true
    }

    func register_init(_ info: TypeInfo?, _ job: Job) throws {
        let labels = self.labels_for(job.params)
        if let info = info {
            let entry = InitJobEntry()
            entry.labels = labels
            entry.cname = job.cname
            entry.failable = job.failable
            entry.param_tys = self.param_tys(job.params)
            var lst = self.init_jobs[info.name] ?? []
            lst.append(entry)
            self.init_jobs[info.name] = lst
        }
        let target = self.target_desc(info)
        let arr = try self.params_array(self.param_tys(job.params))
        self.registrations.append(swim_fmt(
            "SwimRegisterInit(%s, %s, %s, %d, %s, %s, %d, %d);",
            [target, c_string(labels), arr, String(job.params.count), job.cname,
             self.defaults_ref(job), String(self.variadic_index(job.params)),
             job.failable ? "1" : "0"]))
    }

    func register_operator(_ job: Job) throws {
        let arr = try self.params_array(self.param_tys(job.params))
        self.registrations.append(swim_fmt(
            "SwimRegisterOperator(%s, %s, %s, %d, %s);",
            [c_string(job.fixity ?? "infix"), c_string(job.op_symbol), arr,
             String(job.params.count), job.cname]))
        self.registration_needed = true
    }

    func register_prop(_ info: TypeInfo?, _ name: String, _ getter: Job?,
                       _ setter: Job?, ext_key: String? = nil) throws {
        let target = self.target_desc(info, ext_key)
        let gname = getter != nil ? getter!.cname : "NULL"
        let sname = setter != nil ? setter!.cname : "NULL"
        self.registrations.append(swim_fmt(
            "SwimRegisterProp(%s, %s, %s, %s);",
            [target, c_string(name), gname, sname]))
    }

    func register_static_prop(_ info: TypeInfo?, _ name: String,
                              _ getter: Job?, _ setter: Job?) throws {
        let target = self.target_desc(info)
        let gname = getter != nil ? getter!.cname : "NULL"
        let sname = setter != nil ? setter!.cname : "NULL"
        self.registrations.append(swim_fmt(
            "SwimRegisterStaticProp(%s, %s, %s, %s);",
            [target, c_string(name), gname, sname]))
    }

    func register_deinit(_ info: TypeInfo?, _ job: Job) throws {
        let target = self.target_desc(info)
        self.registrations.append(swim_fmt(
            "SwimRegisterDeinit(%s, %s);", [target, job.cname]))
    }

    func register_subscript(_ info: TypeInfo?, _ job: Job, _ name: String,
                            _ is_static: Bool, _ ext_key: String? = nil) throws {
        let target = self.target_desc(info, ext_key)
        var parts: [String] = []
        for _ in job.params {
            parts.append("_")
        }
        let labels = parts.joined(separator: ",")
        let arr = try self.params_array(self.param_tys(job.params))
        self.registrations.append(swim_fmt(
            "SwimRegisterMethod(%s, %s, %s, %s, %d, %s, %s, %d, 0, %d, %d);",
            [target, c_string(name), c_string(labels), arr,
             String(job.params.count), job.cname, self.defaults_ref(job),
             String(self.variadic_index(job.params)),
             is_static ? "1" : "0", is_static ? "0" : "1"]))
    }

    // ============================================================ emission
    func emit() throws -> String {
        try self.emit_user_types()
        self.emit_registration_function()
        try self.emit_main()
        try self.emit_functions()
        var parts: [String] = []
        parts.append("/* Generated by Swim " + SWIM_VERSION
            + " -- direct C backend. */")
        parts.append("#include \"swimrt.h\"")
        parts.append("")
        for name in self.data_names {
            parts.append("static SwimType " + name + ";")
        }
        parts.append("")
        for line in self.data_defs {
            parts.append(line)
        }
        for (name, definition) in self.type_defs {
            parts.append("static SwimType " + name + " = " + definition + ";")
        }
        parts.append("")
        for proto in self.fn_protos {
            parts.append(proto)
        }
        parts.append("")
        parts.append(self.registration_code)
        parts.append("")
        for fn in self.fn_defs {
            parts.append(fn)
        }
        parts.append("")
        parts.append(self.main_code)
        return parts.joined(separator: "\n") + "\n"
    }

    func emit_user_types() throws {
        for info in self.type_infos {
            let cname = self.user_desc[info.name] ?? ""
            let fields = self.all_fields(info)
            var field_defs: [String] = []
            for fa in fields {
                let f = fa.field
                let fty = fa.ty
                // SwimFieldDesc: name, type, weak, unowned, optional.
                var opt = "0"
                if (f.weak || f.unowned) && fty.is_optional {
                    opt = "1"
                }
                field_defs.append(swim_fmt("{ %s, %s, %d, %d, %d }",
                                           [c_string(f.name),
                                            try self.ty_desc(fty),
                                            f.weak ? "1" : "0",
                                            f.unowned ? "1" : "0", opt]))
            }
            var fields_ref = "NULL"
            if !field_defs.isEmpty {
                let arr_name = self.new_data_name("fields")
                self.data_defs.append(swim_fmt(
                    "static const SwimFieldDesc %s[] = { %s };",
                    [arr_name, field_defs.joined(separator: ", ")]))
                fields_ref = arr_name
            }
            var cases_ref = "NULL"
            if info.kind == "enum" {
                var case_defs: [String] = []
                for enum_case in info.enum_cases {
                    var payload_defs: [String] = []
                    for a in enum_case.assoc {
                        payload_defs.append(swim_fmt(
                            "{ %s, %s, 0, 0, 0 }",
                            [c_string(a.name), try self.ty_desc(a.ty)]))
                    }
                    var payload_ref = "NULL"
                    if !payload_defs.isEmpty {
                        let pname = self.new_data_name("payload")
                        self.data_defs.append(swim_fmt(
                            "static const SwimFieldDesc %s[] = { %s };",
                            [pname, payload_defs.joined(separator: ", ")]))
                        payload_ref = pname
                    }
                    case_defs.append(swim_fmt(
                        "{ %s, %d, %s }",
                        [c_string(enum_case.name),
                         String(enum_case.assoc.count), payload_ref]))
                }
                if !case_defs.isEmpty {
                    let carr = self.new_data_name("cases")
                    self.data_defs.append(swim_fmt(
                        "static const SwimCaseDesc %s[] = { %s };",
                        [carr, case_defs.joined(separator: ", ")]))
                    cases_ref = carr
                }
            }
            var parent = "NULL"
            if info.kind == "class" && info.superclass != nil {
                parent = "&" + (self.user_desc[info.superclass!.name] ?? "")
            }
            var kind = "SWIM_KIND_STRUCT"
            if info.kind == "class" {
                kind = "SWIM_KIND_CLASS"
            } else if info.kind == "enum" {
                kind = "SWIM_KIND_ENUM"
            }
            var case_count = 0
            if info.kind == "enum" {
                case_count = info.enum_cases.count
            }
            self.type_defs[cname] = swim_fmt(
                "{ %s, %s, %s, NULL, NULL, NULL, %d, %s, %d, %s, %d, 0, %d }",
                [c_string(info.name), kind, parent, String(fields.count),
                 fields_ref, String(case_count), cases_ref,
                 info.is_error ? "1" : "0", info.is_generic ? "1" : "0"])
        }
    }

    // Flattened stored fields (base class fields first).
    func all_fields(_ info: TypeInfo) -> [FieldAndTy] {
        var chain: [TypeInfo] = []
        var cur: TypeInfo? = info
        while cur != nil {
            chain.append(cur!)
            cur = cur!.superclass
        }
        var out: [FieldAndTy] = []
        var i = chain.count - 1
        while i >= 0 {
            let t = chain[i]
            var env: [String: Ty] = [:]
            for gp in t.generic_params {
                env[gp.name] = Ty.generic(gp.name)
            }
            for f in t.fields {
                if f.is_static {
                    continue
                }
                var ty = f.ty
                if !env.isEmpty {
                    ty = substitute(f.ty, env)
                }
                if ty.kind == "unknown" && f.`default` != nil {
                    ty = self.infer_literal_ty(f.`default`!)
                }
                let fa = FieldAndTy()
                fa.field = f
                fa.ty = ty
                out.append(fa)
            }
            i -= 1
        }
        return out
    }

    func emit_registration_function() {
        var regs: [String] = []
        var i = self.type_infos.count - 1
        while i >= 0 {
            let info = self.type_infos[i]
            regs.append(swim_fmt("SwimRegisterType(&%s);",
                                 [self.user_desc[info.name] ?? ""]))
            i -= 1
        }
        for r in self.registrations {
            regs.append(r)
        }
        for raw in self.raw_regs {
            var desc = ""
            if let info = raw.info {
                desc = self.user_desc[info.name] ?? ""
            }
            regs.append(swim_fmt("SwimRegisterEnumRaw(&%s, %s, %s);",
                                 [desc, c_string(raw.case_name),
                                  self.raw_value_code(raw.raw_value)]))
        }
        var lines: [String] = []
        for r in regs {
            lines.append("    " + r)
        }
        self.registration_code = "static void __swim_register(void) {\n"
            + lines.joined(separator: "\n") + "\n}"
    }

    func raw_value_code(_ raw: EnumRawValue?) -> String {
        guard let raw = raw else {
            return "SwimNone()"
        }
        if raw.kind == "int" {
            return swim_fmt("SwimInt(%d)", [String(raw.int_value)])
        }
        if raw.kind == "string" {
            return "SwimCStr(" + c_string(raw.string_value) + ")"
        }
        if raw.expr == nil {
            return "SwimNone()"
        }
        let expr = raw.expr!
        if let lit = expr as? IntLit {
            return "SwimInt(" + lit.text.replacingOccurrences(of: "_", with: "")
                + ")"
        }
        if let lit = expr as? StringLit {
            var text = ""
            for part in lit.parts {
                if part.kind == "text" {
                    text += part.text
                }
            }
            return "SwimCStr(" + c_string(text) + ")"
        }
        if let lit = expr as? BoolLit {
            return lit.value ? "SwimBool(1)" : "SwimBool(0)"
        }
        return "SwimNone()"
    }

    func emit_main() throws {
        let ctx = Ctx(self, "main", "main")
        self.ctx = ctx
        ctx.line("SWIM_FRAME_TEMP(__fr);")
        ctx.line("__fr = SwimFrameNew(NULL, 8);")
        ctx.line("SwimProgramStart(argc, argv);")
        ctx.line(swim_fmt("SwimGlobalsInit(%d);", [String(self.global_count)]))
        ctx.line("__swim_register();")
        // static variable initialization (before top-level statements)
        for si in self.static_inits {
            guard let info = si.info, let sv = si.sv else {
                continue
            }
            let idx = self.static_slots[info.name + "." + si.name] ?? -1
            ctx.line("{")
            ctx.push_indent()
            // The "is a VarDecl" branch is unreachable: a
            // static var entry is always a FieldInfo or a ComputedProp.
            var init_expr: Expr? = nil
            var ty = UNKNOWN
            if let field = sv as? FieldInfo {
                init_expr = field.`default`
                ty = field.ty
                if ty.kind == "unknown" && init_expr != nil {
                    ty = self.infer_literal_ty(init_expr!)
                }
            }
            if init_expr != nil {
                var value = try self.gen_expr(init_expr!, nil)
                value = self.coerce_temp(value, ty)
                ctx.line(swim_fmt("SwimGlobalSet(%d, %s);",
                                  [String(idx), value]))
            }
            ctx.pop_indent()
            ctx.line("}")
        }
        // top-level items in source order
        for item in self.module.top_items {
            if let v = item as? VarDecl {
                let mark = ctx.temps.count
                let base = ctx.em.indent
                try self.emit_top_var(v)
                var i = mark
                while i < ctx.temps.count {
                    if ctx.temps[i].depth == base {
                        ctx.line("SwimReleasePtr(&" + ctx.temps[i].name + ");")
                    }
                    i += 1
                }
                while ctx.temps.count > mark {
                    ctx.temps.removeLast()
                }
            } else if item is FuncDecl {
                continue
            } else if item is Decl {
                continue
            } else if let s = item as? Stmt {
                try self.gen_stmt(s)
            }
        }
        if let mti = self.main_type_info {
            ctx.line(swim_fmt("SwimCallStatic(&%s, \"main\", \"\", 0, NULL);",
                              [self.user_desc[mti.name] ?? ""]))
        }
        // Top-level `defer` scopes in `main` are opened outside any block; run
        // them explicitly for MSVC (GCC/Clang's cleanup attribute matches).
        ctx.emit_cleanups(-1)
        ctx.line("return 0;")
        var lines: [String] = []
        for l in ctx.em.lines {
            lines.append(l)
        }
        self.main_code = "int main(int argc, char** argv) {\n"
            + lines.joined(separator: "\n") + "\n}"
    }

    func emit_top_var(_ decl: VarDecl) throws {
        let ctx = self.ctx
        let idx = self.global_slots[decl.name] ?? 0
        let ty = self.resolve_ty(decl.ty)
        if let init_expr = decl.`init` {
            var value = try self.gen_expr(init_expr, nil)
            if ty.kind != "unknown" {
                value = self.coerce_temp(value, ty)
            }
            ctx.line(swim_fmt("SwimGlobalSet(%d, %s);",
                              [String(idx), value]))
        } else if decl.ty != nil {
            if ty.is_optional {
                ctx.line(swim_fmt("SwimGlobalSet(%d, SwimNone());",
                                  [String(idx)]))
            } else {
                ctx.line(swim_fmt("SwimGlobalSet(%d, SwimVoid());",
                                  [String(idx)]))
            }
        }
        self.globals_ty[decl.name] = ty
    }

    // ---------------------------------------------------------- functions
    func emit_functions() throws {
        var i = 0
        while i < self.jobs.count {
            let job = self.jobs[i]
            i += 1
            try self.emit_job(job)
        }
    }

    func emit_job(_ job: Job) throws {
        if job.kind == "defaults" {
            try self.emit_defaults(job)
            return
        }
        let ctx = Ctx(self, job.cname, job.kind, job.parent_ctx, job.ret_ty,
                      job.self_ty, job.type_info, job.is_init, job.failable,
                      job.is_static)
        ctx.proc_name = job.display_name.isEmpty ? "main" : job.display_name
        if job.kind == "closure" && job.parent_ctx != nil {
            let parent = job.parent_ctx!
            ctx.proc_name = parent.proc_name.isEmpty ? "main" : parent.proc_name
            ctx.type_info = parent.type_info
            ctx.has_self = parent.has_self
            ctx.self_ty = parent.self_ty
        }
        self.ctx = ctx
        var offset = 0
        if job.has_self {
            ctx.has_self = true
            ctx.bind("self", VarRef("frame", 0, 0, job.self_ty ?? ANY))
            ctx.nslots = 1
            offset = 1
        }
        for p in job.params {
            let slot = ctx.new_slot()
            let ref = VarRef("frame", slot, 0, p.ty)
            if p.is_inout {
                ref.kind = "inout"
            }
            ctx.bind(p.name, ref)
        }
        // write prologue
        ctx.line("SWIM_FRAME_TEMP(__fr);")
        ctx.line("__fr = SwimFrameNew(up, 8);")
        if job.has_self {
            ctx.line("SwimFrameSetRef(__fr, 0, argv[0]);")
        }
        for (i, p) in job.params.enumerated() {
            let idx = i + offset
            if p.is_inout {
                ctx.line(swim_fmt("SwimFrameSetRef(__fr, %d, argv[%d]);",
                                  [String(offset + i), String(idx)]))
            } else {
                ctx.line(swim_fmt("SwimFrameSet(__fr, %d, argv[%d]);",
                                  [String(offset + i), String(idx)]))
            }
        }
        // special bodies
        if job.static_slot >= 0 {
            if job.kind == "prop_get" {
                ctx.ret_value(swim_fmt("SwimGlobalGet(%d)",
                                       [String(job.static_slot)]))
            } else {
                let ref = ctx.lookup("newValue")
                let value = ref != nil ? self.read_var(ref!) : "NULL"
                ctx.line(swim_fmt("SwimGlobalSet(%d, %s);",
                                  [String(job.static_slot), value]))
                ctx.ret_plain("return SwimVoid();")
            }
            self.append_fn(job, ctx)
            return
        }
        if job.kind == "prop_get" && !job.observed_field.isEmpty {
            ctx.ret_value(swim_fmt(
                "SwimGetFieldRaw(%s, %s)",
                [self.read_self(), c_string(job.observed_field)]))
        } else if job.kind == "prop_set" && !job.observed_field.isEmpty {
            try self.gen_observed_setter(job, ctx)
        } else if job.kind == "init" && job.synth_init {
            try self.gen_synth_init(job, ctx)
        } else {
            if job.is_init {
                if let ti = job.type_info {
                    for fa in self.all_fields(ti) {
                        if fa.field.`default` == nil {
                            continue
                        }
                        var val = try self.gen_expr(fa.field.`default`!, nil)
                        val = self.coerce_temp(val, fa.ty)
                        ctx.line(swim_fmt("SwimInitField(%s, %s, %s);",
                            [self.read_self(), c_string(fa.field.name), val]))
                    }
                }
            }
            let body = job.body
            var implicit = false
            if !job.ret_ty.is_void && body.count == 1
                && !job.closure_has_return {
                if let es = body[0] as? ExprStmt {
                    if let expr = es.expr {
                        if !(expr is AssignExpr) {
                            implicit = true
                        }
                    }
                }
            }
            if implicit {
                let es = body[0] as! ExprStmt
                var value = try self.gen_expr(es.expr!, nil)
                value = self.coerce_temp(value, job.ret_ty)
                ctx.ret_value(value)
            } else {
                try self.gen_stmts(body, ctx)
                if job.is_init && job.failable {
                    ctx.ret_plain("return SwimBool(true);")
                } else {
                    ctx.ret_plain("return SwimVoid();")
                }
            }
        }
        self.append_fn(job, ctx)
    }

    func append_fn(_ job: Job, _ ctx: Ctx) {
        var lines: [String] = []
        for l in ctx.em.lines {
            lines.append(l)
        }
        let text = "static SwimValue " + job.cname
            + "(SwimFrame* up, int argc, SwimValue* argv) {\n"
            + lines.joined(separator: "\n") + "\n}"
        self.fn_protos.append("static SwimValue " + job.cname
            + "(SwimFrame* up, int argc, SwimValue* argv);")
        self.fn_defs.append(text)
    }

    func emit_defaults(_ job: Job) throws {
        let ctx = Ctx(self, job.cname, "defaults", nil, VOID, nil, job.type_info,
                      false, false, false)
        self.ctx = ctx
        ctx.line("SWIM_FRAME_TEMP(__fr);")
        ctx.line("__fr = SwimFrameNew(up, 8);")
        for (i, p) in job.params.enumerated() {
            ctx.bind(p.name, VarRef("frame", i, 0, p.ty))
            ctx.line(swim_fmt("if (provided[%d] >= 0) {", [String(i)]))
            ctx.push_indent()
            ctx.line(swim_fmt("SwimFrameSet(__fr, %d, argv[provided[%d]]);",
                              [String(i), String(i)]))
            ctx.pop_indent()
            ctx.line("} else {")
            ctx.push_indent()
            if p.`default` != nil {
                // The default value has the parameter's type: an enum case
                // written as a shorthand (``alignment: .center``) needs it to
                // pick the right enum.
                var val = try self.gen_expr(p.`default`!, p.ty)
                val = self.coerce_temp(val, p.ty)
                ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                                  [String(i), val]))
            } else {
                ctx.line(swim_fmt("SwimFrameSet(__fr, %d, SwimNone());",
                                  [String(i)]))
            }
            ctx.pop_indent()
            ctx.line("}")
            ctx.line(swim_fmt("out[%d] = SwimRetainResult(SwimFrameGet(__fr, %d));",
                              [String(i), String(i)]))
        }
        ctx.emit_cleanups(-1)
        var lines: [String] = []
        for l in ctx.em.lines {
            lines.append(l)
        }
        let text = "static void " + job.cname
            + "(SwimFrame* up, int argc, SwimValue* argv, const int* provided, SwimValue* out) {\n"
            + lines.joined(separator: "\n") + "\n}"
        self.fn_protos.append("static void " + job.cname
            + "(SwimFrame* up, int argc, SwimValue* argv, const int* provided, SwimValue* out);")
        self.fn_defs.append(text)
    }

    func gen_synth_init(_ job: Job, _ ctx: Ctx) throws {
        guard let info = job.type_info else {
            return
        }
        let fields = self.all_fields(info)
        let memberwise = info.kind == "struct" && info.inits.isEmpty
        for fa in fields {
            var value: String? = nil
            if memberwise {
                for p in job.params {
                    if p.name == fa.field.name {
                        let ref = ctx.lookup(p.name)
                        if ref != nil {
                            value = self.read_var(ref!)
                        }
                        break
                    }
                }
            }
            if value == nil {
                if fa.field.`default` == nil {
                    continue
                }
                value = try self.gen_expr(fa.field.`default`!, fa.ty)
            }
            let coerced = self.coerce_temp(value!, fa.ty)
            ctx.line(swim_fmt("SwimInitField(%s, %s, %s);",
                              [self.read_self(), c_string(fa.field.name),
                               coerced]))
        }
        ctx.ret_plain("return SwimVoid();")
    }

    func gen_observed_setter(_ job: Job, _ ctx: Ctx) throws {
        let fname = job.observed_field
        var fty = UNKNOWN
        if !job.params.isEmpty {
            fty = job.params[0].ty
        }
        var old_slot = ctx.new_slot()
        if old_slot == 1 {
            old_slot = ctx.new_slot()
        }
        ctx.line(swim_fmt("SwimFrameSet(__fr, %d, SwimGetFieldRaw(%s, %s));",
                          [String(old_slot), self.read_self(),
                           c_string(fname)]))
        ctx.bind("oldValue", VarRef("frame", old_slot, 0, fty))
        var setter_name = "newValue"
        if !job.params.isEmpty {
            setter_name = job.params[0].name
        }
        let slot = 1
        if slot >= ctx.nslots {
            ctx.nslots = slot + 1
        }
        ctx.bind("newValue", VarRef("frame", slot, 0, fty))
        ctx.bind(setter_name, VarRef("frame", slot, 0, fty))
        for acc in job.observers {
            if acc.kind == "willSet" {
                if let p = acc.param {
                    if !p.isEmpty {
                        ctx.bind(p, VarRef("frame", slot, 0, fty))
                    }
                }
                try self.gen_stmts(acc.body, ctx)
            }
        }
        let new_ref = ctx.lookup("newValue")
        let cname = new_ref != nil ? self.read_var(new_ref!) : "NULL"
        ctx.line(swim_fmt("SwimInitField(%s, %s, %s);",
                          [self.read_self(), c_string(fname), cname]))
        for acc in job.observers {
            if acc.kind == "didSet" {
                if let p = acc.param {
                    if !p.isEmpty {
                        ctx.bind(p, VarRef("frame", old_slot, 0, fty))
                    }
                }
                try self.gen_stmts(acc.body, ctx)
            }
        }
        ctx.ret_plain("return SwimVoid();")
    }

    // ---------------------------------------------------------- statements
    func gen_stmts(_ stmts: [Stmt], _ ctx: Ctx) throws {
        self.ctx = ctx
        ctx.push_scope()
        var has_defer = false
        for s in stmts {
            if s is DeferStmt {
                has_defer = true
            }
        }
        var scope_name: String? = nil
        if has_defer {
            scope_name = ctx.new_label("__d")
            ctx.line("SWIM_DEFFERRUN(" + scope_name! + ");")
            ctx.line("SwimDeferBegin(&" + scope_name! + ");")
            ctx.push_cleanup(scope_name!, CLEANUP_SCOPE)
        }
        // The parser wraps declaration statements that appear inside a block
        // (local `func`s) in `DeclStmt` because block bodies are `[Stmt]`;
        // unwrap them here so emission sees the FuncDecl directly.
        for stmt in stmts {
            if let ds = stmt as? DeclStmt {
                if let f = ds.decl as? FuncDecl {
                    try self.gen_local_func(f)
                }
            }
        }
        for stmt in stmts {
            if let ds = stmt as? DeclStmt {
                if ds.decl is FuncDecl {
                    continue
                }
                try self.gen_stmt(stmt)
                continue
            }
            if stmt is FuncDecl {
                continue
            }
            try self.gen_stmt(stmt)
        }
        if scope_name != nil {
            // Normal scope exit: GCC/Clang run the cleanup attribute here,
            // MSVC needs the explicit call (a no-op on GCC/Clang).
            ctx.line("SWIM_SCOPE_CLEANUP(" + scope_name! + ");")
            ctx.pop_cleanup()
        }
        ctx.pop_scope()
    }

    func gen_block(_ stmts: [Stmt], _ ctx: Ctx) throws {
        ctx.line("{")
        ctx.push_indent()
        try self.gen_stmts(stmts, ctx)
        ctx.pop_indent()
        ctx.line("}")
    }

    func gen_stmt(_ stmt: Stmt) throws {
        let ctx = self.ctx
        let mark = ctx.temps.count
        let base = ctx.em.indent
        try self.gen_stmt_inner(stmt)
        var block_scoped = false
        if stmt is WhileStmt || stmt is RepeatStmt || stmt is ForStmt
            || stmt is SwitchStmt || stmt is DoStmt || stmt is LabeledStmt {
            block_scoped = true
        }
        var terminates = false
        if stmt is ReturnStmt || stmt is BreakStmt || stmt is ContinueStmt
            || stmt is ThrowStmt {
            terminates = true
        }
        if !block_scoped && !terminates {
            var i = mark
            while i < ctx.temps.count {
                if ctx.temps[i].depth == base {
                    ctx.line("SwimReleasePtr(&" + ctx.temps[i].name + ");")
                }
                i += 1
            }
        }
        while ctx.temps.count > mark {
            ctx.temps.removeLast()
        }
    }

    func gen_stmt_inner(_ stmt: Stmt) throws {
        let ctx = self.ctx
        if let s = stmt as? VarStmt {
            try self.gen_var_stmt(s)
        } else if let s = stmt as? ExprStmt {
            if let expr = s.expr {
                if let asg = expr as? AssignExpr {
                    try self.gen_assign(asg.target!, asg.op, asg.value!)
                } else {
                    _ = try self.gen_expr(expr, nil)
                }
            }
        } else if let s = stmt as? IfStmt {
            try self.gen_if(s)
        } else if let s = stmt as? GuardStmt {
            try self.gen_guard(s)
        } else if let s = stmt as? WhileStmt {
            try self.gen_while(s, nil)
        } else if let s = stmt as? RepeatStmt {
            try self.gen_repeat(s, nil)
        } else if let s = stmt as? ForStmt {
            try self.gen_for(s, nil)
        } else if let s = stmt as? SwitchStmt {
            try self.gen_switch(s, nil)
        } else if let s = stmt as? ReturnStmt {
            try self.gen_return(s)
        } else if let s = stmt as? BreakStmt {
            try self.gen_break(s)
        } else if let s = stmt as? ContinueStmt {
            try self.gen_continue(s)
        } else if let s = stmt as? ThrowStmt {
            let val = try self.gen_expr(s.expr!, nil)
            ctx.line("SwimThrow(" + val + ");")
        } else if let s = stmt as? DoStmt {
            try self.gen_do(s)
        } else if let s = stmt as? DeferStmt {
            try self.gen_defer(s)
        } else if let s = stmt as? LabeledStmt {
            try self.gen_stmt_labeled(s)
        } else if stmt is FallthroughStmt {
            // handled by gen_case_body
        } else if stmt is FuncDecl || stmt is VarDecl || stmt is ImportDecl {
            // nothing to emit
        } else if let ds = stmt as? DeclStmt {
            // Local declarations: functions are emitted by `gen_stmts`,
            // type/variable declarations have no run-time emission.
            if let f = ds.decl as? FuncDecl {
                let _ = f
            }
        } else {
            try self.error(swim_fmt("unsupported statement: %r",
                                    [type_name_of(stmt)]), stmt)
        }
    }

    func declare_var(_ name: String, _ ty: Ty, _ node: Node) -> VarRef {
        let ctx = self.ctx
        if ctx.is_main && ctx.block_depth == 0 && self.global_slots[name] != nil {
            let ref = VarRef("global", self.global_slots[name]!, 0, ty)
            ctx.bind(name, ref)
            return ref
        }
        let slot = ctx.slot_for_node(node)
        let ref = VarRef("frame", slot, 0, ty)
        ctx.bind(name, ref)
        return ref
    }

    // Declare a var keyed by the node id and the element index.
    func declare_var_at(_ name: String, _ ty: Ty, _ node: Node,
                        _ i: Int) -> VarRef {
        let ctx = self.ctx
        if ctx.is_main && ctx.block_depth == 0 && self.global_slots[name] != nil {
            let ref = VarRef("global", self.global_slots[name]!, 0, ty)
            ctx.bind(name, ref)
            return ref
        }
        let slot = ctx.slot_for_node_at(node, i)
        let ref = VarRef("frame", slot, 0, ty)
        ctx.bind(name, ref)
        return ref
    }

    func store_var(_ ref: VarRef, _ value: String) {
        let ctx = self.ctx
        if ref.kind == "global" {
            ctx.line(swim_fmt("SwimGlobalSet(%d, %s);", [String(ref.slot), value]))
        } else if ref.kind == "inout" {
            var cell = swim_fmt("SwimFrameGet(__fr, %d)", [String(ref.slot)])
            if ref.depth != 0 {
                cell = swim_fmt("SwimFrameGet(SwimFrameUp(__fr, %d), %d)",
                                [String(ref.depth), String(ref.slot)])
            }
            ctx.line(swim_fmt("SwimFrameSet((SwimFrame*)%s, 0, %s);",
                              [cell, value]))
        } else if ref.kind == "static" {
            var desc = ""
            if let ti = ref.type_info {
                desc = self.user_desc[ti.name] ?? ""
            }
            ctx.line(swim_fmt("SwimSetStatic(&%s, %s, %s);",
                              [desc, c_string(ref.decl_name), value]))
        } else {
            var frame = "__fr"
            if ref.depth != 0 {
                frame = swim_fmt("SwimFrameUp(__fr, %d)", [String(ref.depth)])
            }
            ctx.line(swim_fmt("SwimFrameSet(%s, %d, %s);",
                              [frame, String(ref.slot), value]))
        }
    }

    func read_var(_ ref: VarRef) -> String {
        if ref.kind == "global" {
            return swim_fmt("SwimGlobalGet(%d)", [String(ref.slot)])
        }
        if ref.kind == "temp" {
            return ref.cname
        }
        if ref.kind == "static" {
            var desc = ""
            if let ti = ref.type_info {
                desc = self.user_desc[ti.name] ?? ""
            }
            return swim_fmt("SwimGetStatic(&%s, %s)",
                            [desc, c_string(ref.decl_name)])
        }
        if ref.kind == "inout" {
            var cell = swim_fmt("SwimFrameGet(__fr, %d)", [String(ref.slot)])
            if ref.depth != 0 {
                cell = swim_fmt("SwimFrameGet(SwimFrameUp(__fr, %d), %d)",
                                [String(ref.depth), String(ref.slot)])
            }
            return "SwimFrameGet((SwimFrame*)" + cell + ", 0)"
        }
        if ref.depth == 0 {
            return swim_fmt("SwimFrameGet(__fr, %d)", [String(ref.slot)])
        }
        return swim_fmt("SwimFrameGet(SwimFrameUp(__fr, %d), %d)",
                        [String(ref.depth), String(ref.slot)])
    }

    func lookup_var(_ name: String) -> VarRef? {
        let ctx = self.ctx
        var depth = 0
        var cur: Ctx? = ctx
        while cur != nil {
            let ref = cur!.lookup(name)
            if ref != nil {
                if ref!.kind == "frame" {
                    return VarRef("frame", ref!.slot, ref!.depth + depth, ref!.ty)
                }
                return ref
            }
            cur = cur!.parent
            depth += 1
        }
        return nil
    }

    func lookup_global(_ name: String) -> VarRef? {
        if let slot = self.global_slots[name] {
            let ty = self.globals_ty[name] ?? UNKNOWN
            return VarRef("global", slot, 0, ty)
        }
        return nil
    }

    func gen_var_stmt(_ stmt: VarStmt) throws {
        let ctx = self.ctx
        if !stmt.names.isEmpty {
            let val = try self.gen_expr(stmt.`init`!, nil)
            for (i, name) in stmt.names.enumerated() {
                if name == "_" {
                    continue
                }
                let elem = ctx.new_temp()
                ctx.line(swim_fmt("%s = SwimTupleGet(%s, %d);",
                                  [elem, val, String(i)]))
                let ref = self.declare_var_at(name, UNKNOWN, stmt, i)
                self.store_var(ref, elem)
            }
            return
        }
        if stmt.name == "_" {
            _ = try self.gen_expr(stmt.`init`!, nil)
            return
        }
        var ty = UNKNOWN
        if stmt.ty != nil {
            ty = self.resolve_ty(stmt.ty)
        }
        if stmt.`init` == nil {
            let value = ty.is_optional ? "SwimNone()" : "SwimVoid()"
            let ref = self.declare_var(stmt.name, ty, stmt)
            self.store_var(ref, value)
            return
        }
        var value = try self.gen_expr(stmt.`init`!, ty)
        if ty.kind != "unknown" && ty.kind != "any" && ty.kind != "generic" {
            value = self.coerce_temp(value, ty)
        }
        let ref = self.declare_var(stmt.name, ty, stmt)
        self.store_var(ref, value)
    }

    // ------------------------------------------------------------ control
    func gen_if(_ stmt: IfStmt) throws {
        let ctx = self.ctx
        let success = CondAction("block", stmt.then_body, "")
        var fail = CondAction()
        if !stmt.else_body.isEmpty {
            fail = CondAction("block", stmt.else_body, "")
        }
        try self.emit_cond_chain(stmt.conditions, success, fail)
    }

    func gen_guard(_ stmt: GuardStmt) throws {
        let ctx = self.ctx
        for cond in stmt.conditions {
            if let ce = cond as? CondExpr {
                let val = try self.gen_expr(ce.expr!, nil)
                ctx.line("if (!SwimTruthy(" + val + ")) {")
                ctx.push_indent()
                try self.gen_block(stmt.else_body, ctx)
                ctx.pop_indent()
                ctx.line("}")
            } else if let cb = cond as? CondBinding {
                let val = try self.gen_expr(cb.expr!, nil)
                ctx.line("if (!SwimIsSome(" + val + ")) {")
                ctx.push_indent()
                try self.gen_block(stmt.else_body, ctx)
                ctx.pop_indent()
                ctx.line("}")
                let slot = ctx.slot_for_node(cond)
                ctx.line(swim_fmt(
                    "SwimFrameSet(__fr, %d, SwimOptionalGet(%s));",
                    [String(slot), val]))
                if cb.name != "_" {
                    ctx.bind(cb.name, VarRef("frame", slot, 0, UNKNOWN))
                }
            } else if let cc = cond as? CaseCond {
                let subj = try self.gen_expr(cc.expr!, nil)
                let pc = try self.pattern_condition(cc.pattern!, subj)
                ctx.line("if (!(" + pc.code + ")) {")
                ctx.push_indent()
                try self.gen_block(stmt.else_body, ctx)
                ctx.pop_indent()
                ctx.line("}")
                for b in pc.bindings {
                    ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                        [String(b.slot),
                         self.binding_expr(cc.pattern!, b.name, subj)]))
                    ctx.bind(b.name, VarRef("frame", b.slot, 0, UNKNOWN))
                }
            } else {
                try self.error("unsupported guard condition", cond)
            }
        }
    }

    func run_cond_action(_ action: CondAction) throws {
        if action.kind == "block" {
            try self.gen_block(action.body, self.ctx)
        } else if action.kind == "emit" {
            self.ctx.line(action.text)
        } else if action.kind == "block_emit" {
            try self.gen_block(action.body, self.ctx)
            self.ctx.line(action.text)
        }
    }

    func emit_cond_chain(_ conds: [Node], _ on_success: CondAction,
                         _ on_fail: CondAction) throws {
        let ctx = self.ctx
        if conds.isEmpty {
            try self.run_cond_action(on_success)
            return
        }
        let cond = conds[0]
        var rest: [Node] = []
        var ri = 1
        while ri < conds.count {
            rest.append(conds[ri])
            ri += 1
        }
        if let ce = cond as? CondExpr {
            let val = try self.gen_expr(ce.expr!, nil)
            ctx.line("if (SwimTruthy(" + val + ")) {")
            ctx.push_indent()
            try self.emit_cond_chain(rest, on_success, on_fail)
            ctx.pop_indent()
            ctx.line("} else {")
            ctx.push_indent()
            try self.run_cond_action(on_fail)
            ctx.pop_indent()
            ctx.line("}")
            return
        }
        if let cb = cond as? CondBinding {
            let val = try self.gen_expr(cb.expr!, nil)
            ctx.line("if (SwimIsSome(" + val + ")) {")
            ctx.push_indent()
            ctx.push_scope()
            let slot = ctx.slot_for_node(cond)
            if cb.name != "_" {
                ctx.bind(cb.name, VarRef("frame", slot, 0, UNKNOWN))
            }
            ctx.line(swim_fmt(
                "SwimFrameSet(__fr, %d, SwimOptionalGet(%s));",
                [String(slot), val]))
            try self.emit_cond_chain(rest, on_success, on_fail)
            ctx.pop_scope()
            ctx.pop_indent()
            ctx.line("} else {")
            ctx.push_indent()
            try self.run_cond_action(on_fail)
            ctx.pop_indent()
            ctx.line("}")
            return
        }
        if let cc = cond as? CaseCond {
            try self.emit_case_condition(cc, rest, on_success, on_fail)
            return
        }
        try self.error("unsupported condition", cond)
    }

    func emit_case_condition(_ cond: CaseCond, _ rest: [Node],
                             _ on_success: CondAction,
                             _ on_fail: CondAction) throws {
        let ctx = self.ctx
        let subj = try self.gen_expr(cond.expr!, nil)
        let pc = try self.pattern_condition(cond.pattern!, subj)
        ctx.push_scope()
        for b in pc.bindings {
            ctx.bind(b.name, VarRef("frame", b.slot, 0, UNKNOWN))
        }
        ctx.line("if (" + pc.code + ") {")
        ctx.push_indent()
        for b in pc.bindings {
            ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                [String(b.slot),
                 self.binding_expr(cond.pattern!, b.name, subj)]))
        }
        try self.emit_cond_chain(rest, on_success, on_fail)
        ctx.pop_indent()
        ctx.line("} else {")
        ctx.push_indent()
        try self.run_cond_action(on_fail)
        ctx.pop_indent()
        ctx.line("}")
        ctx.pop_scope()
    }

    func binding_expr(_ pattern: Pattern, _ name: String,
                      _ subj: String) -> String {
        if let bp = pattern as? BindingPattern {
            if bp.optional_unwrap {
                return "SwimOptionalGet(" + subj + ")"
            }
            return subj
        }
        if let ecp = pattern as? EnumCasePattern {
            for (i, b) in ecp.bindings.enumerated() {
                var bname = ""
                if let n = b.name {
                    bname = n
                }
                if bname == name {
                    return swim_fmt("SwimEnumPayload(%s, %s, %d)",
                                    [subj,
                                     c_string(self.case_leaf(ecp.case_name)),
                                     String(i)])
                }
            }
        }
        return subj
    }

    func pattern_condition(_ pattern: Pattern,
                           _ subj: String) throws -> PatternCond {
        let ctx = self.ctx
        let out = PatternCond()
        if pattern is WildcardPattern {
            out.code = "1"
            return out
        }
        if let lp = pattern as? LiteralPattern {
            let val = try self.gen_expr(lp.expr!, nil)
            out.code = "SwimTruthy(SwimEqualsValue(" + subj + ", " + val + "))"
            return out
        }
        if let rp = pattern as? RangePattern {
            let lo = try self.gen_expr(rp.low!, nil)
            let hi = try self.gen_expr(rp.high!, nil)
            let cmp_lo = "SwimCompareValues(" + subj + ", " + lo + ") >= 0"
            var cmp_hi = "SwimCompareValues(%s, %s) < 0"
            if rp.closed {
                cmp_hi = "SwimCompareValues(%s, %s) <= 0"
            }
            out.code = "(" + cmp_lo + " && "
                + swim_fmt(cmp_hi, [subj, hi]) + ")"
            return out
        }
        if let ip = pattern as? IsPattern {
            let ty = self.resolve_ty(ip.ty)
            out.code = "SwimTruthy(SwimCast(" + subj + ", "
                + (try self.ty_desc(ty)) + ", 0))"
            return out
        }
        if let bp = pattern as? BindingPattern {
            if bp.name != "_" {
                let slot = ctx.new_slot()
                let b = BindingSlot()
                b.name = bp.name
                b.slot = slot
                out.bindings.append(b)
            }
            if bp.optional_unwrap {
                out.code = "SwimIsSome(" + subj + ")"
                return out
            }
            out.code = "1"
            return out
        }
        if let ecp = pattern as? EnumCasePattern {
            var cond = "SwimTruthy(SwimEnumIs(" + subj + ", "
                + c_string(self.case_leaf(ecp.case_name)) + "))"
            for b in ecp.bindings {
                if let bname = b.name {
                    if !bname.isEmpty && bname != "_" {
                        let slot = ctx.new_slot()
                        let bs = BindingSlot()
                        bs.name = bname
                        bs.slot = slot
                        out.bindings.append(bs)
                    }
                }
            }
            if ecp.optional_unwrap {
                cond = "(" + cond + " && SwimIsSome(" + subj + "))"
            }
            out.code = cond
            return out
        }
        out.code = "1"
        return out
    }

    func gen_while(_ stmt: WhileStmt, _ label: String?) throws {
        let ctx = self.ctx
        let brk = ctx.new_label("__brk")
        let cont = ctx.new_label("__cont")
        let bt = BreakTarget()
        bt.brk = brk
        bt.cont = cont
        bt.label = label
        ctx.breaks.append(bt)
        ctx.line("for (;;) {")
        ctx.push_indent()
        let success = CondAction("block_emit", stmt.body, cont + ": ;")
        let fail = CondAction("emit", [], "break;")
        try self.emit_cond_chain(stmt.conditions, success, fail)
        ctx.pop_indent()
        ctx.line("}")
        ctx.line(brk + ": ;")
        if !ctx.breaks.isEmpty {
            ctx.breaks.removeLast()
        }
    }

    func gen_repeat(_ stmt: RepeatStmt, _ label: String?) throws {
        let ctx = self.ctx
        let brk = ctx.new_label("__brk")
        let cont = ctx.new_label("__cont")
        let bt = BreakTarget()
        bt.brk = brk
        bt.cont = cont
        bt.label = label
        ctx.breaks.append(bt)
        ctx.line("for (;;) {")
        ctx.push_indent()
        try self.gen_block(stmt.body, ctx)
        ctx.line(cont + ": ;")
        let cond = try self.gen_expr(stmt.condition!, nil)
        ctx.line("if (!SwimTruthy(" + cond + ")) break;")
        ctx.pop_indent()
        ctx.line("}")
        ctx.line(brk + ": ;")
        if !ctx.breaks.isEmpty {
            ctx.breaks.removeLast()
        }
    }

    func gen_for(_ stmt: ForStmt, _ label: String?) throws {
        let ctx = self.ctx
        let brk = ctx.new_label("__brk")
        let cont = ctx.new_label("__cont")
        ctx.line("{")
        ctx.push_indent()
        ctx.push_scope()
        let seq = try self.gen_expr(stmt.iterable!, nil)
        let it = ctx.new_label("__it")
        ctx.line("SWIM_ITER_TEMP(" + it + ");")
        ctx.line(it + " = SwimIterate(" + seq + ");")
        ctx.iter_names.append(it)
        ctx.iter_depths.append(ctx.breaks.count)
        let elem = ctx.new_temp()
        ctx.line("while (SwimIterNext(" + it + ", &" + elem + ")) {")
        ctx.push_indent()
        let bt = BreakTarget()
        bt.brk = brk
        bt.cont = cont
        bt.label = label
        ctx.breaks.append(bt)
        let names = stmt.names
        var slots: [Int] = []
        for (i, name) in names.enumerated() {
            let slot = ctx.slot_for_node_at(stmt, i)
            slots.append(slot)
            if name != "_" {
                ctx.bind(name, VarRef("frame", slot, 0, UNKNOWN))
            }
        }
        if names.count == 1 {
            ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                              [String(slots[0]), elem]))
        } else {
            for (i, slot) in slots.enumerated() {
                ctx.line(swim_fmt(
                    "SwimFrameSet(__fr, %d, SwimTupleGet(%s, %d));",
                    [String(slot), elem, String(i)]))
            }
        }
        if stmt.pattern != nil {
            let pc = try self.pattern_condition(stmt.pattern!, elem)
            for b in pc.bindings {
                ctx.bind(b.name, VarRef("frame", b.slot, 0, UNKNOWN))
            }
            ctx.line("if (" + pc.code + ") {")
            ctx.push_indent()
            for b in pc.bindings {
                ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                    [String(b.slot),
                     self.binding_expr(stmt.pattern!, b.name, elem)]))
            }
            if stmt.where_cond != nil {
                let cond = try self.gen_expr(stmt.where_cond!, nil)
                ctx.line("if (SwimTruthy(" + cond + ")) {")
                ctx.push_indent()
                try self.gen_block(stmt.body, ctx)
                ctx.pop_indent()
                ctx.line("}")
            } else {
                try self.gen_block(stmt.body, ctx)
            }
            ctx.pop_indent()
            ctx.line("}")
        } else if stmt.where_cond != nil {
            let cond = try self.gen_expr(stmt.where_cond!, nil)
            ctx.line("if (SwimTruthy(" + cond + ")) {")
            ctx.push_indent()
            try self.gen_block(stmt.body, ctx)
            ctx.pop_indent()
            ctx.line("}")
        } else {
            try self.gen_block(stmt.body, ctx)
        }
        ctx.line(cont + ": ;")
        ctx.pop_indent()
        ctx.line("}")
        if !ctx.breaks.isEmpty {
            ctx.breaks.removeLast()
        }
        ctx.pop_scope()
        ctx.pop_indent()
        ctx.line(brk + ": ;")
        ctx.line("SWIM_ITER_CLEANUP(" + it + ");")
        if !ctx.iter_names.isEmpty {
            ctx.iter_names.removeLast()
            ctx.iter_depths.removeLast()
        }
        ctx.line("}")
    }

    func gen_return(_ stmt: ReturnStmt) throws {
        let ctx = self.ctx
        if ctx.failable && stmt.expr is NilLit {
            ctx.ret_plain("return SwimBool(false);")
            return
        }
        if ctx.failable && stmt.expr == nil {
            ctx.ret_plain("return SwimBool(true);")
            return
        }
        if stmt.expr == nil {
            ctx.ret_plain("return SwimVoid();")
            return
        }
        var value = try self.gen_expr(stmt.expr!, ctx.ret_ty)
        let ret = ctx.ret_ty
        if !ret.is_void && !ctx.failable {
            value = self.coerce_temp(value, ret)
        }
        ctx.ret_value(value)
    }

    func gen_break(_ stmt: BreakStmt) throws {
        let ctx = self.ctx
        var i = ctx.breaks.count - 1
        while i >= 0 {
            let bt = ctx.breaks[i]
            if stmt.label == nil || bt.label == stmt.label {
                ctx.emit_iter_cleanups(i, true)
                ctx.emit_cleanups(i)
                ctx.line("goto " + bt.brk + ";")
                return
            }
            i -= 1
        }
        try self.error("'break' outside of a loop or switch", stmt)
    }

    func gen_continue(_ stmt: ContinueStmt) throws {
        let ctx = self.ctx
        var i = ctx.breaks.count - 1
        while i >= 0 {
            let bt = ctx.breaks[i]
            if bt.cont != nil {
                if stmt.label == nil || bt.label == stmt.label {
                    ctx.emit_iter_cleanups(i, false)
                    ctx.emit_cleanups(i)
                    ctx.line("goto " + bt.cont! + ";")
                    return
                }
            }
            i -= 1
        }
        try self.error("'continue' outside of a loop", stmt)
    }

    func gen_stmt_labeled(_ stmt: LabeledStmt) throws {
        let inner = stmt.stmt!
        if let s = inner as? WhileStmt {
            try self.gen_while(s, stmt.label)
        } else if let s = inner as? RepeatStmt {
            try self.gen_repeat(s, stmt.label)
        } else if let s = inner as? ForStmt {
            try self.gen_for(s, stmt.label)
        } else if let s = inner as? SwitchStmt {
            try self.gen_switch(s, stmt.label)
        } else {
            try self.gen_stmt(inner)
        }
    }

    func gen_defer(_ stmt: DeferStmt) throws {
        let ctx = self.ctx
        let job = try self.make_closure_job(stmt.body, [], VOID, stmt,
                                            implicit: false)
        var scope = ctx.current_defer_scope()
        if scope.isEmpty {
            scope = ctx.new_label("__d")
            ctx.line("SWIM_DEFFERRUN(" + scope + ");")
            ctx.line("SwimDeferBegin(&" + scope + ");")
            ctx.push_cleanup(scope, CLEANUP_SCOPE)
        }
        ctx.line(swim_fmt("SwimDeferAdd(&%s, SwimMakeClosure(%s, __fr));",
                          [scope, job.cname]))
    }

    func make_closure_job(_ body: [Stmt], _ params: [JobParam], _ ret_ty: Ty,
                          _ node: Node?, implicit: Bool = false) throws -> Job {
        let job = Job()
        job.cname = self.new_cname("closure")
        job.kind = "closure"
        job.params = params
        job.body = body
        job.ret_ty = ret_ty.is_void ? VOID : ret_ty
        job.parent_ctx = self.ctx
        job.closure_has_return = !implicit
        let saved = self.ctx
        try self.emit_job(job)
        self.ctx = saved
        return job
    }

    func max_implicit_param(_ body: [Stmt]) -> Int {
        var highest = -1
        for stmt in body {
            highest = walk_implicit(stmt, highest)
        }
        return highest + 1
    }

    func gen_do(_ stmt: DoStmt) throws {
        let ctx = self.ctx
        let tf = ctx.new_label("__tf")
        ctx.line("{")
        ctx.push_indent()
        ctx.line("SWIM_TRYFRAME(" + tf + ");")
        ctx.line("SwimTryBegin(&" + tf + ");")
        ctx.push_cleanup(tf, CLEANUP_TRY)
        ctx.line("if (setjmp(" + tf + ".buf) == 0) {")
        ctx.push_indent()
        try self.gen_block(stmt.body, ctx)
        ctx.line("SwimTryEnd(&" + tf + ");")
        ctx.pop_indent()
        ctx.line("} else {")
        ctx.push_indent()
        let err = ctx.new_temp()
        ctx.line(err + " = " + tf + ".error;")
        var emitted = false
        var has_default = false
        for clause in stmt.catches {
            let cond = try self.catch_condition(clause, err)
            var bind_specs: [BindSpec] = []
            for pat in clause.patterns {
                if let ecp = pat as? EnumCasePattern {
                    let pc = try self.pattern_condition(ecp, err)
                    for b in pc.bindings {
                        let spec = BindSpec()
                        spec.pattern = ecp
                        spec.name = b.name
                        spec.slot = b.slot
                        bind_specs.append(spec)
                    }
                }
            }
            if cond == nil {
                has_default = true
                if emitted {
                    ctx.line("else {")
                } else {
                    ctx.line("if (1) {")
                }
            } else if emitted {
                ctx.line("else if (" + cond! + ") {")
            } else {
                ctx.line("if (" + cond! + ") {")
            }
            ctx.push_indent()
            ctx.push_scope()
            if let nm = clause.name {
                if !nm.isEmpty {
                    let slot = ctx.slot_for_node(clause)
                    ctx.bind(nm, VarRef("frame", slot, 0, UNKNOWN))
                    ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                                      [String(slot), err]))
                }
            }
            for spec in bind_specs {
                if let pat = spec.pattern {
                    ctx.bind(spec.name, VarRef("frame", spec.slot, 0, UNKNOWN))
                    ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                        [String(spec.slot),
                         self.binding_expr(pat, spec.name, err)]))
                }
            }
            try self.gen_block(clause.body, ctx)
            ctx.pop_scope()
            ctx.pop_indent()
            ctx.line("}")
            emitted = true
            if cond == nil {
                break
            }
        }
        if !has_default {
            // Only rethrow when no catch clause matched; a matched clause has
            // already handled the error and must fall through to the end.
            if emitted {
                ctx.line("else { SwimThrow(" + err + "); }")
            } else {
                ctx.line("SwimThrow(" + err + ");")
            }
        }
        ctx.pop_indent()
        ctx.line("}")
        ctx.pop_indent()
        ctx.line("}")
        ctx.pop_cleanup()
    }

    func case_leaf(_ name: String) -> String {
        let parts = name.components(separatedBy: ".")
        return parts[parts.count - 1]
    }

    func catch_condition(_ clause: CatchClause, _ err: String) throws -> String? {
        if clause.is_default || clause.patterns.isEmpty {
            return nil
        }
        var parts: [String] = []
        for pat in clause.patterns {
            if let ecp = pat as? EnumCasePattern {
                parts.append("SwimTruthy(SwimEnumIs(" + err + ", "
                    + c_string(self.case_leaf(ecp.case_name)) + "))")
            } else if let tn = pat as? TypeNode {
                let ty = self.resolve_ty(tn)
                parts.append("SwimTruthy(SwimCast(" + err + ", "
                    + (try self.ty_desc(ty)) + ", 0))")
            } else {
                parts.append("1")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " || ")
    }

    // ------------------------------------------------------------- switch
    func gen_switch(_ stmt: SwitchStmt, _ label: String?) throws {
        let ctx = self.ctx
        let brk = ctx.new_label("__swbrk")
        ctx.line("{")
        ctx.push_indent()
        let subj = try self.gen_expr(stmt.subject!, nil)
        let matched = ctx.new_label("__matched")
        ctx.line("int " + matched + " = 0;")
        let bt = BreakTarget()
        bt.brk = brk
        bt.cont = nil
        bt.label = label
        ctx.breaks.append(bt)
        let cases = stmt.cases
        for (idx, clause) in cases.enumerated() {
            if clause.is_default {
                ctx.line("if (!" + matched + ") {")
                ctx.push_indent()
                try self.gen_case_body(cases, idx)
                ctx.pop_indent()
                ctx.line("}")
                continue
            }
            ctx.line("if (!" + matched + ") {")
            ctx.push_indent()
            ctx.push_scope()
            var evaluated: [EvalPattern] = []
            for pat in clause.patterns {
                let ep = EvalPattern()
                ep.pattern = pat
                ep.cond = try self.pattern_condition(pat, subj)
                evaluated.append(ep)
            }
            for ep in evaluated {
                for b in ep.cond.bindings {
                    if ctx.lookup(b.name) == nil {
                        ctx.bind(b.name, VarRef("frame", b.slot, 0, UNKNOWN))
                    }
                }
            }
            var first = true
            for ep in evaluated {
                var kw = "else if"
                if first {
                    kw = "if"
                }
                first = false
                ctx.line(kw + " (!" + matched + " && (" + ep.cond.code + ")) {")
                ctx.push_indent()
                for b in ep.cond.bindings {
                    ctx.line(swim_fmt("SwimFrameSet(__fr, %d, %s);",
                        [String(b.slot),
                         self.binding_expr(ep.pattern!, b.name, subj)]))
                }
                ctx.line(matched + " = 1;")
                ctx.pop_indent()
                ctx.line("}")
            }
            if clause.where_cond != nil {
                ctx.line("if (" + matched + ") {")
                ctx.push_indent()
                let where_code = try self.gen_expr(clause.where_cond!, nil)
                ctx.line("if (!SwimTruthy(" + where_code + ")) " + matched
                    + " = 0;")
                ctx.pop_indent()
                ctx.line("}")
            }
            ctx.line("if (" + matched + ") {")
            ctx.push_indent()
            try self.gen_case_body(cases, idx)
            ctx.pop_indent()
            ctx.line("}")
            ctx.pop_scope()
            ctx.pop_indent()
            ctx.line("}")
        }
        ctx.line(brk + ": ;")
        if !ctx.breaks.isEmpty {
            ctx.breaks.removeLast()
        }
        ctx.pop_indent()
        ctx.line("}")
    }

    func gen_case_body(_ cases: [CaseClause], _ idx: Int) throws {
        if idx >= cases.count {
            return
        }
        let clause = cases[idx]
        var body = clause.body
        var has_fallthrough = false
        if !body.isEmpty && body[body.count - 1] is FallthroughStmt {
            body.removeLast()
            has_fallthrough = true
        }
        try self.gen_stmts(body, self.ctx)
        if has_fallthrough {
            try self.gen_case_body(cases, idx + 1)
        }
    }

    // ========================================================== expressions
    func gen_expr(_ node: Expr, _ expected: Ty? = nil) throws -> String {
        let ctx = self.ctx
        let t = ctx.new_temp()
        try self.gen_expr_into(node, t, expected)
        return t
    }

    func gen_expr_into(_ node: Expr, _ dst: String,
                       _ expected: Ty? = nil) throws {
        let ctx = self.ctx
        if let be = node as? BinaryExpr {
            if be.op == "&&" || be.op == "||" {
                let left = try self.gen_expr(be.left!, nil)
                ctx.line("if (SwimTruthy(" + left + ")) {")
                ctx.push_indent()
                if be.op == "&&" {
                    let right = try self.gen_expr(be.right!, nil)
                    ctx.line(dst + " = SwimBool(SwimUnboxBool(" + right + "));")
                } else {
                    ctx.line(dst + " = SwimBool(true);")
                }
                ctx.pop_indent()
                ctx.line("} else {")
                ctx.push_indent()
                if be.op == "&&" {
                    ctx.line(dst + " = SwimBool(false);")
                } else {
                    let right = try self.gen_expr(be.right!, nil)
                    ctx.line(dst + " = SwimBool(SwimUnboxBool(" + right + "));")
                }
                ctx.pop_indent()
                ctx.line("}")
                return
            }
        }
        if let te = node as? TernaryExpr {
            let cond = try self.gen_expr(te.cond!, nil)
            ctx.line("if (SwimTruthy(" + cond + ")) {")
            ctx.push_indent()
            try self.gen_expr_into(te.then_expr!, dst, expected)
            ctx.pop_indent()
            ctx.line("} else {")
            ctx.push_indent()
            try self.gen_expr_into(te.else_expr!, dst, expected)
            ctx.pop_indent()
            ctx.line("}")
            return
        }
        if let tre = node as? TryExpr {
            if tre.mode == "try" {
                try self.gen_expr_into(tre.expr!, dst, expected)
                return
            }
            try self.gen_try_expr(tre, dst)
            return
        }
        if let ce = node as? CallExpr {
            try self.gen_call(ce, dst, expected)
            return
        }
        if let cl = node as? ClosureExpr {
            try self.gen_closure_into(cl, dst)
            return
        }
        let code = try self.expr_code(node, expected)
        ctx.line(dst + " = " + code + ";")
    }

    func gen_try_expr(_ node: TryExpr, _ dst: String) throws {
        let ctx = self.ctx
        let tf = ctx.new_label("__tf")
        ctx.line("{")
        ctx.push_indent()
        ctx.line("SWIM_TRYFRAME(" + tf + ");")
        ctx.line("SwimTryBegin(&" + tf + ");")
        ctx.push_cleanup(tf, CLEANUP_TRY)
        ctx.line("if (setjmp(" + tf + ".buf) == 0) {")
        ctx.push_indent()
        let inner = try self.gen_expr(node.expr!, nil)
        ctx.line("SwimTryEnd(&" + tf + ");")
        if node.mode == "try?" {
            ctx.line(dst + " = SwimSome(" + inner + ");")
        } else {
            ctx.line(dst + " = SwimRetainResult(" + inner + ");")
        }
        ctx.pop_indent()
        ctx.line("} else {")
        ctx.push_indent()
        if node.mode == "try?" {
            ctx.line(dst + " = SwimNone();")
        } else {
            ctx.line("SwimFatal(\"error thrown by 'try!'\");")
        }
        ctx.pop_indent()
        ctx.line("}")
        ctx.pop_indent()
        ctx.line("}")
        ctx.pop_cleanup()
    }

    func gen_call_args(_ args: [CallArg], _ trailing: Expr?,
                       _ expectations: [ExpectedParam]? = nil) throws
                       -> CallArgs {
        let ctx = self.ctx
        let out = CallArgs()
        for (index, arg) in args.enumerated() {
            let label = arg.label ?? "_"
            let expr = arg.expr!
            if let ue = expr as? UnaryExpr {
                if ue.op == "&" {
                    let target = ue.operand!
                    let cell = ctx.new_temp()
                    ctx.line(cell + " = (SwimValue)SwimFrameNew(NULL, 1);")
                    let cur = try self.read_lvalue(target)
                    ctx.line("SwimFrameSet((SwimFrame*)" + cell + ", 0, "
                        + cur + ");")
                    out.vals.append(cell)
                    out.labels.append(label)
                    let pw = PendingWriteback()
                    pw.target = target
                    pw.cell = cell
                    out.posts.append(pw)
                    continue
                }
            }
            var expected = self.expected_arg_type(expectations, label, index)
            if expected != nil && expected!.kind == "func" {
                // A closure types its own parameters; leave it alone.
                expected = nil
            }
            out.vals.append(try self.gen_expr(expr, expected))
            out.labels.append(label)
        }
        if trailing != nil {
            // The trailing closure goes straight to `gen_closure`;
            // it is always a closure expression when present.
            let trailing_expr = trailing!
            let trailing_closure = trailing_expr as! ClosureExpr
            out.vals.append(try self.gen_closure(trailing_closure, nil))
            out.labels.append("*")
        }
        return out
    }

    func run_writebacks(_ posts: [PendingWriteback]) throws {
        let ctx = self.ctx
        for pw in posts {
            let target = pw.target!
            let cell = pw.cell
            let value = "SwimFrameGet((SwimFrame*)" + cell + ", 0)"
            if let id = target as? Ident {
                var ref = self.lookup_var(id.name)
                if ref == nil {
                    ref = self.lookup_global(id.name)
                }
                if ref == nil {
                    try self.error(swim_fmt("cannot pass '%s' as inout",
                                            [id.name]), id)
                }
                self.store_var(ref!, value)
            } else if let me = target as? MemberExpr {
                let recv = try self.gen_expr(me.base!, nil)
                ctx.line(swim_fmt("SwimSetMember(%s, %s, %s);",
                                  [recv, c_string(me.name), value]))
            } else if let se = target as? SubscriptExpr {
                let base = try self.gen_expr(se.base!, nil)
                var argvals: [String] = []
                for a in se.args {
                    argvals.append(try self.gen_expr(a.expr!, nil))
                }
                ctx.line(swim_fmt("SwimSubscriptSetVN(%s, %d, %s%s);",
                                  [base, String(argvals.count), value,
                                   self.vn_args(argvals)]))
            } else {
                try self.error("unsupported inout argument", target)
            }
        }
    }

    // The variadic argument tail of a `*VN` runtime call: ", v1, v2", or an
    // empty string when the call takes no arguments.  MSVC has no compound
    // literals, so generated calls pass their arguments as varargs.
    func vn_args(_ vals: [String]) -> String {
        if vals.isEmpty {
            return ""
        }
        return ", " + vals.joined(separator: ", ")
    }

    func call_code(_ node: CallExpr, _ labels: [String],
                   _ vals: [String]) throws -> String {
        let lbl = labels.joined(separator: ",")
        let argc = vals.count
        let vn = self.vn_args(vals)
        let callee = node.callee!
        if let me = callee as? MemberExpr {
            let base = me.base!
            var local_ident = false
            if let bi = base as? Ident {
                if self.lookup_var(bi.name) != nil {
                    local_ident = true
                }
            }
            if !(base is SelfExpr) && !(base is SuperExpr) && !local_ident {
                let ty = self.type_name_of_expr(base)
                if ty != nil && ty!.kind == "named" {
                    let nested_name = ty!.name + "." + me.name
                    if let nested = self.reg.types[nested_name] {
                        return try self.construct_code(
                            self.self_type(nested), nested.name, lbl, argc,
                            vals)
                    }
                }
                if ty != nil {
                    let desc = try self.ty_desc(ty!)
                    if ty!.kind == "named" {
                        if let info = self.reg.types[ty!.name] {
                            if info.kind == "enum"
                                && info.enum_case(me.name) != nil {
                                return swim_fmt(
                                    "SwimEnumCaseVN(%s, %s, %d%s);",
                                    [desc, c_string(me.name), String(argc),
                                     vn])
                            }
                        }
                    }
                    return swim_fmt("SwimCallStaticVN(%s, %s, %s, %d%s);",
                                    [desc, c_string(me.name), c_string(lbl),
                                     String(argc), vn])
                }
            }
            if base is SuperExpr {
                return try self.super_call(node, labels, vals)
            }
            if me.optional {
                let recv = try self.gen_expr(base, nil)
                return swim_fmt("SwimOptionalCallVN(%s, %s, %s, %d%s);",
                                [recv, c_string(me.name), c_string(lbl),
                                 String(argc), vn])
            }
            let recv = try self.gen_expr(base, nil)
            return swim_fmt("SwimCallMethodVN(%s, %s, %s, %d%s);",
                            [recv, c_string(me.name), c_string(lbl),
                             String(argc), vn])
        }
        if let cre = callee as? CaseRefExpr {
            return swim_fmt("SwimEnumCaseAnyVN(%s, %d%s);",
                            [c_string(cre.name), String(argc), vn])
        }
        if let id = callee as? Ident {
            let name = id.name
            if let ext = self.extern_by_name[name] {
                return try self.extern_call_code(ext, labels, vals, node)
            }
            let ref = self.lookup_var(name)
            if ref != nil {
                if ref!.kind == "localfn" && ref!.decl != nil {
                    let ordered = self.reorder_local_args(ref!.decl!, node, vals,
                                                          labels)
                    return swim_fmt("SwimCallValueVN(%s, %d%s);",
                                    [self.read_var(ref!),
                                     String(ordered.count),
                                     self.vn_args(ordered)])
                }
                return swim_fmt("SwimCallValueVN(%s, %d%s);",
                                [self.read_var(ref!), String(argc), vn])
            }
            let ty = self.ty_of_name(name)
            if ty != nil {
                return try self.construct_code(ty!, name, lbl, argc, vals)
            }
            let inst = self.instance_member_owner(name)
            if inst != nil && !((inst!.methods[name] ?? []).isEmpty) {
                return swim_fmt("SwimCallMethodVN(%s, %s, %s, %d%s);",
                                [self.read_self(), c_string(name),
                                 c_string(lbl), String(argc), vn])
            }
            let static_ty = self.static_func_owner(name)
            if static_ty != nil {
                return swim_fmt("SwimCallStaticVN(&%s, %s, %s, %d%s);",
                                [self.user_desc[static_ty!.name] ?? "",
                                 c_string(name), c_string(lbl), String(argc),
                                 vn])
            }
            if !self.reg.find_functions(name).isEmpty
                || BUILTIN_FUNCS.contains(name) {
                return swim_fmt("SwimCallGlobalVN(%s, %s, %d%s);",
                                [c_string(name), c_string(lbl), String(argc),
                                 vn])
            }
            // A module-level variable holding a closure/function value must be
            // called as such, not as a method on self; extension methods still
            // shadow globals.
            if self.extension_member_owner(name) == nil {
                let gref = self.lookup_global(name)
                if gref != nil {
                    return swim_fmt("SwimCallValueVN(%s, %d%s);",
                                    [self.read_var(gref!), String(argc), vn])
                }
            }
            if self.ctx.has_self {
                return swim_fmt("SwimCallMethodVN(%s, %s, %s, %d%s);",
                                [self.read_self(), c_string(name),
                                 c_string(lbl), String(argc), vn])
            }
            return swim_fmt("SwimCallGlobalVN(%s, %s, %d%s);",
                            [c_string(name), c_string(lbl), String(argc), vn])
        }
        if let se = callee as? SubscriptExpr {
            if se.args.isEmpty {
                let elem_ty = self.type_name_of_expr(se.base!)
                if elem_ty != nil {
                    return swim_fmt("SwimArrayInitVN(%s, %s, %d%s);",
                                    [try self.ty_desc(elem_ty!), c_string(lbl),
                                     String(argc), vn])
                }
            }
        }
        if let gre = callee as? GenericRefExpr {
            var ty = self.ty_of_name(gre.name)
            if ty == nil {
                let nt = NamedType()
                nt.name = gre.name
                nt.args = gre.args
                ty = self.resolve_ty(nt)
            }
            return try self.construct_code(ty!, gre.name, lbl, argc, vals)
        }
        if let cl = callee as? ClosureExpr {
            let fn = try self.gen_closure(cl, nil)
            return swim_fmt("SwimCallValueVN(%s, %d%s);",
                            [fn, String(argc), vn])
        }
        let fn = try self.gen_expr(callee, nil)
        return swim_fmt("SwimCallValueVN(%s, %d%s);",
                        [fn, String(argc), vn])
    }

    func construct_code(_ ty: Ty, _ name: String, _ lbl: String, _ argc: Int,
                        _ vals: [String]) throws -> String {
        if ty.kind == "optional" || name == "Optional"
            || name == "Swift.Optional" {
            if argc >= 1 && vals.count >= 1 {
                return swim_fmt("SwimSome(%s);", [vals[0]])
            }
            return "SwimNone();"
        }
        if ty.kind == "named" {
            if let info = self.reg.types[ty.name] {
                if info.kind == "enum" {
                    return swim_fmt("SwimEnumRawVN(%s, %s, %d%s);",
                                    [try self.ty_desc(ty), c_string(lbl),
                                     String(argc), self.vn_args(vals)])
                }
                return swim_fmt("SwimConstructVN(%s, %s, %d%s);",
                                [try self.ty_desc(ty), c_string(lbl),
                                 String(argc), self.vn_args(vals)])
            }
        }
        if KIND_TO_PRIMDESC[ty.kind] != nil || ty.kind == "array"
            || ty.kind == "dict" || ty.kind == "set" {
            return swim_fmt("SwimBuiltinStaticVN(%s, \"init\", %s, %d%s);",
                            [try self.ty_desc(ty), c_string(lbl),
                             String(argc), self.vn_args(vals)])
        }
        return swim_fmt("SwimConstructVN(&SwimType_Any, %s, %d%s);",
                        [c_string(lbl), String(argc), self.vn_args(vals)])
    }

    func reorder_local_args(_ decl: FuncDecl, _ node: CallExpr,
                            _ vals: [String], _ labels: [String]) -> [String] {
        let params = decl.params
        var ordered: [String?] = []
        var used: [Bool] = []
        for _ in params {
            ordered.append(nil)
        }
        for _ in vals {
            used.append(false)
        }
        for (i, p) in params.enumerated() {
            if p.label == nil {
                continue
            }
            for (j, lab) in labels.enumerated() {
                if !used[j] && lab == p.label! {
                    ordered[i] = vals[j]
                    used[j] = true
                    break
                }
            }
        }
        var k = 0
        for (i, p) in params.enumerated() {
            if ordered[i] == nil && k < vals.count {
                while k < vals.count && used[k] {
                    k += 1
                }
                if k < vals.count {
                    ordered[i] = vals[k]
                    used[k] = true
                    k += 1
                }
            }
        }
        var out: [String] = []
        for v in ordered {
            if let v = v {
                out.append(v)
            }
        }
        return out
    }

    func super_call(_ node: CallExpr, _ labels: [String],
                    _ vals: [String]) throws -> String {
        let ctx = self.ctx
        let info = ctx.type_info
        var parent: TypeInfo? = nil
        if info != nil {
            parent = info!.superclass
        }
        if parent == nil {
            try self.error("'super' used without a superclass", node)
        }
        let callee_expr = node.callee!
        let callee = callee_expr as! MemberExpr
        if callee.name == "init" {
            let match = try self.find_init_cname(parent!, labels, vals.count)
            var callvals: [String] = [self.read_self()]
            for v in vals {
                callvals.append(v)
            }
            if match.failable {
                let out = ctx.new_temp()
                ctx.line(swim_fmt("%s = SwimCallJobVN(%s, NULL, %d%s);",
                    [out, match.cname, String(vals.count + 1),
                     self.vn_args(callvals)]))
                return out
            }
            ctx.line(swim_fmt("SwimCallJobVN(%s, NULL, %d%s);",
                [match.cname, String(vals.count + 1),
                 self.vn_args(callvals)]))
            return "SwimVoid();"
        }
        return swim_fmt("SwimCallMethodFromVN(%s, &%s, %s, %s, %d%s);",
                        [self.read_self(), self.user_desc[parent!.name] ?? "",
                         c_string(callee.name),
                         c_string(labels.joined(separator: ",")),
                         String(vals.count), self.vn_args(vals)])
    }

    func self_init_call(_ node: CallExpr, _ labels: [String],
                        _ vals: [String]) throws -> String {
        let ctx = self.ctx
        let info = ctx.type_info!
        let match = try self.find_init_cname(info, labels, vals.count)
        var callvals: [String] = [self.read_self()]
        for v in vals {
            callvals.append(v)
        }
        if match.failable {
            let out = ctx.new_temp()
            ctx.line(swim_fmt("%s = SwimCallJobVN(%s, NULL, %d%s);",
                [out, match.cname, String(vals.count + 1),
                 self.vn_args(callvals)]))
            return out
        }
        ctx.line(swim_fmt("SwimCallJobVN(%s, NULL, %d%s);",
            [match.cname, String(vals.count + 1), self.vn_args(callvals)]))
        return "SwimVoid();"
    }

    func find_init_cname(_ info: TypeInfo, _ labels: [String],
                         _ argc: Int) throws -> InitMatch {
        let jobs = self.init_jobs[info.name] ?? []
        let want = labels.joined(separator: ",")
        for entry in jobs {
            if entry.labels == want && entry.param_tys.count == argc {
                let m = InitMatch()
                m.cname = entry.cname
                m.failable = entry.failable
                return m
            }
        }
        if !jobs.isEmpty {
            for entry in jobs {
                if entry.param_tys.count == argc {
                    let m = InitMatch()
                    m.cname = entry.cname
                    m.failable = entry.failable
                    return m
                }
            }
        }
        try self.error(swim_fmt("no matching initializer for '%s'",
                                [info.name]), nil)
        return InitMatch()
    }

    func gen_init_delegation(_ node: CallExpr, _ dst: String,
                             _ labels: [String], _ vals: [String]) throws {
        let ctx = self.ctx
        let callee_expr = node.callee!
        let callee = callee_expr as! MemberExpr
        let info = ctx.type_info
        var target: TypeInfo? = nil
        if callee.base is SuperExpr {
            if info != nil {
                target = info!.superclass
            }
        } else {
            target = info
        }
        if target == nil {
            try self.error("initializer delegation outside of a type", node)
        }
        let match = try self.find_init_cname(target!, labels, vals.count)
        var callvals: [String] = [self.read_self()]
        for v in vals {
            callvals.append(v)
        }
        var call = swim_fmt("SwimCallJobVN(%s, NULL, %d%s)",
                            [match.cname, String(vals.count + 1),
                             self.vn_args(callvals)])
        if match.failable {
            ctx.line(dst + " = " + call + ";")
        } else {
            ctx.line(call + ";")
            ctx.line(dst + " = SwimVoid();")
        }
    }

    // A borrowed reference to `self` (safe as a call receiver).
    func read_self() -> String {
        let ref = self.lookup_var("self")
        if ref == nil || ref!.kind != "frame" {
            return "SwimFramePeek(__fr, 0)"
        }
        if ref!.depth == 0 {
            return swim_fmt("SwimFramePeek(__fr, %d)", [String(ref!.slot)])
        }
        return swim_fmt("SwimFramePeek(SwimFrameUp(__fr, %d), %d)",
                        [String(ref!.depth), String(ref!.slot)])
    }

    // ------------------------------------------------------- extern functions
    // An ``@extern`` declaration: a prototype, no body, no registration.
    //
    // The C symbol follows the runtime value ABI (every parameter and the
    // result is a ``SwimValue``), which is what the C shim of a binding is
    // written against; see docs/internals.md, "Extern declarations".
    func collect_extern_func(_ fi: FuncInfo) {
        self.extern_by_name[fi.name] = fi
        var params: [String] = []
        for _ in fi.params {
            params.append("SwimValue")
        }
        var list = "void"
        if !params.isEmpty {
            list = params.joined(separator: ", ")
        }
        self.fn_protos.append("extern SwimValue " + fi.extern_symbol + "(" +
                              list + ");")
    }

    // The direct C call of an ``@extern`` function, ordered by label.
    func extern_call_code(_ fi: FuncInfo, _ labels: [String],
                          _ vals: [String], _ node: Expr) throws -> String {
        let params = fi.params
        var ordered: [String] = []
        var i = 0
        while i < params.count {
            ordered.append("")
            i += 1
        }
        for (index, label) in labels.enumerated() {
            var slot = index
            if label == "__trailing__" || label == "*" {
                // A trailing closure: the parser records it apart from the
                // arguments and the call generator labels it "*".
                slot = params.count - 1
            } else if label == "_" {
                slot = index
            } else {
                var found = -1
                for (pi, param) in params.enumerated() {
                    if (param.label ?? "_") == label { found = pi }
                }
                if found < 0 {
                    try self.error("unknown argument label '" + label +
                                   "' in call to '" + fi.name + "'", node)
                }
                slot = found
            }
            if slot < 0 || slot >= params.count {
                try self.error("too many arguments in call to '" + fi.name +
                               "'", node)
            }
            if !ordered[slot].isEmpty {
                try self.error("duplicate argument '" +
                               (params[slot].label ?? "_") + "' in call to '" +
                               fi.name + "'", node)
            }
            ordered[slot] = vals[index]
        }
        var parts: [String] = []
        for (pi, param) in params.enumerated() {
            if ordered[pi].isEmpty {
                try self.error("missing argument '" +
                               (param.label ?? "_") + "' in call to '" +
                               fi.name + "'", node)
            }
            parts.append(ordered[pi])
        }
        return fi.extern_symbol + "(" + parts.joined(separator: ", ") + ");"
    }

    // The declared type of parameter `label`.
    func expected_arg_type(_ expectations: [ExpectedParam]?, _ label: String,
                           _ index: Int) -> Ty? {
        if expectations == nil {
            return nil
        }
        let list = expectations!
        for param in list {
            if label != "_" && param.label == label {
                return param.ty
            }
        }
        if index < list.count {
            return list[index].ty
        }
        return nil
    }

    // The signature of a known call, used to give its arguments an expected
    // type -- what types a shorthand enum case such as `.center`
    // (see `arg_expectations`).  The call's labels select an overload;
    // a shorthand enum case has to exist in the enum the overload expects.
    //
    // Stays flat on purpose: nested generic arrays ([[T]]) are not reliable in
    // the current runtime, so the candidates are matched one at a time and
    // only the chosen signature is built as a [ExpectedParam] array.
    func arg_expectations(_ node: CallExpr) throws -> [ExpectedParam]? {
        guard let callee = node.callee else {
            return nil
        }
        var candidates: [FuncInfo] = []
        if let ident = callee as? Ident {
            candidates = self.reg.find_functions(ident.name)
        } else if let member = callee as? MemberExpr {
            for (_, info) in self.reg.types {
                for fi in info.methods[member.name] ?? [] {
                    candidates.append(fi)
                }
            }
            for (_, ext) in self.reg.extensions {
                for fi in ext.methods[member.name] ?? [] {
                    candidates.append(fi)
                }
            }
        }
        if candidates.isEmpty {
            return nil
        }
        var chosen: FuncInfo? = nil
        var matched = 0
        for fi in candidates {
            if self.signature_matches(fi, node) {
                matched += 1
                chosen = fi
            }
        }
        if matched == 0 {
            return nil
        }
        if matched > 1 {
            var narrowed: FuncInfo? = nil
            var narrowed_count = 0
            for fi in candidates {
                if self.signature_matches(fi, node)
                    && self.signature_cases_match(fi, node) {
                    narrowed_count += 1
                    narrowed = fi
                }
            }
            if narrowed_count != 1 {
                return nil
            }
            chosen = narrowed
        }
        guard let fi = chosen else {
            return nil
        }
        var expectations: [ExpectedParam] = []
        for (pi, param) in fi.params.enumerated() {
            var ty = UNKNOWN
            if pi < fi.param_types.count {
                ty = fi.param_types[pi]
            }
            if ty.kind == "unknown" && param.ty != nil {
                // build_registry leaves parameter types unresolved for callers
                // that skip the checker (the differential harnesses); resolve
                // them here so an enum shorthand still gets its enum.
                ty = self.resolve_ty(param.ty)
            }
            expectations.append(ExpectedParam(param.label ?? "_", ty,
                                              param.is_variadic))
        }
        return expectations
    }

    // Whether a signature can bind the call's labels and arity.
    func signature_matches(_ fi: FuncInfo, _ node: CallExpr) -> Bool {
        var args = node.args
        if node.trailing_closure != nil {
            if fi.params.isEmpty {
                return false
            }
            let placeholder = CallArg()
            args.append(placeholder)
        }
        if fi.params.isEmpty || args.count > fi.params.count {
            return false
        }
        if !args.isEmpty {
            let last = args[args.count - 1]
            if last.expr == nil {
                // The trailing closure binds the last closure parameter.
                var ty = UNKNOWN
                if args.count - 1 < fi.param_types.count {
                    ty = fi.param_types[args.count - 1]
                }
                if ty.kind != "func" {
                    return false
                }
            }
        }
        for (index, arg) in args.enumerated() {
            if arg.expr == nil {
                continue
            }
            let label = arg.label ?? "_"
            let param_label = fi.params[index].label ?? "_"
            if label != "_" && label != param_label {
                return false
            }
        }
        return true
    }

    // Whether every shorthand enum case exists in the enum the signature
    // expects.
    func signature_cases_match(_ fi: FuncInfo, _ node: CallExpr) -> Bool {
        let args = node.args
        for (index, arg) in args.enumerated() {
            if index >= fi.params.count {
                break
            }
            guard let expr = arg.expr else {
                continue
            }
            guard let cre = expr as? CaseRefExpr else {
                continue
            }
            var ty = UNKNOWN
            if index < fi.param_types.count {
                ty = fi.param_types[index]
            }
            if ty.kind == "optional" {
                ty = unwrap_optional(ty)
            }
            if ty.kind != "named" {
                return false
            }
            guard let info = self.reg.types[ty.name] else {
                return false
            }
            if info.kind != "enum" {
                return false
            }
            if info.enum_case(cre.name) == nil {
                return false
            }
        }
        return true
    }

    // The static type of a simple expression, when it is knowable.  Used to
    // type a shorthand enum case on the other side of `==` / `!=`.
    func expr_static_ty(_ node: Expr?) -> Ty? {
        guard let node = node else {
            return nil
        }
        if let ident = node as? Ident {
            var ref = self.lookup_var(ident.name)
            if ref == nil {
                ref = self.lookup_global(ident.name)
            }
            if ref != nil {
                return ref!.ty
            }
            return nil
        }
        if node is SelfExpr {
            return self.ctx.self_ty
        }
        if let member = node as? MemberExpr {
            if member.base is SelfExpr {
                if let info = self.ctx.type_info {
                    for fa in self.all_fields(info) {
                        if fa.field.name == member.name {
                            return fa.ty
                        }
                    }
                }
            }
        }
        return nil
    }

    func gen_call(_ node: CallExpr, _ dst: String,
                  _ expected: Ty? = nil) throws {
        let ctx = self.ctx
        let args = try self.gen_call_args(node.args, node.trailing_closure,
                                          self.arg_expectations(node))
        let callee = node.callee!
        if let me = callee as? MemberExpr {
            if me.name == "init"
                && (me.base is SelfExpr || me.base is SuperExpr) {
                try self.gen_init_delegation(node, dst, args.labels, args.vals)
                try self.run_writebacks(args.posts)
                return
            }
        }
        let code = try self.call_code(node, args.labels, args.vals)
        if code.hasSuffix(";") {
            ctx.line(dst + " = " + code)
        } else {
            ctx.line(dst + " = " + code + ";")
        }
        try self.run_writebacks(args.posts)
    }

    func closure_params(_ node: ClosureExpr) -> [JobParam] {
        var params: [JobParam] = []
        for p in node.params {
            let ty = self.resolve_ty(p.ty)
            let jp = JobParam()
            jp.name = p.name
            jp.ty = ty
            params.append(jp)
        }
        if params.isEmpty {
            let count = self.max_implicit_param(node.body)
            var i = 0
            while i < count {
                let jp = JobParam()
                jp.name = "$" + String(i)
                jp.ty = UNKNOWN
                params.append(jp)
                i += 1
            }
        }
        return params
    }

    func gen_closure_into(_ node: ClosureExpr, _ dst: String) throws {
        let ctx = self.ctx
        let params = self.closure_params(node)
        let ret_ty = self.resolve_ty(node.ret_type)
        let job = try self.make_closure_job(node.body, params, ret_ty, node,
                                            implicit: node.implicit_return)
        ctx.line(dst + " = SwimMakeClosure(" + job.cname + ", __fr);")
    }

    func gen_closure(_ node: ClosureExpr, _ expected: Ty? = nil) throws -> String {
        let ctx = self.ctx
        let params = self.closure_params(node)
        let ret_ty = self.resolve_ty(node.ret_type)
        let job = try self.make_closure_job(node.body, params, ret_ty, node,
                                            implicit: node.implicit_return)
        let t = ctx.new_temp()
        ctx.line(t + " = SwimMakeClosure(" + job.cname + ", __fr);")
        return t
    }

    func read_lvalue(_ node: Expr) throws -> String {
        if let id = node as? Ident {
            var ref = self.lookup_var(id.name)
            if ref == nil {
                ref = self.lookup_global(id.name)
            }
            if ref == nil {
                try self.error(swim_fmt("use of unresolved identifier '%s'",
                                        [id.name]), node)
            }
            return self.read_var(ref!)
        }
        if let me = node as? MemberExpr {
            let recv = try self.gen_expr(me.base!, nil)
            return swim_fmt("SwimGetMember(%s, %s)",
                            [recv, c_string(me.name)])
        }
        if let se = node as? SubscriptExpr {
            let base = try self.gen_expr(se.base!, nil)
            var argvals: [String] = []
            for a in se.args {
                argvals.append(try self.gen_expr(a.expr!, nil))
            }
            return swim_fmt("SwimSubscriptGetVN(%s, %d%s)",
                            [base, String(argvals.count),
                             self.vn_args(argvals)])
        }
        if node is SelfExpr {
            let ref = self.lookup_var("self")
            if ref == nil {
                return "SwimFrameGet(__fr, 0)"
            }
            return self.read_var(ref!)
        }
        try self.error("invalid assignment target", node)
        return "SwimVoid()"
    }

    func gen_assign(_ target: Expr, _ op: String, _ value_node: Expr) throws {
        let ctx = self.ctx
        if let id = target as? Ident {
            if id.name == "_" {
                _ = try self.gen_expr(value_node, nil)
                return
            }
        }
        if let id = target as? Ident {
            var ref = self.lookup_var(id.name)
            if ref == nil {
                ref = self.lookup_global(id.name)
            }
            if ref == nil {
                let static_ty = self.static_var_owner(id.name)
                if static_ty != nil {
                    var value = try self.gen_expr(value_node, nil)
                    if op != "=" {
                        let cur = swim_fmt("SwimGetStatic(&%s, %s)",
                            [self.user_desc[static_ty!.name] ?? "",
                             c_string(id.name)])
                        value = swim_fmt("SwimBinary(%s, %s, %s)",
                            [c_string(binary_op(op)), cur, value])
                    }
                    ctx.line(swim_fmt("SwimSetStatic(&%s, %s, %s);",
                        [self.user_desc[static_ty!.name] ?? "",
                         c_string(id.name), value]))
                    return
                }
                let inst = self.instance_member_owner(id.name)
                if inst != nil {
                    var value = try self.gen_expr(value_node, nil)
                    if op != "=" {
                        let cur = swim_fmt("SwimGetMember(%s, %s)",
                                           [self.read_self(),
                                            c_string(id.name)])
                        value = swim_fmt("SwimBinary(%s, %s, %s)",
                                         [c_string(binary_op(op)), cur, value])
                    }
                    if self.ctx.is_init && self.is_stored_field(id.name) {
                        ctx.line(swim_fmt("SwimInitField(%s, %s, %s);",
                            [self.read_self(), c_string(id.name), value]))
                    } else {
                        ctx.line(swim_fmt("SwimSetMember(%s, %s, %s);",
                            [self.read_self(), c_string(id.name), value]))
                    }
                    return
                }
                try self.error(swim_fmt("use of unresolved identifier '%s'",
                                        [id.name]), target)
            }
            var value = try self.gen_expr(value_node, nil)
            if op != "=" {
                let cur = self.read_var(ref!)
                value = swim_fmt("SwimBinary(%s, %s, %s)",
                                 [c_string(binary_op(op)), cur, value])
            }
            value = self.maybe_coerce(value, ref!.ty)
            self.store_var(ref!, value)
            return
        }
        if let me = target as? MemberExpr {
            let recv = try self.gen_expr(me.base!, nil)
            var value = try self.gen_expr(value_node, nil)
            if op != "=" {
                let cur = swim_fmt("SwimGetMember(%s, %s)",
                                   [recv, c_string(me.name)])
                value = swim_fmt("SwimBinary(%s, %s, %s)",
                                 [c_string(binary_op(op)), cur, value])
            }
            if self.ctx.is_init && (me.base is SelfExpr)
                && self.is_stored_field(me.name) {
                ctx.line(swim_fmt("SwimInitField(%s, %s, %s);",
                    [self.read_self(), c_string(me.name), value]))
                return
            }
            ctx.line(swim_fmt("SwimSetMember(%s, %s, %s);",
                              [recv, c_string(me.name), value]))
            return
        }
        if let se = target as? SubscriptExpr {
            let base = try self.gen_expr(se.base!, nil)
            var argvals: [String] = []
            for a in se.args {
                argvals.append(try self.gen_expr(a.expr!, nil))
            }
            var value = try self.gen_expr(value_node, nil)
            if op != "=" {
                let cur = swim_fmt("SwimSubscriptGetVN(%s, %d%s)",
                                   [base, String(argvals.count),
                                    self.vn_args(argvals)])
                value = swim_fmt("SwimBinary(%s, %s, %s)",
                                 [c_string(binary_op(op)), cur, value])
            }
            ctx.line(swim_fmt("SwimSubscriptSetVN(%s, %d, %s%s);",
                              [base, String(argvals.count), value,
                               self.vn_args(argvals)]))
            return
        }
        try self.error("invalid assignment target", target)
    }

    func coerce_temp(_ value: String, _ ty: Ty?) -> String {
        if ty == nil {
            return value
        }
        let t = ty!
        if t.kind == "unknown" || t.kind == "any" || t.kind == "generic"
            || t.kind == "void" {
            return value
        }
        let out = self.ctx.new_temp()
        self.ctx.line(swim_fmt("%s = SwimCoerceOwned(%s, %s);",
                               [out, value, self.ty_desc(t)]))
        return out
    }

    func maybe_coerce(_ value: String, _ ty: Ty?) -> String {
        return self.coerce_temp(value, ty)
    }

    func is_stored_field(_ name: String) -> Bool {
        let info = self.ctx.type_info
        if info == nil {
            return false
        }
        if info!.computed[name] != nil {
            return false
        }
        var cur: TypeInfo? = info
        while cur != nil {
            for f in cur!.fields {
                if f.name == name {
                    return true
                }
            }
            cur = cur!.superclass
        }
        return false
    }

    func field_ty(_ info: TypeInfo, _ name: String) -> Ty {
        var cur: TypeInfo? = info
        while cur != nil {
            var env: [String: Ty] = [:]
            for gp in cur!.generic_params {
                env[gp.name] = Ty.generic(gp.name)
            }
            for f in cur!.fields {
                if f.name == name {
                    return env.isEmpty ? f.ty : substitute(f.ty, env)
                }
            }
            cur = cur!.superclass
        }
        return UNKNOWN
    }

    // ---------------------------------------------------- types / names
    func ty_of_name(_ name: String) -> Ty? {
        var info: TypeInfo? = self.ctx.type_info
        var cur = info
        while cur != nil {
            let candidate = cur!.name + "." + name
            if let nested = self.reg.types[candidate] {
                return self.self_type(nested)
            }
            cur = cur!.parent
        }
        if let direct = self.reg.types[name] {
            return self.self_type(direct)
        }
        if let alias = self.reg.aliases[name] {
            return self.resolve_ty(alias.ty)
        }
        if let prim = PRIM_KINDS[name] {
            return Ty.prim(prim)
        }
        if name == "Array" {
            return Ty.array(Ty.generic("T"))
        }
        if name == "Dictionary" {
            return Ty.dict(Ty.generic("K"), Ty.generic("V"))
        }
        if name == "Set" {
            return Ty.set(Ty.generic("T"))
        }
        if name == "Optional" || name == "Swift.Optional" {
            return Ty.optional(UNKNOWN)
        }
        return nil
    }

    func type_name_of_expr(_ node: Expr) -> Ty? {
        if let id = node as? Ident {
            return self.ty_of_name(id.name)
        }
        if let gre = node as? GenericRefExpr {
            let base = self.ty_of_name(gre.name)
            if base != nil && base!.kind == "named" {
                var args: [Ty] = []
                for a in gre.args {
                    args.append(self.resolve_ty(a))
                }
                return Ty.named(base!.name, args)
            }
            return base
        }
        if let me = node as? MemberExpr {
            let base = self.type_name_of_expr(me.base!)
            if base != nil && base!.kind == "named" {
                let nested = base!.name + "." + me.name
                if let info = self.reg.types[nested] {
                    return self.self_type(info)
                }
            }
        }
        return nil
    }

    func static_var_owner(_ name: String) -> TypeInfo? {
        let info = self.ctx.type_info
        var cur = info
        while cur != nil {
            if cur!.static_vars[name] != nil {
                return cur
            }
            if let cp = cur!.computed[name] {
                if cp.is_static {
                    return cur
                }
            }
            cur = cur!.superclass
        }
        return nil
    }

    func instance_member_owner(_ name: String) -> TypeInfo? {
        let info = self.ctx.type_info
        if info == nil || !self.ctx.has_self {
            return nil
        }
        var cur: TypeInfo? = info
        while cur != nil {
            if cur!.field(name) != nil {
                return cur
            }
            if cur!.computed[name] != nil {
                return cur
            }
            if !((cur!.methods[name] ?? []).isEmpty) {
                return cur
            }
            cur = cur!.superclass
        }
        return nil
    }

    // Extension-declared members are kept in `reg.extensions` and are not
    // merged into `TypeInfo`; report the type whose extension declares `name`
    // (used to keep member access shadowing module globals).
    func extension_member_owner(_ name: String) -> String? {
        let info = self.ctx.type_info
        if info == nil || !self.ctx.has_self {
            return nil
        }
        let ext = self.reg.extensions[info!.name]
        if ext == nil {
            return nil
        }
        if ext!.methods[name] != nil || ext!.computed[name] != nil
            || ext!.static_funcs[name] != nil {
            return info!.name
        }
        return nil
    }

    func static_func_owner(_ name: String) -> TypeInfo? {
        let info = self.ctx.type_info
        var cur = info
        while cur != nil {
            if cur!.static_funcs[name] != nil {
                return cur
            }
            cur = cur!.superclass
        }
        return nil
    }

    // ------------------------------------------------------------ codegen
    func expr_code(_ node: Expr, _ expected: Ty? = nil) throws -> String {
        let ctx = self.ctx
        if let lit = node as? IntLit {
            return "SwimInt(" + lit.text.replacingOccurrences(of: "_", with: "")
                + ")"
        }
        if let lit = node as? FloatLit {
            return "SwimDouble("
                + lit.text.replacingOccurrences(of: "_", with: "") + ")"
        }
        if let lit = node as? BoolLit {
            return lit.value ? "SwimBool(1)" : "SwimBool(0)"
        }
        if let lit = node as? StringLit {
            return try self.string_literal(lit, expected)
        }
        if node is NilLit {
            return "SwimNone()"
        }
        if let lit = node as? MagicLit {
            return self.magic_literal(lit)
        }
        if let id = node as? Ident {
            let ref = self.lookup_var(id.name)
            if ref != nil {
                return self.read_var(ref!)
            }
            let ty = self.ty_of_name(id.name)
            if ty != nil {
                return "SwimTypeValue(" + (try self.ty_desc(ty!)) + ")"
            }
            let owner = self.static_var_owner(id.name)
            if owner == nil && (id.name == "allCases" || id.name == "fromRaw") {
                var cur = self.ctx.type_info
                while cur != nil {
                    if cur!.kind == "enum" {
                        return swim_fmt("SwimGetStatic(&%s, %s)",
                            [self.user_desc[cur!.name] ?? "",
                             c_string(id.name)])
                    }
                    cur = cur!.superclass
                }
            }
            if owner != nil {
                return swim_fmt("SwimGetStatic(&%s, %s)",
                                [self.user_desc[owner!.name] ?? "",
                                 c_string(id.name)])
            }
            if self.ctx.has_self
                && (id.name == "rawValue" || id.name == "hashValue") {
                let ti = self.ctx.type_info
                if ti != nil && ti!.kind == "enum" {
                    return swim_fmt("SwimGetMember(%s, %s)",
                                    [self.read_self(), c_string(id.name)])
                }
            }
            let inst = self.instance_member_owner(id.name)
            if inst != nil {
                if !((inst!.methods[id.name] ?? []).isEmpty) {
                    return swim_fmt("SwimBindMethod(%s, %s, \"\")",
                                    [self.read_self(), c_string(id.name)])
                }
                return swim_fmt("SwimGetMember(%s, %s)",
                                [self.read_self(), c_string(id.name)])
            }
            if !self.reg.find_functions(id.name).isEmpty
                || BUILTIN_FUNCS.contains(id.name) {
                return swim_fmt("SwimBindGlobalFn(%s, \"\")",
                                [c_string(id.name)])
            }
            // Extension members are not in TypeInfo, so a name that only the
            // type's extension declares still means "member access on self".
            if self.extension_member_owner(id.name) != nil {
                return swim_fmt("SwimGetMember(%s, %s)",
                                [self.read_self(), c_string(id.name)])
            }
            // Module-level globals must resolve before the generic self-member
            // fallback; otherwise a global referenced inside a method compiles
            // to a member lookup on self (which yields nil at run time).
            let gref = self.lookup_global(id.name)
            if gref != nil {
                return self.read_var(gref!)
            }
            if self.ctx.has_self {
                return swim_fmt("SwimGetMember(%s, %s)",
                                [self.read_self(), c_string(id.name)])
            }
            if self.static_func_owner(id.name) != nil {
                return swim_fmt("SwimBindGlobalFn(%s, \"\")",
                                [c_string(id.name)])
            }
            try self.error(swim_fmt("use of unresolved identifier '%s'",
                                    [id.name]), node)
        }
        if node is SelfExpr {
            let ref = self.lookup_var("self")
            if ref == nil {
                return "SwimFrameGet(__fr, 0)"
            }
            return self.read_var(ref!)
        }
        if let me = node as? MemberExpr {
            if let bi = me.base as? Ident {
                if self.lookup_var(bi.name) != nil {
                    if me.optional {
                        return swim_fmt("SwimOptionalMember(%s, %s)",
                                        [try self.gen_expr(bi, nil),
                                         c_string(me.name)])
                    }
                    return swim_fmt("SwimGetMember(%s, %s)",
                                    [try self.gen_expr(bi, nil),
                                     c_string(me.name)])
                }
            }
            let ty = self.type_name_of_expr(me.base!)
            if ty != nil {
                var info: TypeInfo? = nil
                if ty!.kind == "named" {
                    info = self.reg.types[ty!.name]
                }
                if info != nil && info!.kind == "enum"
                    && info!.enum_case(me.name) != nil {
                    return swim_fmt("SwimEnumCaseVN(%s, %s, 0)",
                                    [try self.ty_desc(ty!),
                                     c_string(me.name)])
                }
                if ty!.kind == "named"
                    && (ty!.name == "Array" || ty!.name == "Dictionary"
                        || ty!.name == "Set" || ty!.name == "Optional") {
                    return swim_fmt("SwimGetStatic(%s, %s)",
                                    [try self.ty_desc(ty!),
                                     c_string(me.name)])
                }
                return swim_fmt("SwimGetStatic(%s, %s)",
                                [try self.ty_desc(ty!), c_string(me.name)])
            }
            if me.optional {
                return swim_fmt("SwimOptionalMember(%s, %s)",
                                [try self.gen_expr(me.base!, nil),
                                 c_string(me.name)])
            }
            return swim_fmt("SwimGetMember(%s, %s)",
                            [try self.gen_expr(me.base!, nil),
                             c_string(me.name)])
        }
        if let se = node as? SubscriptExpr {
            let base = try self.gen_expr(se.base!, nil)
            var argvals: [String] = []
            for a in se.args {
                argvals.append(try self.gen_expr(a.expr!, nil))
            }
            if se.optional {
                return swim_fmt("SwimOptionalSubscriptVN(%s, %d%s)",
                                [base, String(argvals.count),
                                 self.vn_args(argvals)])
            }
            return swim_fmt("SwimSubscriptGetVN(%s, %d%s)",
                            [base, String(argvals.count),
                             self.vn_args(argvals)])
        }
        if let fe = node as? ForceExpr {
            return "SwimUnwrap(" + (try self.gen_expr(fe.operand!, nil)) + ")"
        }
        if let ue = node as? UnaryExpr {
            return swim_fmt("SwimUnary(%s, %s)",
                            [c_string(ue.op),
                             try self.gen_expr(ue.operand!, nil)])
        }
        if let pe = node as? PostfixExpr {
            return swim_fmt("SwimUnary(%s, %s)",
                            [c_string(pe.op),
                             try self.gen_expr(pe.operand!, nil)])
        }
        if let be = node as? BinaryExpr {
            if be.op == "..." || be.op == "..<" {
                let lo = try self.gen_expr(be.left!, nil)
                let hi = try self.gen_expr(be.right!, nil)
                return swim_fmt("SwimRangeFrom(%s, %s, %d)",
                                [lo, hi, be.op == "..." ? "1" : "0"])
            }
            if be.op == "??" {
                let left = try self.gen_expr(be.left!, nil)
                let right = try self.gen_expr(be.right!, nil)
                return swim_fmt("SwimCoalesce(%s, %s)", [left, right])
            }
            var left_expected: Ty? = nil
            var right_expected: Ty? = nil
            if let other = self.expr_static_ty(be.right) {
                if be.left is CaseRefExpr { left_expected = other }
            }
            if let other = self.expr_static_ty(be.left) {
                if be.right is CaseRefExpr { right_expected = other }
            }
            let left = try self.gen_expr(be.left!, left_expected)
            let right = try self.gen_expr(be.right!, right_expected)
            return swim_fmt("SwimBinary(%s, %s, %s)",
                            [c_string(be.op), left, right])
        }
        if let ce = node as? CastExpr {
            var mode = "2"
            if ce.mode == "as" {
                mode = "2"
            } else if ce.mode == "as?" {
                mode = "1"
            } else if ce.mode == "as!" {
                mode = "2"
            }
            return swim_fmt("SwimCast(%s, %s, %d)",
                            [try self.gen_expr(ce.expr!, nil),
                             try self.ty_desc(self.resolve_ty(ce.ty)), mode])
        }
        if let tce = node as? TypeCheckExpr {
            return swim_fmt("SwimCast(%s, %s, 0)",
                            [try self.gen_expr(tce.expr!, nil),
                             try self.ty_desc(self.resolve_ty(tce.ty))])
        }
        if let cl = node as? ClosureExpr {
            return try self.gen_closure(cl, expected)
        }
        if let al = node as? ArrayLit {
            var items: [String] = []
            for i in al.items {
                items.append(try self.gen_expr(i, nil))
            }
            var elem_desc = "NULL"
            if expected != nil && expected!.kind == "array" {
                elem_desc = try self.ty_desc(expected!.elem)
            }
            return swim_fmt("SwimArrayFromVN(%d, %s%s)",
                            [String(items.count), elem_desc,
                             self.vn_args(items)])
        }
        if let dl = node as? DictLit {
            // Every key is evaluated first, then every value.
            var keys: [String] = []
            var values: [String] = []
            for pair in dl.pairs {
                keys.append(try self.gen_expr(pair.key!, nil))
            }
            for pair in dl.pairs {
                values.append(try self.gen_expr(pair.value!, nil))
            }
            var key_desc = "NULL"
            var value_desc = "NULL"
            if expected != nil && expected!.kind == "dict" {
                key_desc = try self.ty_desc(expected!.key)
                value_desc = try self.ty_desc(expected!.value)
            }
            var all: [String] = []
            for k in keys {
                all.append(k)
            }
            for v in values {
                all.append(v)
            }
            return swim_fmt("SwimDictFromVN(%d, %s, %s%s)",
                            [String(keys.count), key_desc, value_desc,
                             self.vn_args(all)])
        }
        if let tl = node as? TupleLit {
            var items: [String] = []
            for item in tl.items {
                items.append(try self.gen_expr(item.expr!, nil))
            }
            var labels: [String] = []
            for (i, item) in tl.items.enumerated() {
                labels.append(item.label ?? String(i))
            }
            var types: [Ty] = []
            for _ in tl.items {
                types.append(UNKNOWN)
            }
            var tuple_ty = Ty()
            tuple_ty.kind = "tuple"
            tuple_ty.args = types
            tuple_ty.labels = labels
            let desc = try self.ty_desc(tuple_ty)
            return swim_fmt("SwimCoerce(SwimTupleFromVN(%d%s), %s)",
                            [String(items.count), self.vn_args(items), desc])
        }
        if let cre = node as? CaseRefExpr {
            var vals: [String] = []
            for arg in cre.args {
                vals.append(try self.gen_expr(arg.expr!, nil))
            }
            var target = expected
            if target != nil && target!.kind == "optional" {
                target = unwrap_optional(target!)
            }
            if target != nil && target!.kind == "named" {
                if let info = self.reg.types[target!.name] {
                    if info.kind == "enum"
                        && info.enum_case(cre.name) != nil {
                        return swim_fmt("SwimEnumCaseVN(%s, %s, %d%s)",
                                        [try self.ty_desc(target!),
                                         c_string(cre.name),
                                         String(vals.count),
                                         self.vn_args(vals)])
                    }
                }
            }
            return swim_fmt("SwimEnumCaseAnyVN(%s, %d%s)",
                            [c_string(cre.name), String(vals.count),
                             self.vn_args(vals)])
        }
        if let gre = node as? GenericRefExpr {
            let ty = self.ty_of_name(gre.name)
            if ty != nil {
                return "SwimTypeValue(" + (try self.ty_desc(ty!)) + ")"
            }
            try self.error(swim_fmt("unknown type '%s'", [gre.name]), node)
        }
        if let asg = node as? AssignExpr {
            try self.gen_assign(asg.target!, asg.op, asg.value!)
            return "SwimVoid()"
        }
        try self.error(swim_fmt("unsupported expression: %s",
                                [type_name_of(node)]), node)
        return "SwimVoid()"
    }

    func string_literal(_ node: StringLit, _ expected: Ty?) throws -> String {
        if expected != nil && expected!.kind == "char" {
            if node.parts.count == 1 && node.parts[0].kind == "text" {
                let text = node.parts[0].text
                if text.count == 1 {
                    return swim_fmt("SwimChar(%d)",
                                    [String(Int(text[0]) & 0xFF)])
                }
            }
        }
        var parts: [String] = []
        for part in node.parts {
            if part.kind == "text" {
                if !part.text.isEmpty {
                    parts.append("SwimCStr(" + c_string(part.text) + ")")
                }
            } else {
                parts.append("SwimStr("
                    + (try self.gen_expr(part.expr!, nil)) + ")")
            }
        }
        if parts.isEmpty {
            return "SwimCStr(\"\")"
        }
        if parts.count == 1 {
            return parts[0]
        }
        return swim_fmt("SwimConcat(%d, %s)",
                        [String(parts.count), parts.joined(separator: ", ")])
    }

    func magic_literal(_ node: MagicLit) -> String {
        if node.kind == "file" {
            let parts = self.filename.components(separatedBy: "/")
            var base = self.filename
            if !parts.isEmpty {
                base = parts[parts.count - 1]
            }
            return "SwimCStr(" + c_string(base) + ")"
        }
        if node.kind == "line" {
            return swim_fmt("SwimInt(%d)", [String(node.line)])
        }
        if node.kind == "column" {
            return swim_fmt("SwimInt(%d)", [String(node.col)])
        }
        var name = self.ctx.proc_name.isEmpty ? "main" : self.ctx.proc_name
        if name != "main" && !name.hasSuffix("()") {
            name += "()"
        }
        return "SwimCStr(" + c_string(name) + ")"
    }

    func gen_local_func(_ decl: FuncDecl) throws {
        var ctx = self.ctx
        var params: [JobParam] = []
        for p in decl.params {
            var ty = self.resolve_ty(p.ty)
            if p.is_variadic {
                ty = Ty.array(ty)
            }
            let jp = JobParam()
            jp.name = p.name
            jp.ty = ty
            jp.label = p.label
            jp.is_inout = is_inout_type(p.ty)
            jp.is_variadic = p.is_variadic
            jp.`default` = p.`default`
            params.append(jp)
        }
        var ret_ty = VOID
        if decl.ret != nil {
            ret_ty = self.resolve_ty(decl.ret)
        }
        let job = Job()
        job.cname = self.new_cname(decl.name)
        job.kind = "closure"
        job.params = params
        job.body = decl.body
        job.ret_ty = ret_ty
        job.parent_ctx = ctx
        job.closure_has_return = true
        let saved = self.ctx
        try self.emit_job(job)
        self.ctx = saved
        ctx = self.ctx
        let slot = ctx.slot_for_node(decl)
        let ref = VarRef("localfn", slot, 0, UNKNOWN, decl)
        ctx.bind(decl.name, ref)
        ctx.line(swim_fmt("SwimFrameSet(__fr, %d, SwimMakeClosure(%s, __fr));",
                          [String(slot), job.cname]))
    }
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------
func generate(_ module: Module, _ registry: Registry,
              _ filename: String = "<input>") throws -> String {
    let gen = CGen(module, registry, filename)
    try gen.collect()
    return try gen.emit()
}

// `op[:-1]` for a compound assignment operator (`+=` -> `+`).
func binary_op(_ op: String) -> String {
    if op.isEmpty {
        return op
    }
    return String(op.dropLast(1))
}

// ---------------------------------------------------------------------------
// AST helpers used by diagnostics and by `max_implicit_param`
// ---------------------------------------------------------------------------
func is_all_digits(_ text: String) -> Bool {
    if text.isEmpty {
        return false
    }
    for ch in text {
        let b = Int(ch)
        if b < 0x30 || b > 0x39 {
            return false
        }
    }
    return true
}

// The node's class name, for the unsupported-node diagnostics.
func type_name_of(_ node: Node) -> String {
    if node is Module { return "Module" }
    if node is NamedType { return "NamedType" }
    if node is ArrayType { return "ArrayType" }
    if node is DictType { return "DictType" }
    if node is OptionalType { return "OptionalType" }
    if node is TupleType { return "TupleType" }
    if node is FuncType { return "FuncType" }
    if node is InoutType { return "InoutType" }
    if node is IntLit { return "IntLit" }
    if node is FloatLit { return "FloatLit" }
    if node is BoolLit { return "BoolLit" }
    if node is StringLit { return "StringLit" }
    if node is NilLit { return "NilLit" }
    if node is MagicLit { return "MagicLit" }
    if node is Ident { return "Ident" }
    if node is SelfExpr { return "SelfExpr" }
    if node is SuperExpr { return "SuperExpr" }
    if node is MemberExpr { return "MemberExpr" }
    if node is CallExpr { return "CallExpr" }
    if node is SubscriptExpr { return "SubscriptExpr" }
    if node is BinaryExpr { return "BinaryExpr" }
    if node is UnaryExpr { return "UnaryExpr" }
    if node is TernaryExpr { return "TernaryExpr" }
    if node is ForceExpr { return "ForceExpr" }
    if node is ClosureExpr { return "ClosureExpr" }
    if node is ArrayLit { return "ArrayLit" }
    if node is DictLit { return "DictLit" }
    if node is TupleLit { return "TupleLit" }
    if node is CastExpr { return "CastExpr" }
    if node is TypeCheckExpr { return "TypeCheckExpr" }
    if node is TryExpr { return "TryExpr" }
    if node is GenericRefExpr { return "GenericRefExpr" }
    if node is CaseRefExpr { return "CaseRefExpr" }
    if node is AssignExpr { return "AssignExpr" }
    if node is PostfixExpr { return "PostfixExpr" }
    if node is WildcardPattern { return "WildcardPattern" }
    if node is LiteralPattern { return "LiteralPattern" }
    if node is RangePattern { return "RangePattern" }
    if node is IsPattern { return "IsPattern" }
    if node is BindingPattern { return "BindingPattern" }
    if node is EnumCasePattern { return "EnumCasePattern" }
    if node is CondBinding { return "CondBinding" }
    if node is CondExpr { return "CondExpr" }
    if node is CaseCond { return "CaseCond" }
    if node is ExprStmt { return "ExprStmt" }
    if node is VarStmt { return "VarStmt" }
    if node is IfStmt { return "IfStmt" }
    if node is GuardStmt { return "GuardStmt" }
    if node is WhileStmt { return "WhileStmt" }
    if node is RepeatStmt { return "RepeatStmt" }
    if node is ForStmt { return "ForStmt" }
    if node is SwitchStmt { return "SwitchStmt" }
    if node is ReturnStmt { return "ReturnStmt" }
    if node is BreakStmt { return "BreakStmt" }
    if node is ContinueStmt { return "ContinueStmt" }
    if node is FallthroughStmt { return "FallthroughStmt" }
    if node is ThrowStmt { return "ThrowStmt" }
    if node is DeferStmt { return "DeferStmt" }
    if node is DoStmt { return "DoStmt" }
    if node is CatchClause { return "CatchClause" }
    if node is CaseClause { return "CaseClause" }
    if node is LabeledStmt { return "LabeledStmt" }
    if node is ImportDecl { return "ImportDecl" }
    if node is TypeAliasDecl { return "TypeAliasDecl" }
    if node is FuncDecl { return "FuncDecl" }
    if node is OperatorDecl { return "OperatorDecl" }
    if node is PrecedenceGroupDecl { return "PrecedenceGroupDecl" }
    if node is InitDecl { return "InitDecl" }
    if node is DeinitDecl { return "DeinitDecl" }
    if node is AccessorDecl { return "AccessorDecl" }
    if node is VarDecl { return "VarDecl" }
    if node is SubscriptDecl { return "SubscriptDecl" }
    if node is EnumCase { return "EnumCase" }
    if node is StructDecl { return "StructDecl" }
    if node is ClassDecl { return "ClassDecl" }
    if node is EnumDecl { return "EnumDecl" }
    if node is ProtocolDecl { return "ProtocolDecl" }
    if node is ExtensionDecl { return "ExtensionDecl" }
    return "Node"
}

// `max_implicit_param` walks the whole AST collecting `$N` identifiers, which
// become the implicit closure
// parameters `$0`, `$1`, ...  Swim has no reflection, so the traversal is
// spelled out per node kind.  Type-node slots cannot contain identifiers, so
// they are not visited.
func walk_implicit(_ node: Node?, _ highest: Int) -> Int {
    if node == nil {
        return highest
    }
    let n = node!
    var h = highest
    if let id = n as? Ident {
        if id.name.hasPrefix("$") {
            let rest = String(id.name.dropFirst(1))
            if is_all_digits(rest) {
                if let v = Int(rest) {
                    if v > h {
                        h = v
                    }
                }
            }
        }
        return h
    }
    if let x = n as? StringLit {
        for p in x.parts {
            h = walk_implicit(p.expr, h)
        }
        return h
    }
    if let x = n as? MemberExpr {
        return walk_implicit(x.base, h)
    }
    if let x = n as? CallExpr {
        h = walk_implicit(x.callee, h)
        for a in x.args {
            h = walk_implicit(a.expr, h)
        }
        h = walk_implicit(x.trailing_closure, h)
        return h
    }
    if let x = n as? SubscriptExpr {
        h = walk_implicit(x.base, h)
        for a in x.args {
            h = walk_implicit(a.expr, h)
        }
        return h
    }
    if let x = n as? BinaryExpr {
        h = walk_implicit(x.left, h)
        h = walk_implicit(x.right, h)
        return h
    }
    if let x = n as? UnaryExpr {
        return walk_implicit(x.operand, h)
    }
    if let x = n as? PostfixExpr {
        return walk_implicit(x.operand, h)
    }
    if let x = n as? TernaryExpr {
        h = walk_implicit(x.cond, h)
        h = walk_implicit(x.then_expr, h)
        h = walk_implicit(x.else_expr, h)
        return h
    }
    if let x = n as? ForceExpr {
        return walk_implicit(x.operand, h)
    }
    if let x = n as? ClosureExpr {
        for stmt in x.body {
            h = walk_implicit(stmt, h)
        }
        return h
    }
    if let x = n as? ArrayLit {
        for item in x.items {
            h = walk_implicit(item, h)
        }
        return h
    }
    if let x = n as? DictLit {
        for pair in x.pairs {
            h = walk_implicit(pair.key, h)
            h = walk_implicit(pair.value, h)
        }
        return h
    }
    if let x = n as? TupleLit {
        for item in x.items {
            h = walk_implicit(item.expr, h)
        }
        return h
    }
    if let x = n as? CastExpr {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? TypeCheckExpr {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? TryExpr {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? CaseRefExpr {
        for a in x.args {
            h = walk_implicit(a.expr, h)
        }
        return h
    }
    if let x = n as? AssignExpr {
        h = walk_implicit(x.target, h)
        h = walk_implicit(x.value, h)
        return h
    }
    if let x = n as? ExprStmt {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? VarStmt {
        return walk_implicit(x.`init`, h)
    }
    if let x = n as? VarDecl {
        return walk_implicit(x.`init`, h)
    }
    if let x = n as? IfStmt {
        for c in x.conditions {
            h = walk_implicit(c, h)
        }
        for s in x.then_body {
            h = walk_implicit(s, h)
        }
        for s in x.else_body {
            h = walk_implicit(s, h)
        }
        return h
    }
    if let x = n as? GuardStmt {
        for c in x.conditions {
            h = walk_implicit(c, h)
        }
        for s in x.else_body {
            h = walk_implicit(s, h)
        }
        return h
    }
    if let x = n as? WhileStmt {
        for c in x.conditions {
            h = walk_implicit(c, h)
        }
        for s in x.body {
            h = walk_implicit(s, h)
        }
        return h
    }
    if let x = n as? RepeatStmt {
        for s in x.body {
            h = walk_implicit(s, h)
        }
        h = walk_implicit(x.condition, h)
        return h
    }
    if let x = n as? ForStmt {
        h = walk_implicit(x.iterable, h)
        h = walk_implicit(x.where_cond, h)
        h = walk_implicit(x.pattern, h)
        for s in x.body {
            h = walk_implicit(s, h)
        }
        return h
    }
    if let x = n as? SwitchStmt {
        h = walk_implicit(x.subject, h)
        for clause in x.cases {
            for p in clause.patterns {
                h = walk_implicit(p, h)
            }
            h = walk_implicit(clause.where_cond, h)
            for s in clause.body {
                h = walk_implicit(s, h)
            }
        }
        return h
    }
    if let x = n as? ReturnStmt {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? ThrowStmt {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? DeferStmt {
        for s in x.body {
            h = walk_implicit(s, h)
        }
        return h
    }
    if let x = n as? DoStmt {
        for s in x.body {
            h = walk_implicit(s, h)
        }
        for clause in x.catches {
            for p in clause.patterns {
                h = walk_implicit(p, h)
            }
            for s in clause.body {
                h = walk_implicit(s, h)
            }
        }
        return h
    }
    if let x = n as? LabeledStmt {
        return walk_implicit(x.stmt, h)
    }
    if let x = n as? LiteralPattern {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? RangePattern {
        h = walk_implicit(x.low, h)
        h = walk_implicit(x.high, h)
        return h
    }
    if let x = n as? CondBinding {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? CondExpr {
        return walk_implicit(x.expr, h)
    }
    if let x = n as? CaseCond {
        h = walk_implicit(x.pattern, h)
        h = walk_implicit(x.expr, h)
        return h
    }
    if let x = n as? FuncDecl {
        for p in x.params {
            h = walk_implicit(p.`default`, h)
        }
        for s in x.body {
            h = walk_implicit(s, h)
        }
        return h
    }
    return h
}
