// types_smoke.sw -- differential dump of the self-hosted type registry (M3).
//
// Builds one representative AST fixture *by hand* (no parser involved), runs
// `build_registry` over it, then prints the canonical registry dump.  The
// fixture covers structs, classes with inheritance, enums with
// explicit/implicit raw values and associated values, protocols (and protocol
// extensions), extensions of a struct/class/protocol/Array/Dictionary/Int,
// free functions (labels, overloads, generics, variadics, operators), global
// variables, typealiases (including a generic one), computed and static
// properties, subscripts, mutating/static members, failable initializers,
// property observers, weak/unowned stored properties, `deinit`, nested types
// and a `@main` struct.  The program also reports the diagnostics of a list of
// invalid modules (`ERROR` lines).
//
// ---------------------------------------------------------------------------
// Canonical registry dump format
// ---------------------------------------------------------------------------
// One record per line, fields separated by single spaces, strings escaped
// byte-wise as required by docs/bootstrap.md section 5 (printable ASCII
// 0x20-0x7E verbatim except backslash, every other byte as `\xHH` uppercased).
// `-` marks an empty or absent value.  `<ty>` is the `ty_to_str` rendering.
//
//     TYPE <name> kind=<struct|class|enum|protocol> super=<name|-> conforms=<a,b|-> generic=<name:constr,...|->
//     FIELD <type> <field> ty=<ty> let=<0|1> static=<0|1> weak=<0|1> unowned=<0|1> observed=<0|1> order=<n>
//     METHOD <type> <name> labels=<a,b|-> params=<ty,...|-> ret=<ty> static=<0|1> mutating=<0|1> init=<0|1> failable=<0|1> throws=<0|1>
//     PROP <type> <name> ty=<ty> static=<0|1>
//     SUBSCRIPT <type> params=<ty,...|-> ret=<ty> static=<0|1> setter=<0|1>
//     CASE <type> <name> assoc=<name:ty,...|-> raw=<...|-> has_assoc=<0|1>
//     GLOBALFN <name> labels=<a,b|-> ret=<ty> params=<ty,...|-> throws=<0|1>
//     GLOBALVAR <name> ty=<ty>
//     OPERATOR <fixity> <symbol> name=<name> static=<0|1>
//     EXT <target> methods=<a,b|-> static=<a,b|-> props=<a,b|-> inits=<n> subscripts=<n>
//     ALIAS <name> ty=<ty>
//     PROBE <query> <type> [<member>] ...
//     ERROR <case> line=<n|-> col=<n|-> msg=<message>
//
// Details:
//
// * `conforms` keeps declaration order *and duplicates* (an enum's
//   conformances are appended twice, see `Registry._fill_type`/`_fill_enum`).
// * `generic` renders each parameter as `name:constraint` with `&` between
//   several constraints, `-` when the parameter is unconstrained.
// * `labels` uses `_` for an unlabelled parameter.
// * `raw` is `int:<n>` for an implicit integer raw value, `str:<name>` for an
//   implicit string raw value, `expr:<Kind>:<text>` for an explicit raw value
//   expression, and `-` for no raw value.
// * `PROBE` lines record the answers of the registry lookup API on names taken
//   from the registry itself, so the same harness works on the real corpus.
// * `ERROR` lines record the diagnostic of every invalid module; `msg=<no
//   error>` marks the accepted edge case `class Bad: SomeProtocol`, which
//   becomes a conformance instead of a superclass.
//
// Record groups are emitted in this order, sorted within each group:
//
// 1. `TYPE` lines, sorted by name;
// 2. for each type in name order: `FIELD` (by `order` then line, so equal
//    `order` values stay deterministic), `METHOD`, `PROP`, `SUBSCRIPT`,
//    `CASE` lines, each sorted as text ("by name, then signature");
// 3. `GLOBALFN`, `GLOBALVAR`, `OPERATOR`, `EXT`, `ALIAS` lines, sorted as text;
// 4. `PROBE` lines, sorted as text;
// 5. `ERROR` lines, in the fixed order of `error_case_names()` (the program
//    appends these after `dump_registry`; the function itself is registry-only
//    so that it stays reusable for the real corpus).

import ast
import errors
import types

// ---------------------------------------------------------------------------
// Fixture construction helpers
// ---------------------------------------------------------------------------

func named(_ name: String, _ args: [TypeNode] = []) -> NamedType {
    let out = NamedType()
    out.name = name
    out.args = args
    return out
}

func array_of(_ elem: TypeNode) -> ArrayType {
    let out = ArrayType()
    out.elem = elem
    return out
}

func optional_of(_ inner: TypeNode) -> OptionalType {
    let out = OptionalType()
    out.inner = inner
    return out
}

func func_type(_ params: [TypeNode], _ ret: TypeNode) -> FuncType {
    let out = FuncType()
    out.params = params
    out.ret = ret
    return out
}

func inout_param(_ name: String, _ inner: TypeNode) -> Param {
    let wrapped = InoutType()
    wrapped.inner = inner
    let out = Param()
    out.name = name
    out.ty = wrapped
    out.is_inout = true
    return out
}

func dict_of(_ key: TypeNode, _ value: TypeNode) -> DictType {
    let out = DictType()
    out.key = key
    out.value = value
    return out
}

func gp(_ name: String, _ constraints: [String] = []) -> AstGenericParam {
    let out = AstGenericParam()
    out.name = name
    out.constraints = constraints
    return out
}

func mk_param(_ name: String, _ ty: TypeNode?,
              _ label: String? = nil) -> Param {
    let out = Param()
    out.name = name
    out.ty = ty
    out.label = label
    return out
}

func variadic_param(_ name: String, _ ty: TypeNode) -> Param {
    let out = Param()
    out.name = name
    out.ty = ty
    out.is_variadic = true
    return out
}

func accessor(_ kind: String) -> AccessorDecl {
    let out = AccessorDecl()
    out.kind = kind
    return out
}

func mk_func(_ name: String, _ params: [Param] = [],
             _ ret: TypeNode? = nil, _ modifiers: [String] = [],
             _ attributes: [String] = [],
             _ generics: [AstGenericParam] = [],
             _ is_operator: Bool = false,
             _ fixity: String? = nil) -> FuncDecl {
    let out = FuncDecl()
    out.name = name
    out.params = params
    out.ret = ret
    out.modifiers = modifiers
    out.attributes = attributes
    out.generic_params = generics
    out.is_operator = is_operator
    out.fixity = fixity
    return out
}

func mk_var(_ name: String, _ ty: TypeNode? = nil, _ is_let: Bool = false,
            _ init_expr: Expr? = nil,
            _ accessors: [AccessorDecl] = [],
            _ modifiers: [String] = [],
            _ attributes: [String] = []) -> VarDecl {
    let out = VarDecl()
    out.name = name
    out.ty = ty
    out.is_let = is_let
    out.`init` = init_expr
    out.accessors = accessors
    out.modifiers = modifiers
    out.attributes = attributes
    return out
}

func mk_init(_ params: [Param], _ failable: Bool = false,
             _ failable_mode: String? = nil) -> InitDecl {
    let out = InitDecl()
    out.params = params
    out.failable = failable
    out.failable_mode = failable_mode
    return out
}

func mk_subscript(_ params: [Param], _ ret: TypeNode,
                  _ accessors: [AccessorDecl]) -> SubscriptDecl {
    let out = SubscriptDecl()
    out.params = params
    out.ret = ret
    out.accessors = accessors
    return out
}

func mk_case(_ name: String, _ assoc: [Param] = [],
             _ raw: Expr? = nil) -> EnumCase {
    let out = EnumCase()
    out.name = name
    out.assoc_params = assoc
    out.raw_value = raw
    return out
}

func int_lit(_ text: String) -> IntLit {
    let out = IntLit()
    out.text = text
    return out
}

func float_lit(_ text: String) -> FloatLit {
    let out = FloatLit()
    out.text = text
    return out
}

func str_lit(_ text: String) -> StringLit {
    let part = AstStringPart()
    part.kind = "text"
    part.text = text
    let out = StringLit()
    out.parts = [part]
    return out
}

func tuple_type(_ labels: [String], _ types: [TypeNode]) -> TupleType {
    let out = TupleType()
    var i = 0
    while i < types.count {
        let element = AstTupleElem()
        if i < labels.count { element.label = labels[i] }
        element.ty = types[i]
        out.elements.append(element)
        i += 1
    }
    return out
}

// ---------------------------------------------------------------------------
// The hand-built fixture
// ---------------------------------------------------------------------------

func build_fixture() -> Module {
    let module = Module()
    module.filename = "fixture.sw"

    // --- typealiases ------------------------------------------------------
    let int_pair = TypeAliasDecl()
    int_pair.name = "IntPair"
    int_pair.ty = tuple_type(["first", "second"],
                             [named("Int"), named("String")])

    let boxed = TypeAliasDecl()
    boxed.name = "Boxed"
    boxed.generic_params = [gp("T")]
    boxed.ty = named("Array", [named("T")])

    // --- protocols --------------------------------------------------------
    let shape_protocol = ProtocolDecl()
    shape_protocol.name = "Shape"
    shape_protocol.inherits = ["Equatable"]
    shape_protocol.members = [
        mk_func("area", [], named("Double")),
        mk_var("name", named("String"), false, nil, [accessor("get")]),
        mk_subscript([mk_param("index", named("Int"))], named("Int"),
                     [accessor("get")]),
    ]

    // --- struct Point -----------------------------------------------------
    let point = StructDecl()
    point.name = "Point"
    point.conformances = ["Equatable"]
    point.members = [
        mk_var("x", named("Int")),
        mk_var("y", named("Int"), false, int_lit("0")),
        mk_var("id", named("Int"), true),
        mk_var("description", named("String"), false, nil, [accessor("get")]),
        mk_var("scaled", named("Double"), false, nil,
               [accessor("get"), accessor("set")]),
        mk_var("origin", named("Point"), true, int_lit("0"), [], ["static"]),
        mk_var("unit", named("Point"), false, nil, [accessor("get")],
               ["static"]),
        mk_func("length_squared", [], named("Int")),
        mk_func("move", [mk_param("dx", named("Int")),
                         mk_param("dy", named("Int"))], nil, ["mutating"]),
        mk_func("cast", [mk_param("value", named("T"))], named("T"), [],
                [], [gp("T", ["Equatable"])]),
        mk_func("sum", [variadic_param("values", named("Int"))],
                named("Int")),
        mk_init([mk_param("x", named("Int")), mk_param("id", named("Int"))]),
        mk_init([mk_param("text", named("String"))], true, "?"),
        mk_subscript([mk_param("index", named("Int"))], named("Int"),
                     [accessor("get"), accessor("set")]),
    ]

    // --- struct Circle (conforms to the Shape protocol) -------------------
    let circle = StructDecl()
    circle.name = "Circle"
    circle.conformances = ["Shape"]
    circle.members = [
        mk_var("radius", named("Double")),
        mk_func("area", [], named("Double")),
        mk_var("name", named("String"), false, nil, [accessor("get")]),
        mk_subscript([mk_param("index", named("Int"))], named("Int"),
                     [accessor("get")]),
    ]

    // --- classes ----------------------------------------------------------
    let animal = ClassDecl()
    animal.name = "Animal"
    animal.members = [
        mk_var("name", named("String")),
        mk_var("kind", named("String"), false, nil, [accessor("get")],
               ["class"]),
        mk_init([mk_param("name", named("String"))]),
        mk_func("speak", [], named("String")),
        DeinitDecl(),
        mk_func("make", [mk_param("name", named("String"))],
                named("Animal"), ["static"]),
        mk_var("count", named("Int"), true, int_lit("0"), [], ["static"]),
    ]

    let person = ClassDecl()
    person.name = "Person"
    person.members = [mk_var("pet_count", named("Int"))]

    let dog = ClassDecl()
    dog.name = "Dog"
    dog.superclass = "Animal"
    dog.conformances = ["Equatable"]
    dog.members = [
        mk_var("breed", named("String")),
        mk_var("owner", optional_of(named("Person")), false, nil, [], ["weak"]),
        mk_var("master", named("Person"), false, nil, [], ["unowned"]),
        mk_var("age", named("Int"), false, int_lit("0"),
               [accessor("willSet"), accessor("didSet")]),
        mk_func("speak", [], named("String"), ["override"]),
        mk_init([mk_param("name", named("String")),
                 mk_param("breed", named("String"))]),
    ]

    // --- enums ------------------------------------------------------------
    let direction = EnumDecl()
    direction.name = "Direction"
    direction.raw_type = named("Int")
    direction.conformances = ["Equatable"]
    direction.cases = [
        mk_case("north", [], int_lit("1")),
        mk_case("south"),
        mk_case("east", [], int_lit("0x10")),
        mk_case("west"),
        mk_case("binary", [], int_lit("0b101")),
        mk_case("after_binary"),
        mk_case("plain_zero", [], int_lit("007")),
        mk_case("after_plain"),
    ]
    direction.members = [mk_func("opposite", [], named("Direction"))]

    let suit = EnumDecl()
    suit.name = "Suit"
    suit.raw_type = named("String")
    suit.cases = [
        mk_case("hearts", [], str_lit("h")),
        mk_case("spades"),
    ]

    let shape_kind = EnumDecl()
    shape_kind.name = "ShapeKind"
    shape_kind.cases = [
        mk_case("circle", [mk_param("radius", named("Double"), "radius")]),
        mk_case("rect", [mk_param("width", named("Double"), "width"),
                         mk_param("height", named("Double"), "height")]),
        mk_case("point"),
        mk_case("unlabelled", [mk_param("value", named("Int"))]),
        mk_case("weighted", [], float_lit("1.5")),
    ]

    let parse_error = EnumDecl()
    parse_error.name = "ParseError"
    parse_error.conformances = ["Error"]
    parse_error.cases = [mk_case("bad"), mk_case("worse")]

    // --- generic struct Box ----------------------------------------------
    let box = StructDecl()
    box.name = "Box"
    box.generic_params = [gp("T")]
    box.members = [
        mk_var("value", named("T")),
        mk_func("get", [], named("T")),
        mk_func("make", [mk_param("value", named("T"))],
                named("Box", [named("T")]), ["static"]),
        mk_func("swap", [mk_param("other", named("Box", [named("T")]))],
                nil, ["mutating"]),
        mk_init([mk_param("value", named("T"))]),
    ]

    // --- Zoo: the remaining `resolve_type` branches -----------------------
    let zoo = StructDecl()
    zoo.name = "Zoo"
    zoo.members = [
        mk_var("any_value", named("Any")),
        mk_var("object_value", named("AnyObject")),
        mk_var("nothing", named("Never")),
        mk_var("own", named("Self")),
        mk_var("array_value", named("Array", [named("Int")])),
        mk_var("dict_value", named("Dictionary", [named("String"),
                                                  named("Int")])),
        mk_var("set_value", named("Set", [named("Int")])),
        mk_var("opt_value", named("Optional", [named("Int")])),
        mk_var("imp_value", named("ImplicitlyUnwrappedOptional",
                                  [named("Int")])),
        mk_var("bare_array", named("Array")),
        mk_var("bare_dict", named("Dictionary")),
        mk_var("pair_value", named("IntPair")),
        mk_var("boxed_value", named("Boxed", [named("Int")])),
        mk_var("callback", func_type([named("Int")], named("String"))),
        mk_var("untyped"),
        mk_func("exchange", [inout_param("other", named("Point"))]),
    ]

    // --- nested types -----------------------------------------------------
    let inner = StructDecl()
    inner.name = "Inner"
    inner.members = [mk_var("id", named("ID"))]

    let state = EnumDecl()
    state.name = "State"
    state.cases = [mk_case("idle"), mk_case("running")]

    let outer = StructDecl()
    outer.name = "Outer"
    let outer_alias = TypeAliasDecl()
    outer_alias.name = "ID"
    outer_alias.ty = named("Int")
    outer.members = [
        outer_alias,
        inner,
        state,
        mk_var("inner", named("Inner")),
        mk_var("state", named("State")),
    ]

    // --- extensions -------------------------------------------------------
    let ext_point = ExtensionDecl()
    ext_point.target = named("Point")
    ext_point.conformances = ["CustomStringConvertible"]
    ext_point.members = [
        mk_func("ext_method", [], named("String")),
        mk_var("ext_prop", named("Int"), false, nil, [accessor("get")]),
        mk_init([mk_param("text", named("String"))]),
        mk_subscript([mk_param("row", named("Int"))], named("String"),
                     [accessor("get")]),
    ]

    let ext_dog = ExtensionDecl()
    ext_dog.target = named("Dog")
    ext_dog.members = [
        mk_func("fetch", [], named("String")),
        mk_func("build", [], named("Dog"), ["static"]),
    ]

    let ext_shape = ExtensionDecl()
    ext_shape.target = named("Shape")
    ext_shape.members = [
        mk_func("describe_shape", [mk_param("shape", named("Shape"))],
                named("String")),
    ]

    let ext_array = ExtensionDecl()
    ext_array.target = array_of(named("Int"))
    ext_array.members = [
        mk_func("second", [mk_param("index", named("Int"))], named("Int")),
    ]

    let ext_dict = ExtensionDecl()
    ext_dict.target = dict_of(named("String"), named("Int"))
    ext_dict.members = [
        mk_func("keys_sorted", [], array_of(named("String"))),
    ]

    let ext_box = ExtensionDecl()
    ext_box.target = named("Box")
    ext_box.members = [
        mk_func("peek", [], optional_of(named("T"))),
    ]

    let ext_int = ExtensionDecl()
    ext_int.target = named("Int")
    ext_int.members = [
        mk_func("zero", [], named("Int"), ["static"]),
        mk_func("doubled", [], named("Int")),
    ]

    // --- free functions ---------------------------------------------------
    let add = mk_func("add", [mk_param("a", named("Int")),
                              mk_param("b", named("Int"))], named("Int"))
    let greet = mk_func("greet", [mk_param("name", named("String")),
                                  mk_param("city", named("String"), "from")],
                        named("String"))
    let identity = mk_func("identity", [mk_param("value", named("T"))],
                           named("T"), [], [], [gp("T")])
    let show_int = mk_func("show", [mk_param("x", named("Int"))],
                           named("String"))
    let show_string = mk_func("show", [mk_param("x", named("String"))],
                              named("String"))
    let totals = mk_func("totals",
                         [variadic_param("values", named("Double"))],
                         named("Double"))
    let power = mk_func("**", [mk_param("base", named("Int")),
                               mk_param("power", named("Int"))],
                        named("Int"), [], [], [], true, "infix")
    let percent = mk_func("%%", [mk_param("value", named("Int"))],
                          named("Int"), [], [], [], true, "prefix")

    // --- global variables -------------------------------------------------
    let counter = mk_var("counter", named("Int"), false, int_lit("0"))
    let greeting = mk_var("greeting", named("String"), true)
    let total = mk_var("total", nil, false, int_lit("0"))

    // --- @main ------------------------------------------------------------
    let app = StructDecl()
    app.name = "App"
    app.attributes = ["main"]
    app.members = [mk_func("main", [], nil, ["static"])]

    module.decls = [
        int_pair, boxed,
        shape_protocol, point, circle,
        animal, person, dog,
        direction, suit, shape_kind, parse_error,
        box, zoo, outer,
        ext_point, ext_dog, ext_shape, ext_array, ext_dict, ext_int, ext_box,
        add, greet, identity, show_int, show_string, totals, power, percent,
        counter, greeting, total,
        app,
    ]
    return module
}

// ---------------------------------------------------------------------------
// Canonical dump helpers
// ---------------------------------------------------------------------------

func dump_flag(_ value: Bool) -> String {
    return value ? "1" : "0"
}

func dump_list(_ items: [String]) -> String {
    if items.isEmpty { return "-" }
    return items.joined(separator: ",")
}

func dump_ty(_ ty: Ty) -> String {
    return astEscapeString(ty_to_str(ty))
}

func dump_opt_ty(_ ty: Ty?) -> String {
    if ty == nil { return "-" }
    return dump_ty(ty!)
}

func dump_expr_text(_ node: Expr) -> String {
    if let int_lit_node = node as? IntLit {
        return "IntLit:" + astEscapeString(int_lit_node.text)
    }
    if let float_lit_node = node as? FloatLit {
        return "FloatLit:" + astEscapeString(float_lit_node.text)
    }
    if let string_lit_node = node as? StringLit {
        var text = ""
        for part in string_lit_node.parts {
            if part.kind == "text" { text += part.text }
        }
        return "StringLit:" + astEscapeString(text)
    }
    if let bool_lit_node = node as? BoolLit {
        return "BoolLit:" + dump_flag(bool_lit_node.value)
    }
    if let ident_node = node as? Ident {
        return "Ident:" + astEscapeString(ident_node.name)
    }
    return node.kindName() + ":"
}

func dump_raw(_ value: EnumRawValue?) -> String {
    if value == nil { return "-" }
    let raw = value!
    if raw.kind == "int" { return "int:" + String(raw.int_value) }
    if raw.kind == "string" { return "str:" + astEscapeString(raw.string_value) }
    if let expr = raw.expr { return "expr:" + dump_expr_text(expr) }
    return "expr:"
}

func dump_generic_params(_ params: [AstGenericParam]) -> String {
    var out: [String] = []
    for param in params {
        var cons: [String] = []
        for constraint in param.constraints {
            cons.append(astEscapeString(constraint))
        }
        var cons_text = "-"
        if !cons.isEmpty { cons_text = cons.joined(separator: "&") }
        out.append(astEscapeString(param.name) + ":" + cons_text)
    }
    return dump_list(out)
}

func dump_labels(_ params: [Param]) -> String {
    var out: [String] = []
    for param in params {
        var label = "_"
        if let explicit = param.label { label = explicit }
        out.append(astEscapeString(label))
    }
    return dump_list(out)
}

func pad_order(_ value: Int) -> String {
    var text = String(value)
    while text.count < 8 {
        text = "0" + text
    }
    return text
}

// A rendered record plus its sort key (Swim has no sortable tuples).
class DumpRecord {
    var key: String = ""
    var line: String = ""
}

func mk_record(_ key: String, _ line: String) -> DumpRecord {
    let out = DumpRecord()
    out.key = key
    out.line = line
    return out
}

func sort_records(_ records: [DumpRecord]) -> [String] {
    var copy = records
    copy.sort { $0.key < $1.key }
    var out: [String] = []
    for record in copy {
        out.append(record.line)
    }
    return out
}

func sort_lines(_ lines: [String]) -> [String] {
    var copy = lines
    copy.sort()
    return copy
}

func sorted_map_keys<T>(_ table: [String: T]) -> [String] {
    var keys: [String] = []
    for key in table.keys {
        keys.append(key)
    }
    keys.sort()
    return keys
}

// ---------------------------------------------------------------------------
// Record renderers
// ---------------------------------------------------------------------------

func dump_type_line(_ info: TypeInfo) -> String {
    var super_name = "-"
    if let sup = info.superclass {
        super_name = astEscapeString(sup.name)
    }
    var conforms: [String] = []
    for conformance in info.conformances {
        conforms.append(astEscapeString(conformance))
    }
    return "TYPE " + astEscapeString(info.name) + " kind=" + info.kind +
        " super=" + super_name + " conforms=" + dump_list(conforms) +
        " generic=" + dump_generic_params(info.generic_params)
}

func dump_field_line(_ type_name: String, _ info: FieldInfo) -> String {
    return "FIELD " + astEscapeString(type_name) + " " +
        astEscapeString(info.name) + " ty=" + dump_ty(info.ty) +
        " let=" + dump_flag(info.is_let) +
        " static=" + dump_flag(info.is_static) +
        " weak=" + dump_flag(info.weak) +
        " unowned=" + dump_flag(info.unowned) +
        " observed=" + dump_flag(info.is_observed) +
        " order=" + String(info.order)
}

func dump_method_line(_ type_name: String, _ fi: FuncInfo) -> String {
    var params: [String] = []
    for param_ty in fi.param_types {
        params.append(dump_ty(param_ty))
    }
    return "METHOD " + astEscapeString(type_name) + " " +
        astEscapeString(fi.name) + " labels=" + dump_labels(fi.params) +
        " params=" + dump_list(params) + " ret=" + dump_ty(fi.ret) +
        " static=" + dump_flag(fi.is_static) +
        " mutating=" + dump_flag(fi.is_mutating) +
        " init=" + dump_flag(fi.is_init) +
        " failable=" + dump_flag(fi.failable) +
        " throws=" + dump_flag(fi.`throws`)
}

func dump_prop_line(_ type_name: String, _ name: String,
                    _ cp: ComputedProp) -> String {
    return "PROP " + astEscapeString(type_name) + " " +
        astEscapeString(name) + " ty=" + dump_ty(cp.ty) +
        " static=" + dump_flag(cp.is_static)
}

func dump_subscript_line(_ type_name: String,
                         _ si: SubscriptInfo) -> String {
    var params: [String] = []
    for param_ty in si.param_types {
        params.append(dump_ty(param_ty))
    }
    return "SUBSCRIPT " + astEscapeString(type_name) + " params=" +
        dump_list(params) + " ret=" + dump_ty(si.ret) +
        " static=" + dump_flag(si.is_static) +
        " setter=" + dump_flag(si.has_setter())
}

func dump_case_line(_ type_name: String, _ case_info: EnumCaseInfo) -> String {
    var assoc: [String] = []
    for entry in case_info.assoc {
        assoc.append(astEscapeString(entry.name) + ":" + dump_ty(entry.ty))
    }
    return "CASE " + astEscapeString(type_name) + " " +
        astEscapeString(case_info.name) + " assoc=" + dump_list(assoc) +
        " raw=" + dump_raw(case_info.raw_value) +
        " has_assoc=" + dump_flag(case_info.has_assoc)
}

func dump_field_records(_ type_name: String, _ info: TypeInfo) -> [String] {
    var records: [DumpRecord] = []
    for field in info.fields {
        let line = dump_field_line(type_name, field)
        records.append(mk_record(pad_order(field.order) + " " + line, line))
    }
    for (_, value) in info.static_vars {
        if let field = value as? FieldInfo {
            let line = dump_field_line(type_name, field)
            records.append(mk_record(pad_order(field.order) + " " + line,
                                     line))
        }
    }
    return sort_records(records)
}

func dump_method_records(_ type_name: String, _ info: TypeInfo) -> [String] {
    var lines: [String] = []
    for name in info.methods.keys {
        for fi in info.methods[name] ?? [] {
            lines.append(dump_method_line(type_name, fi))
        }
    }
    for name in info.static_funcs.keys {
        for fi in info.static_funcs[name] ?? [] {
            lines.append(dump_method_line(type_name, fi))
        }
    }
    for fi in info.inits {
        lines.append(dump_method_line(type_name, fi))
    }
    return sort_lines(lines)
}

func dump_prop_records(_ type_name: String, _ info: TypeInfo) -> [String] {
    var lines: [String] = []
    for (name, cp) in info.computed {
        lines.append(dump_prop_line(type_name, name, cp))
    }
    for (name, value) in info.static_vars {
        if let cp = value as? ComputedProp {
            lines.append(dump_prop_line(type_name, name, cp))
        }
    }
    return sort_lines(lines)
}

// ---------------------------------------------------------------------------
// The lookup-API probes
// ---------------------------------------------------------------------------

func sorted_type_names(_ reg: Registry) -> [String] {
    var names: [String] = []
    for name in reg.types.keys {
        names.append(name)
    }
    names.sort()
    return names
}

func rets_of(_ funcs: [FuncInfo]) -> [String] {
    var rets: [String] = []
    for fi in funcs {
        rets.append(dump_ty(fi.ret))
    }
    return rets
}

// Primitive-receiver probes: extension lookup for builtin types goes through
// the pseudo-type keys ("Int"/"Array"/"Dictionary") of `Registry._prim_key`.
// The pairs `(tag, member)` are kept in two parallel arrays (Swim has no
// arrays of heterogeneous tuples), so both arrays must stay the same length and
// order.
func primitive_probe_tags() -> [String] {
    return ["int", "int", "array", "dict"]
}

func primitive_probe_members() -> [String] {
    return ["doubled", "zero", "second", "keys_sorted"]
}

func primitive_ty(_ tag: String) -> Ty {
    if tag == "int" { return Ty.prim("int") }
    if tag == "array" { return Ty.array(Ty.prim("int")) }
    if tag == "dict" { return Ty.dict(Ty.prim("string"), Ty.prim("int")) }
    return UNKNOWN
}

// Instance / static method names declared by any extension, sorted.  Probing
// every type with them also covers protocol-extension lookup on conformers.
func extension_static_names(_ reg: Registry) -> [String] {
    var seen: [String] = []
    for target in reg.extensions.keys {
        let ext = reg.extensions[target]!
        for name in ext.static_funcs.keys {
            if !seen.contains(name) { seen.append(name) }
        }
    }
    seen.sort()
    return seen
}

func extension_instance_names(_ reg: Registry) -> [String] {
    var seen: [String] = []
    for target in reg.extensions.keys {
        let ext = reg.extensions[target]!
        for name in ext.methods.keys {
            if !seen.contains(name) { seen.append(name) }
        }
    }
    seen.sort()
    return seen
}

func probe_lines(_ reg: Registry) -> [String] {
    var out: [String] = []
    let ext_methods = extension_instance_names(reg)
    let ext_statics = extension_static_names(reg)
    for type_name in sorted_type_names(reg) {
        let info = reg.types[type_name]!
        var generic_args: [Ty] = []
        var gi = 0
        while gi < info.generic_params.count {
            generic_args.append(Ty.prim("int"))
            gi += 1
        }
        let named_ty = Ty.named(type_name, generic_args)
        let env = reg.type_args_env(named_ty)
        var env_parts: [String] = []
        for (key, value) in env {
            env_parts.append(astEscapeString(key) + "=" + dump_ty(value))
        }
        out.append("PROBE type_args " + astEscapeString(type_name) +
                   " env=" + dump_list(env_parts))
        var chain: [String] = []
        for ancestor in info.ancestors() {
            chain.append(astEscapeString(ancestor.name))
        }
        out.append("PROBE ancestors " + astEscapeString(type_name) +
                   " chain=" + dump_list(chain))
        let genv = info.generic_env()
        var genv_parts: [String] = []
        for (key, value) in genv {
            genv_parts.append(astEscapeString(key) + "=" + dump_ty(value))
        }
        out.append("PROBE generic_env " + astEscapeString(type_name) +
                   " env=" + dump_list(genv_parts))
        out.append("PROBE memberwise " + astEscapeString(type_name) + " " +
                   dump_flag(reg.has_synthesized_memberwise_init(info)))
        out.append("PROBE is_error " + astEscapeString(type_name) + " " +
                   dump_flag(reg.is_error_type(named_ty)))
        let inits = reg.find_inits(named_ty)
        out.append("PROBE find_inits " + astEscapeString(type_name) +
                   " n=" + String(inits.count) +
                   " rets=" + dump_list(rets_of(inits)))
        let subs = reg.find_subscripts(named_ty)
        var sub_rets: [String] = []
        for si in subs {
            sub_rets.append(dump_ty(si.ret))
        }
        out.append("PROBE find_subscripts " + astEscapeString(type_name) +
                   " n=" + String(subs.count) +
                   " rets=" + dump_list(sub_rets))
        var field_names: [String] = []
        for field in info.fields {
            if !field_names.contains(field.name) {
                field_names.append(field.name)
            }
        }
        field_names.sort()
        for field_name in field_names {
            out.append("PROBE field_type " + astEscapeString(type_name) + " " +
                       astEscapeString(field_name) +
                       " ty=" + dump_opt_ty(reg.field_type(named_ty,
                                                           field_name)))
        }
        for method_name in sorted_map_keys(info.methods) {
            let found = reg.find_methods(named_ty, method_name)
            out.append("PROBE find_methods " + astEscapeString(type_name) +
                       " " + astEscapeString(method_name) +
                       " n=" + String(found.count) +
                       " rets=" + dump_list(rets_of(found)))
        }
        for method_name in sorted_map_keys(info.static_funcs) {
            let found = reg.find_static_methods(named_ty, method_name)
            out.append("PROBE find_static_methods " +
                       astEscapeString(type_name) + " " +
                       astEscapeString(method_name) +
                       " n=" + String(found.count) +
                       " rets=" + dump_list(rets_of(found)))
        }
        for member in ext_methods {
            let found = reg.find_methods(named_ty, member)
            out.append("PROBE ext_find_methods " + astEscapeString(type_name) +
                       " " + astEscapeString(member) +
                       " n=" + String(found.count) +
                       " rets=" + dump_list(rets_of(found)))
        }
        for member in ext_statics {
            let found = reg.find_static_methods(named_ty, member)
            out.append("PROBE ext_find_static_methods " +
                       astEscapeString(type_name) + " " +
                       astEscapeString(member) +
                       " n=" + String(found.count) +
                       " rets=" + dump_list(rets_of(found)))
        }
        let prop_names = sorted_map_keys(info.computed)
        for prop_name in prop_names {
            let cp = reg.computed_prop(named_ty, prop_name)
            var ty_text = "-"
            if cp != nil { ty_text = dump_ty(cp!.ty) }
            out.append("PROBE computed_prop " + astEscapeString(type_name) +
                       " " + astEscapeString(prop_name) + " ty=" + ty_text)
        }
    }
    for func_name in sorted_map_keys(reg.global_funcs) {
        let found = reg.find_functions(func_name)
        out.append("PROBE find_functions " + astEscapeString(func_name) +
                   " n=" + String(found.count) +
                   " rets=" + dump_list(rets_of(found)))
    }
    var operator_keys: [String] = []
    for key in reg.operators.keys {
        operator_keys.append(key)
    }
    operator_keys.sort()
    for key in operator_keys {
        let parts = key.components(separatedBy: " ")
        var fixity = key
        var symbol = ""
        if parts.count >= 2 {
            fixity = parts[0]
            symbol = parts[1]
        }
        let found = reg.find_operators(fixity, symbol)
        out.append("PROBE find_operators " + astEscapeString(fixity) + " " +
                   astEscapeString(symbol) + " n=" + String(found.count) +
                   " rets=" + dump_list(rets_of(found)))
    }
    var main_name = "-"
    if reg.main_type != nil { main_name = astEscapeString(reg.main_type!) }
    out.append("PROBE main_type name=" + main_name)
    let probe_tags = primitive_probe_tags()
    let probe_members = primitive_probe_members()
    var pi = 0
    while pi < probe_tags.count && pi < probe_members.count {
        let tag = probe_tags[pi]
        let member = probe_members[pi]
        let prim = primitive_ty(tag)
        let found = reg.find_methods(prim, member)
        out.append("PROBE find_methods prim=" + tag + " " +
                   astEscapeString(member) + " n=" + String(found.count) +
                   " rets=" + dump_list(rets_of(found)))
        let statics = reg.find_static_methods(prim, member)
        out.append("PROBE find_static_methods prim=" + tag + " " +
                   astEscapeString(member) + " n=" + String(statics.count) +
                   " rets=" + dump_list(rets_of(statics)))
        pi += 1
    }
    return sort_lines(out)
}

// ---------------------------------------------------------------------------
// The canonical registry dump
// ---------------------------------------------------------------------------

func dump_registry(_ reg: Registry) throws -> [String] {
    var lines: [String] = []
    let type_names = sorted_type_names(reg)

    var type_lines: [String] = []
    for type_name in type_names {
        type_lines.append(dump_type_line(reg.types[type_name]!))
    }
    for line in sort_lines(type_lines) {
        lines.append(line)
    }
    for type_name in type_names {
        let info = reg.types[type_name]!
        for line in dump_field_records(type_name, info) {
            lines.append(line)
        }
        for line in dump_method_records(type_name, info) {
            lines.append(line)
        }
        for line in dump_prop_records(type_name, info) {
            lines.append(line)
        }
        var sub_lines: [String] = []
        for si in info.subscripts {
            sub_lines.append(dump_subscript_line(type_name, si))
        }
        for line in sort_lines(sub_lines) {
            lines.append(line)
        }
        var case_lines: [String] = []
        for case_info in info.enum_cases {
            case_lines.append(dump_case_line(type_name, case_info))
        }
        for line in sort_lines(case_lines) {
            lines.append(line)
        }
    }

    var global_funcs: [String] = []
    for name in reg.global_funcs.keys {
        for fi in reg.global_funcs[name] ?? [] {
            var params: [String] = []
            for param_ty in fi.param_types {
                params.append(dump_ty(param_ty))
            }
            global_funcs.append("GLOBALFN " + astEscapeString(name) +
                                " labels=" + dump_labels(fi.params) +
                                " ret=" + dump_ty(fi.ret) +
                                " params=" + dump_list(params) +
                                " throws=" + dump_flag(fi.`throws`))
        }
    }
    for line in sort_lines(global_funcs) {
        lines.append(line)
    }

    var global_vars: [String] = []
    for name in reg.global_vars.keys {
        let decl = reg.global_vars[name]!
        let ty = try reg.resolve_type(decl.ty, [:])
        global_vars.append("GLOBALVAR " + astEscapeString(name) +
                           " ty=" + dump_ty(ty))
    }
    for line in sort_lines(global_vars) {
        lines.append(line)
    }

    var operator_lines: [String] = []
    for key in reg.operators.keys {
        let parts = key.components(separatedBy: " ")
        var fixity = key
        var symbol = ""
        if parts.count >= 2 {
            fixity = parts[0]
            symbol = parts[1]
        }
        for fi in reg.operators[key] ?? [] {
            operator_lines.append("OPERATOR " + astEscapeString(fixity) + " " +
                                  astEscapeString(symbol) +
                                  " name=" + astEscapeString(fi.name) +
                                  " static=" + dump_flag(fi.is_static))
        }
    }
    for line in sort_lines(operator_lines) {
        lines.append(line)
    }

    var ext_lines: [String] = []
    for target in reg.extensions.keys {
        let ext = reg.extensions[target]!
        var method_names: [String] = []
        for name in ext.methods.keys {
            method_names.append(astEscapeString(name))
        }
        method_names.sort()
        var static_names: [String] = []
        for name in ext.static_funcs.keys {
            static_names.append(astEscapeString(name))
        }
        static_names.sort()
        var prop_names: [String] = []
        for name in ext.computed.keys {
            prop_names.append(astEscapeString(name))
        }
        prop_names.sort()
        ext_lines.append("EXT " + astEscapeString(target) +
                         " methods=" + dump_list(method_names) +
                         " static=" + dump_list(static_names) +
                         " props=" + dump_list(prop_names) +
                         " inits=" + String(ext.inits.count) +
                         " subscripts=" + String(ext.subscripts.count))
    }
    for line in sort_lines(ext_lines) {
        lines.append(line)
    }

    var alias_lines: [String] = []
    for name in reg.aliases.keys {
        let alias = reg.aliases[name]!
        let ty = try reg.resolve_type(alias.ty, [:])
        alias_lines.append("ALIAS " + astEscapeString(name) +
                           " ty=" + dump_ty(ty))
    }
    for line in sort_lines(alias_lines) {
        lines.append(line)
    }

    for line in probe_lines(reg) {
        lines.append(line)
    }
    return lines
}

// ---------------------------------------------------------------------------
// Error cases
// ---------------------------------------------------------------------------

// `var ref: Int?` with the `weak` modifier at top level (rejected in `_build`).
func global_weak_var() -> VarDecl {
    let out = VarDecl()
    out.name = "ref"
    out.ty = optional_of(named("Int"))
    out.modifiers = ["weak"]
    return out
}

func error_case_names() -> [String] {
    return [
        "unsupported_attribute",
        "unknown_protocol",
        "conformance_not_protocol",
        "unknown_superclass",
        "superclass_not_class",
        "protocol_as_superclass",
        "lazy_property",
        "weak_not_class",
        "weak_not_optional",
        "weak_static",
        "weak_let",
        "weak_with_accessors",
        "deinit_in_struct",
        "duplicate_deinit",
        "stored_property_in_extension",
        "observers_in_extension",
        "deinit_in_extension",
        "subscript_without_accessors",
        "subscript_without_accessors_in_extension",
        "unsupported_extension_target",
        "global_weak",
    ]
}

func error_module(_ decls: [Decl]) -> Module {
    let module = Module()
    module.filename = "bad.sw"
    module.decls = decls
    return module
}

func error_case_module(_ name: String) -> Module {
    if name == "unsupported_attribute" {
        let bad = StructDecl()
        bad.name = "Bad"
        bad.attributes = ["propertyWrapper"]
        return error_module([bad])
    }
    if name == "unknown_protocol" {
        let bad = StructDecl()
        bad.name = "Bad"
        bad.conformances = ["Nothing"]
        return error_module([bad])
    }
    if name == "conformance_not_protocol" {
        let plain = StructDecl()
        plain.name = "Plain"
        let bad = StructDecl()
        bad.name = "Bad"
        bad.conformances = ["Plain"]
        return error_module([plain, bad])
    }
    if name == "unknown_superclass" {
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.superclass = "Missing"
        return error_module([bad])
    }
    if name == "superclass_not_class" {
        let plain = StructDecl()
        plain.name = "Plain"
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.superclass = "Plain"
        return error_module([plain, bad])
    }
    if name == "protocol_as_superclass" {
        let proto = ProtocolDecl()
        proto.name = "Proto"
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.superclass = "Proto"
        return error_module([proto, bad])
    }
    if name == "lazy_property" {
        let lazy = mk_var("value", named("Int"), false, nil, [], ["lazy"])
        lazy.line = 4
        lazy.col = 9
        let bad = StructDecl()
        bad.name = "Bad"
        bad.members = [lazy]
        return error_module([bad])
    }
    if name == "weak_not_class" {
        let plain = StructDecl()
        plain.name = "Plain"
        let ref = mk_var("ref", optional_of(named("Plain")), false, nil, [],
                         ["weak"])
        ref.line = 6
        ref.col = 2
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.members = [ref]
        return error_module([plain, bad])
    }
    if name == "weak_not_optional" {
        let target = ClassDecl()
        target.name = "Target"
        let ref = mk_var("ref", named("Target"), false, nil, [], ["weak"])
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.members = [ref]
        return error_module([target, bad])
    }
    if name == "weak_static" {
        let target = ClassDecl()
        target.name = "Target"
        let ref = mk_var("ref", optional_of(named("Target")), false, nil, [],
                         ["weak", "static"])
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.members = [ref]
        return error_module([target, bad])
    }
    if name == "weak_let" {
        let target = ClassDecl()
        target.name = "Target"
        let ref = mk_var("ref", optional_of(named("Target")), true, nil, [],
                         ["weak"])
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.members = [ref]
        return error_module([target, bad])
    }
    if name == "weak_with_accessors" {
        let target = ClassDecl()
        target.name = "Target"
        let ref = mk_var("ref", optional_of(named("Target")), false, nil,
                         [accessor("get")], ["weak"])
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.members = [ref]
        return error_module([target, bad])
    }
    if name == "deinit_in_struct" {
        let bad = StructDecl()
        bad.name = "Bad"
        bad.members = [DeinitDecl()]
        return error_module([bad])
    }
    if name == "duplicate_deinit" {
        let bad = ClassDecl()
        bad.name = "Bad"
        bad.members = [DeinitDecl(), DeinitDecl()]
        return error_module([bad])
    }
    if name == "stored_property_in_extension" {
        let plain = StructDecl()
        plain.name = "Plain"
        let ext = ExtensionDecl()
        ext.target = named("Plain")
        ext.members = [mk_var("value", named("Int"))]
        return error_module([plain, ext])
    }
    if name == "observers_in_extension" {
        let plain = StructDecl()
        plain.name = "Plain"
        let ext = ExtensionDecl()
        ext.target = named("Plain")
        ext.members = [mk_var("value", named("Int"), false, nil,
                              [accessor("willSet")])]
        return error_module([plain, ext])
    }
    if name == "deinit_in_extension" {
        let plain = ClassDecl()
        plain.name = "Plain"
        let ext = ExtensionDecl()
        ext.target = named("Plain")
        ext.members = [DeinitDecl()]
        return error_module([plain, ext])
    }
    if name == "subscript_without_accessors" {
        let bad = StructDecl()
        bad.name = "Bad"
        bad.members = [mk_subscript([mk_param("index", named("Int"))],
                                    named("Int"), [])]
        return error_module([bad])
    }
    if name == "subscript_without_accessors_in_extension" {
        let plain = StructDecl()
        plain.name = "Plain"
        let ext = ExtensionDecl()
        ext.target = named("Plain")
        ext.members = [mk_subscript([mk_param("index", named("Int"))],
                                    named("Int"), [])]
        return error_module([plain, ext])
    }
    if name == "unsupported_extension_target" {
        let ext = ExtensionDecl()
        ext.target = optional_of(named("Int"))
        return error_module([ext])
    }
    if name == "global_weak" {
        let ref = global_weak_var()
        return error_module([ref])
    }
    return error_module([])
}

func report_error(_ name: String, _ module: Module) -> String {
    do {
        // The registry accepted the module: report the agreed marker.
        let reg = try build_registry(module, "bad.sw")
        if reg.filename.isEmpty {
            return "ERROR " + astEscapeString(name) + " line=- col=- msg=<no error>"
        }
        return "ERROR " + astEscapeString(name) + " line=- col=- msg=<no error>"
    } catch let e as CompileError {
        var line = "-"
        if e.line >= 0 { line = String(e.line) }
        var col = "-"
        if e.col >= 0 { col = String(e.col) }
        var text = "ERROR " + astEscapeString(name) + " line=" + line +
            " col=" + col + " msg="
        if e.message.isEmpty { text += "-" } else { text += astEscapeString(e.message) }
        return text
    } catch {
        return "ERROR " + astEscapeString(name) +
            " line=- col=- msg=<other error>"
    }
}

func error_lines() -> [String] {
    var out: [String] = []
    for name in error_case_names() {
        out.append(report_error(name, error_case_module(name)))
    }
    return out
}

// ---------------------------------------------------------------------------

@main
struct TypesSmoke {
    static func main() throws {
        let module = build_fixture()
        let reg = try build_registry(module, "fixture.sw")
        let lines = try dump_registry(reg)
        for line in lines {
            print(line)
        }
        for line in error_lines() {
            print(line)
        }
    }
}
