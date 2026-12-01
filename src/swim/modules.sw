// modules.sw -- module resolution and multi-file project loading.
//
// Resolves `import Foo` / `import Foo.Bar` to
// `<Foo>.sw` or `<Foo>/main.sw` (importing file's directory, entry directory,
// current directory, SWIM_PATH), parses every module and merges the
// declarations/statements into one program in dependency order (dependencies
// first, entry file last).
//
// Foreign functions.  A module exposes a C library with `@extern("c_symbol")`
// declarations (examples/ui/Dui.sw is the binding of libswimdui); *how* the C
// side is built and linked lives in a `<Module>.link` sidecar next to the
// module.  Its `key = value` lines name C `source`s, extra `include`
// directories, `library`/`library_dir`/`library_dir_env` and `rpath` entries;
// a module that declares `@extern` functions without that sidecar is a compile
// error, and the sidecar's link specifications are collected into
// `Project.links` in import order.
//
// Deliberate simplifications (see docs/bootstrap.md): the merged AST keeps
// each module's local line numbers
// (`shift()`/`line_owner` remapping is not needed for code emission and the
// error paths are reported by the pass that raises them), and all errors are
// `CompileError`.
import ast
import errors
import lexer
import parser

// Built-in module names that are no-ops (the runtime provides the API).
let BUILTIN_MODULES: [String] = [
    "Foundation", "Swift", "Glibc", "Darwin", "Dispatch", "Math", "Strings",
    "Collections", "Random", "Time",
]

// Native modules of the retired Nim backend: importing one is a compile
// error that explains what happened.
let RETIRED_NATIVE_MODULES: [String] = ["Nimx", "Zeta"]

// Keys of a module's `<Name>.link` sidecar.
let LINK_KEYS: [String] = [
    "source", "include", "library", "library_dir", "library_dir_env", "rpath",
]

let MODULE_HELP: String =
    "imports resolve to '<Name>.sw' or '<Name>/main.sw'; search order is the " +
    "importing file's directory, the entry file's directory, the current " +
    "directory and SWIM_PATH"

// ---------------------------------------------------------------------------
// Small path helpers.  POSIX paths internally; on Windows both separators are
// accepted and drive letters / UNC prefixes are preserved, and the canonical
// form uses '/' after the (optional) `C:`/`//server` prefix.
// ---------------------------------------------------------------------------
func path_to_slashes(_ path: String) -> String {
    if hostOS() != "Windows" { return path }
    return path.replacingOccurrences(of: "\\", with: "/")
}

func path_is_absolute(_ path: String) -> Bool {
    let p = path_to_slashes(path)
    if p.isEmpty { return false }
    if p[0] == "/" { return true }
    if p.count >= 3 && p[2] == ":" {
        let c = p[0]
        if (c >= "A" && c <= "Z") || (c >= "a" && c <= "z") { return true }
    }
    return false
}

// Lexically normalize a path: collapse '//', drop '.', resolve '..', and make
// relative paths absolute against the current directory.  Windows drive
// prefixes and UNC roots are kept in front of the normalized segments.
func path_resolve(_ path: String) -> String {
    var raw = path_to_slashes(path)
    var prefix = ""
    if hostOS() == "Windows" && raw.count >= 2 && raw[1] == ":" {
        prefix = raw[0..<2]
        raw = raw[2..<raw.count]
        if raw.hasPrefix("/") { raw = raw[1..<raw.count] }
    } else if raw.hasPrefix("//") {
        prefix = "//"
        raw = raw[2..<raw.count]
    } else if raw.hasPrefix("/") {
        prefix = "/"
        raw = raw[1..<raw.count]
    } else {
        raw = path_to_slashes(currentDirectory()) + "/" + raw
        if hostOS() == "Windows" && raw.count >= 2 && raw[1] == ":" {
            prefix = raw[0..<2]
            raw = raw[2..<raw.count]
            if raw.hasPrefix("/") { raw = raw[1..<raw.count] }
        } else if raw.hasPrefix("//") {
            prefix = "//"
            raw = raw[2..<raw.count]
        } else if raw.hasPrefix("/") {
            prefix = "/"
            raw = raw[1..<raw.count]
        }
    }
    let parts = raw.components(separatedBy: "/")
    var out: [String] = []
    for part in parts {
        if part.isEmpty || part == "." { continue }
        if part == ".." {
            if !out.isEmpty { out.removeLast() }
            continue
        }
        out.append(part)
    }
    if prefix.isEmpty { prefix = "/" }
    let sep = prefix.hasSuffix("/") ? "" : "/"
    if out.isEmpty { return prefix + sep }
    return prefix + sep + out.joined(separator: "/")
}

func path_parent(_ path: String) -> String {
    let resolved = path_resolve(path)
    if resolved == "/" { return "/" }
    let idx = resolved.lastIndex(of: "/") ?? -1
    if idx < 0 { return "/" }
    if idx == 0 { return "/" }
    if idx == 2 && resolved[1] == ":" { return resolved[0..<3] }
    return resolved[0..<idx]
}

func path_name(_ path: String) -> String {
    let resolved = path_resolve(path)
    if resolved == "/" { return "/" }
    let idx = resolved.lastIndex(of: "/") ?? -1
    if idx < 0 { return resolved }
    return resolved[(idx + 1)..<resolved.count]
}

func path_join(_ base: String, _ child: String) -> String {
    if base.hasSuffix("/") { return base + child }
    return base + "/" + child
}

func path_with_sw(_ rel: String) -> String {
    return rel + ".sw"
}

func path_is_file(_ path: String) -> Bool {
    return fileExists(path) && !isDirectory(path)
}

func path_expand_home(_ path: String) -> String {
    if path.hasPrefix("~/") || path == "~" || path.hasPrefix("~\\") {
        var home = getEnv("HOME") ?? ""
        if home.isEmpty { home = getEnv("USERPROFILE") ?? "" }
        if path == "~" { return home }
        return home + path[1..<path.count]
    }
    return path
}

// Convert a dotted module name (`Foo.Bar`) into a relative path (`Foo/Bar`).
func module_rel_path(_ name: String) -> String {
    return name.components(separatedBy: ".").joined(separator: "/")
}

// The `.link` sidecar path for a module path that ends in `.sw`.
func path_with_link(_ path: String) -> String {
    if path.hasSuffix(".sw") {
        return path[0..<(path.count - 3)] + ".link"
    }
    return path + ".link"
}

// A `.link` value as a path: `~` expands and relative values resolve against
// the directory holding the link file.
func link_resolve_path(_ base: String, _ value: String) -> String {
    let expanded = path_expand_home(value)
    if path_is_absolute(expanded) { return expanded }
    return path_join(base, expanded)
}

// ---------------------------------------------------------------------------
// Link sidecars
// ---------------------------------------------------------------------------
// What a module's `<Module>.link` sidecar says about the C side.
class LinkSpec {
    var path: String = ""         // the .link file
    var module_path: String = ""  // the .sw module that declares @extern
    var sources: [String] = []
    var include_dirs: [String] = []
    var libraries: [String] = []
    var library_dirs: [String] = []
    var rpaths: [String] = []
    var library_dir_env: String = ""

    // Files whose contents change what gets compiled/linked.
    func files_to_hash() -> [String] {
        var out: [String] = [self.path]
        for source in self.sources {
            out.append(source)
        }
        for directory in self.include_dirs {
            if isDirectory(directory) {
                if let names = listDirectory(directory) {
                    var headers: [String] = []
                    for name in names {
                        // Skip dot files: a `*.h` pattern does not match them.
                        if !name.hasPrefix(".") && name.hasSuffix(".h") {
                            headers.append(path_join(directory, name))
                        }
                    }
                    headers.sort()
                    for header in headers {
                        out.append(header)
                    }
                }
            }
        }
        return out
    }
}

// Parse a module's `.link` sidecar; paths are relative to the file.
func parse_link_file(_ path: String, _ module_path: String) throws -> LinkSpec {
    let spec = LinkSpec()
    spec.path = path
    spec.module_path = module_path
    let base = path_parent(path)
    let maybe_text = readFile(path)
    if maybe_text == nil {
        throw CompileError(message: "cannot read link file '" + path + "'",
                           filename: path, line: -1, col: -1)
    }
    let text = maybe_text ?? ""
    var lineno = 0
    for raw in text.components(separatedBy: "\n") {
        lineno += 1
        let line = strip_ws(raw)
        if line.isEmpty || line.hasPrefix("#") {
            continue
        }
        let eq = index_of_from(line, 0, "=")
        if eq < 0 {
            throw CompileError(
                message: "malformed link file line " + String(lineno) +
                    ": expected 'key = value'",
                filename: path, line: lineno, col: -1)
        }
        let key = strip_ws(line[0..<eq])
        let value = strip_ws(line[(eq + 1)..<line.count])
        if !LINK_KEYS.contains(key) {
            var known = LINK_KEYS
            known.sort()
            throw CompileError(
                message: "unknown link file key '" + key + "'; known keys: " +
                    known.joined(separator: ", "),
                filename: path, line: lineno, col: -1)
        }
        if value.isEmpty {
            throw CompileError(
                message: "link file key '" + key + "' needs a value",
                filename: path, line: lineno, col: -1)
        }
        if key == "source" {
            spec.sources.append(link_resolve_path(base, value))
        } else if key == "include" {
            spec.include_dirs.append(link_resolve_path(base, value))
        } else if key == "library" {
            spec.libraries.append(value)
        } else if key == "library_dir" {
            spec.library_dirs.append(link_resolve_path(base, value))
        } else if key == "library_dir_env" {
            spec.library_dir_env = value
        } else if key == "rpath" {
            spec.rpaths.append(link_resolve_path(base, value))
        }
    }
    return spec
}

// ---------------------------------------------------------------------------
// Project model
// ---------------------------------------------------------------------------
class SourceFile {
    var path: String = ""
    var source: String = ""
    var module: Module? = nil
    var line_offset: Int = 0
}

class Project {
    var entry: String = ""
    var files: [SourceFile] = []      // dependency order, entry last
    var module: Module = Module()
    var source: String = ""           // concatenated source (fallback snippets)
    var links: [LinkSpec] = []        // import order

    func source_for(_ path: String) -> String {
        for sf in files {
            if sf.path == path { return sf.source }
        }
        return ""
    }
}

// ---------------------------------------------------------------------------
// Loader
// ---------------------------------------------------------------------------
class Loader {
    var entry: String = ""
    var entry_source: String? = nil
    var roots: [String] = []
    var seen: [String: SourceFile] = [:]
    var order: [SourceFile] = []
    var links: [String: LinkSpec] = [:]

    init(entry: String, entry_source: String? = nil) throws {
        self.entry = path_resolve(entry)
        self.entry_source = entry_source
        var roots: [String] = [path_parent(self.entry), currentDirectory()]
        let env = getEnv("SWIM_PATH") ?? ""
        let sep = hostOS() == "Windows" ? ";" : ":"
        for part in env.components(separatedBy: sep) {
            if part.isEmpty { continue }
            let resolved = path_resolve(path_expand_home(part))
            if !roots.contains(resolved) { roots.append(resolved) }
        }
        self.roots = roots
    }

    // ------------------------------------------------------------------- io
    func read(_ path: String) throws -> String {
        if let text = readFile(path) { return text }
        throw CompileError(message: "cannot read module '" + path + "'",
                           filename: path, line: 0, col: 0)
    }

    func resolve_module(_ name: String, _ importer: String) throws -> String? {
        let rel = module_rel_path(name)
        let with_sw = rel + ".sw"
        let with_main = path_join(rel, "main.sw")
        var bases: [String] = [path_parent(importer)]
        for root in roots {
            if !bases.contains(root) { bases.append(root) }
        }
        for base in bases {
            let candidate = path_join(base, with_sw)
            if path_is_file(candidate) { return path_resolve(candidate) }
            let main_candidate = path_join(base, with_main)
            if path_is_file(main_candidate) {
                return path_resolve(main_candidate)
            }
        }
        return nil
    }

    func searched_locations(_ name: String, _ importer: String) -> String {
        var places: [String] = [path_parent(importer)]
        let importer_dir = path_parent(importer)
        for root in roots {
            if root != importer_dir && !places.contains(root) {
                places.append(root)
            }
        }
        return places.joined(separator: ", ")
    }

    // ---------------------------------------------------------------- visit
    func visit(_ path: String, _ stack: [String],
               _ import_site: ImportDecl?) throws {
        let real = path_resolve(path)
        if seen[real] != nil { return }
        if stack.contains(real) { return }   // import cycle: already loading
        let in_memory_entry = (real == entry && entry_source != nil)
        if !fileExists(real) && !in_memory_entry {
            let site_file = stack.isEmpty ? path : stack[stack.count - 1]
            throw CompileError(message: "file not found: " + path,
                               filename: site_file, line: 0, col: 0)
        }
        var source = ""
        if real == entry && entry_source != nil {
            source = entry_source!
        } else {
            source = try read(real)
        }
        let mod = try parse_source(source, real)
        let sf = SourceFile()
        sf.path = real
        sf.source = source
        sf.module = mod
        seen[real] = sf
        var entries: [(String, String?, Bool)] = []
        for decl in mod.decls {
            if !(decl is ImportDecl) { continue }
            let import_decl = decl as! ImportDecl
            let name = import_decl.path
            let target = try resolve_module(name, real)
            if target == nil && RETIRED_NATIVE_MODULES.contains(name) {
                throw CompileError(
                    message: "native module '" + name + "' was retired " +
                        "together with the Nim backend; the dui binding is " +
                        "the 'Dui' Swim module of SwimUI " +
                        "(examples/ui/Dui.sw)",
                    filename: real, line: import_decl.line, col: import_decl.col)
            }
            if target == nil && BUILTIN_MODULES.contains(name) {
                entries.append((name, nil, true))
                continue
            }
            if target != nil {
                entries.append((name, target, false))
            } else {
                throw CompileError(
                    message: "cannot find module '" + name + "' (no '" + name +
                        ".sw' or '" + name + "/main.sw' in: " +
                        searched_locations(name, real) + ")",
                    filename: real, line: import_decl.line,
                    col: import_decl.col)
            }
            var new_stack = stack
            new_stack.append(real)
            try visit(target!, new_stack, import_decl)
        }
        try self.collect_link(real, mod)
        // Only the entry file may declare @main.
        for decl in mod.decls {
            if decl is StructDecl {
                let sd = decl as! StructDecl
                if sd.attributes.contains("main") && real != entry {
                    throw CompileError(
                        message: "only the entry file may declare '@main'",
                        filename: real, line: sd.line, col: sd.col)
                }
            }
        }
        order.append(sf)
    }

    // Require/record the module's `.link` sidecar when it declares @extern
    // functions.
    func collect_link(_ real: String, _ mod: Module) throws {
        var extern_decl: FuncDecl? = nil
        for decl in mod.decls {
            if let func_decl = decl as? FuncDecl {
                if extern_symbol(func_decl.attributes) != nil {
                    extern_decl = func_decl
                    break
                }
            }
        }
        let link_path = path_with_link(real)
        if extern_decl == nil {
            // A stray .link file on a module without externs is not used.
            return
        }
        let decl = extern_decl!
        if !path_is_file(link_path) {
            throw CompileError(
                message: "module '" + path_name(real) + "' declares '@extern' " +
                    "functions but has no '" + path_name(link_path) +
                    "' sidecar; that file says which C sources, include " +
                    "directories and libraries the module needs",
                filename: real, line: decl.line, col: decl.col)
        }
        let resolved = path_resolve(link_path)
        if self.links[resolved] == nil {
            self.links[resolved] = try parse_link_file(resolved, real)
        }
    }

    // ---------------------------------------------------------------- merge
    func build() throws -> Project {
        try visit(entry, [], nil)
        var all_decls: [Decl] = []
        var all_stmts: [Stmt] = []
        var all_top: [Node] = []
        var declared: [String: (String, Int)] = [:]
        var declared_funcs: [String: (String, Int)] = [:]
        var parts: [String] = []
        for sf in order {
            parts.append(sf.source)
            if sf.module == nil { continue }
            let mod = sf.module!
            for item in mod.top_items {
                if item is ImportDecl { continue }
                all_top.append(item)
                if item is Decl {
                    all_decls.append(item as! Decl)
                } else {
                    all_stmts.append(item as! Stmt)
                }
                if let decl = item as? Decl {
                    let name = decl_name(decl)
                    if is_named_decl(decl) && !name.isEmpty {
                        if let prev = declared[name] {
                            if prev.0 != sf.path {
                                throw CompileError(
                                    message: "duplicate top-level declaration '" +
                                        name + "' (also declared in " +
                                        path_name(prev.0) + ":" +
                                        String(prev.1) + ")",
                                    filename: sf.path, line: decl.line,
                                    col: decl.col)
                            }
                        } else {
                            declared[name] = (sf.path, decl.line)
                        }
                    } else if decl is FuncDecl {
                        let fd = decl as! FuncDecl
                        let key = func_key(fd)
                        if let prev = declared_funcs[key] {
                            if prev.0 != sf.path {
                                throw CompileError(
                                    message: "duplicate function '" + fd.name +
                                        "' with the same signature (also " +
                                        "declared in " + path_name(prev.0) +
                                        ":" + String(prev.1) + ")",
                                    filename: sf.path, line: fd.line,
                                    col: fd.col)
                            }
                        } else {
                            declared_funcs[key] = (sf.path, fd.line)
                        }
                    }
                }
            }
        }
        let module = Module()
        module.decls = all_decls
        module.statements = all_stmts
        module.top_items = all_top
        module.filename = entry
        module.line = 1
        module.col = 1
        let project = Project()
        project.entry = entry
        project.files = order
        project.module = module
        project.source = parts.joined(separator: "\n")
        var links: [LinkSpec] = []
        for (_, spec) in self.links {
            links.append(spec)
        }
        project.links = links
        return project
    }
}

// The name declared by a top-level declaration ("" when it has none).
func decl_name(_ decl: Decl) -> String {
    if decl is StructDecl { return (decl as! StructDecl).name }
    if decl is ClassDecl { return (decl as! ClassDecl).name }
    if decl is EnumDecl { return (decl as! EnumDecl).name }
    if decl is ProtocolDecl { return (decl as! ProtocolDecl).name }
    if decl is TypeAliasDecl { return (decl as! TypeAliasDecl).name }
    if decl is VarDecl { return (decl as! VarDecl).name }
    if decl is FuncDecl { return (decl as! FuncDecl).name }
    return ""
}

// Declarations that share the "one top-level name" namespace.
func is_named_decl(_ decl: Decl) -> Bool {
    return decl is StructDecl || decl is ClassDecl || decl is EnumDecl ||
        decl is ProtocolDecl || decl is TypeAliasDecl || decl is VarDecl
}

// ---------------------------------------------------------------------------
// Duplicate-overload fingerprints
// ---------------------------------------------------------------------------
func type_key(_ node: TypeNode?) -> String {
    if node == nil { return "Void" }
    if node is NamedType {
        let nt = node as! NamedType
        if !nt.args.isEmpty {
            var parts: [String] = []
            for a in nt.args { parts.append(type_key(a)) }
            return nt.name + "<" + parts.joined(separator: ",") + ">"
        }
        return nt.name
    }
    if node is OptionalType {
        return type_key((node as! OptionalType).inner) + "?"
    }
    if node is InoutType {
        return "inout " + type_key((node as! InoutType).inner)
    }
    if node is ArrayType {
        return "[" + type_key((node as! ArrayType).elem) + "]"
    }
    if node is DictType {
        let dt = node as! DictType
        return "[" + type_key(dt.key) + ":" + type_key(dt.value) + "]"
    }
    if node is TupleType {
        let tt = node as! TupleType
        var parts: [String] = []
        for elem in tt.elements {
            let label = elem.label ?? ""
            let prefix = label.isEmpty ? "" : label + ":"
            parts.append(prefix + type_key(elem.ty))
        }
        return "(" + parts.joined(separator: ",") + ")"
    }
    if node is FuncType {
        let ft = node as! FuncType
        var parts: [String] = []
        for param in ft.params { parts.append(type_key(param)) }
        return "(" + parts.joined(separator: ",") + ")->" + type_key(ft.ret)
    }
    return "?"
}

func func_key(_ decl: FuncDecl) -> String {
    var params: [String] = []
    for param in decl.params {
        params.append(type_key(param.ty))
    }
    var generics: [String] = []
    for gp in decl.generic_params {
        generics.append(gp.name)
    }
    return decl.name + "<" + generics.joined(separator: ",") + ">(" +
        params.joined(separator: ",") + ")->" + type_key(decl.ret)
}

// ---------------------------------------------------------------------------
// Entry points
// ---------------------------------------------------------------------------
func load_project(_ entry: String, _ entry_source: String? = nil) throws -> Project {
    if entry_source == nil && !fileExists(entry) {
        throw CompileError(message: "file not found: " + entry,
                           filename: entry, line: 0, col: 0)
    }
    return try Loader(entry: entry, entry_source: entry_source).build()
}
