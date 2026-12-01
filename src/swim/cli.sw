// cli.sw -- the Swim toolchain: run/build/check/emit/deps/new/test/version.
//
// The compile pipeline is
//
//     load_project(entry)                     (modules.sw)
//     build_registry(module, filename)        (types.sw)
//     check_program(module, registry, file)   (checker.sw)
//     generate(module, registry, file)        (codegen.sw)
//     write the C to the build cache, then runCommand(cc, ...)
//
// OS access comes from runtime/swimrt_system.c (docs/bootstrap.md 4.5).
// `runCommand` captures the child's combined stdout+stderr, so `run` and
// `test` relay the captured text to stdout instead of inheriting the
// terminal's descriptors (see the notes below).
//
// Behaviour worth noting:
//   * `run` relays captured child output to stdout; stdin is not forwarded and
//     a child writing to stderr has that text relayed on stdout as well.
//   * the build cache key hashes the emitted C plus the flags, not the
//     compiler's own sources (a stage 1 binary does not know them).
//   * `test` sets SWIM_BIN to the running compiler's own executable path.
//   * diagnostics print `render()` plus a source snippet, always through the
//     CompileError path (the BuildFailure collapse is described where it
//     happens).
import ast
import checker
import codegen
import errors
import lexer
import modules
import types

// The direct C backend always uses Swift-style atomically refcounted ARC.
let DEFAULT_MEMORY_MANAGEMENT: String = "atomicArc"
let MEMORY_MANAGEMENT_CHOICES: [String] = ["atomicArc"]

// ---------------------------------------------------------------------------
// Usage / new-project template
// ---------------------------------------------------------------------------
let USAGE: String = """
Swim -- a Swift-flavoured language that compiles to C

Usage:
  Swim <file.sw> [args...]     compile and run a program
  Swim run <file.sw> [args...] compile and run a program
  Swim build <file.sw> [-o <out>] [--keep]
                               compile to a native executable
  Swim check <file.sw>         type-check / compile without producing output
  Swim emit <file.sw>          print the generated C source
  Swim deps <file.sw>          show resolved module imports and order
  Swim new <name>              create a new program in <name>.sw
  Swim test [options]          run the compiler's test suite (checkout only)
  Swim version                 print the compiler version
  Swim help                    show this help

Options:
  -o, --output <path>   output executable path (build only)
  --keep                write the generated .c file next to the source
  --release             compile with -O3
  --cache-dir <path>    override the build cache directory
  -D <name>, --define <name>
                        define a flag for #if conditional compilation
  --mm <mode>           memory management: atomicArc (Swift-style atomically
                        refcounted ARC; the only mode of the C backend)
  --cc-arg <flag>       extra flag for the C compiler (repeatable)

Memory management: Swift-style atomic ARC, implemented by runtime/swimrt.c.
License: MIT.
""" + "\n"

// The new-project template: a multiline literal with `\(name)` substitutions.
// It contains literal `\(...)` interpolations (they belong to the *generated*
// program), so they are escaped here.  The multiline literal keeps its final
// newline because it contains interpolations (lexer.dedent_multiline only
// strips the leading one).
func cli_template(_ name: String) -> String {
    return """
// \(name).sw -- a Swim program
// Compile & run with: Swim run \(name).sw

func greet(_ name: String) -> String {
    return "Hello, \\(name)!"
}

let language = "Swim"
print(greet(language))

var numbers = [1, 2, 3, 4, 5]
print("sum = \\(numbers.reduce(0) { $0 + $1 })")
"""
}

// ---------------------------------------------------------------------------
// Result / option plumbing
// ---------------------------------------------------------------------------
class BuildResult {
    var source: String = ""
    var source_path: String = ""
    var binary: String? = nil
    var project: Project? = nil
}

// `BuildFailure`: the message is the already
// translated C-compiler diagnostic, with no source position.
struct BuildFailure: Error {
    var message: String
}

class CliOpts {
    var keep: Bool = false
    var release: Bool = false
    var output: String? = nil
    var cache: String? = nil
    var defines: [String] = []
    var mm: String = DEFAULT_MEMORY_MANAGEMENT
    var cc_args: [String] = []
}

class CliParsed {
    var pos: [String] = []
    var opts: CliOpts = CliOpts()
}

// ---------------------------------------------------------------------------
// Small string / path helpers (path_* lives in modules.sw)
// ---------------------------------------------------------------------------
// The last path component of `p`.
func cli_base_name(_ path: String) -> String {
    let idx = path.lastIndex(of: "/") ?? -1
    if idx < 0 { return path }
    return path[(idx + 1)..<path.count]
}

// The name without its last suffix.
func cli_stem(_ path: String) -> String {
    let name = cli_base_name(path)
    let idx = name.lastIndex(of: ".") ?? -1
    if idx <= 0 { return name }
    return name[0..<idx]
}

// Replace every character outside `[A-Za-z0-9_]` with `_`, guarded for a
// non-empty, non-digit first character.
func cli_safe_stem(_ stem: String) -> String {
    var out = ""
    var i = 0
    while i < stem.count {
        let b = Int(stem[i])
        let alnum = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) ||
            (b >= 97 && b <= 122) || b == 95
        if alnum {
            out = out + String(stem[i])
        } else {
            out = out + "_"
        }
        i += 1
    }
    if out.isEmpty {
        out = "swim_"
    }
    let first = Int(out[0])
    if first >= 48 && first <= 57 {
        out = "swim_" + out
    }
    return out
}

// Replace the last suffix with `suffix` (for the fixed suffixes this CLI uses).
func cli_with_suffix(_ path: String, _ suffix: String) -> String {
    let name = cli_base_name(path)
    let idx = name.lastIndex(of: ".") ?? -1
    if idx <= 0 {
        return path + suffix
    }
    return path[0..<(path.count - (name.count - idx))] + suffix
}

// The display form of a path: relative to the current directory when possible.
func cli_display_path(_ path: String) -> String {
    let resolved = path_resolve(path)
    let cwd = path_resolve(currentDirectory())
    let prefix = cwd.hasSuffix("/") ? cwd : cwd + "/"
    if resolved.hasPrefix(prefix) {
        return resolved[prefix.count..<resolved.count]
    }
    return path
}

// Left-pad a decimal rendering to `width` columns.
func cli_pad_left(_ text: String, _ width: Int) -> String {
    if text.count >= width { return text }
    return spaces(width - text.count) + text
}

// FNV-1a (32 bit) over a string's bytes.  The cache key only has to change
// when its inputs change; it is not a security boundary.
func cli_hash_text(_ seed: Int, _ text: String) -> Int {
    var h = seed & 0xFFFFFFFF
    var i = 0
    while i < text.count {
        h = (h ^ Int(text[i])) & 0xFFFFFFFF
        h = (h * 16777619) & 0xFFFFFFFF
        i += 1
    }
    return h
}

func cli_hex8(_ value: Int) -> String {
    var out = ""
    var shift = 28
    while shift >= 0 {
        out = out + hex_char_lower((value >> shift) & 0xF)
        shift = shift - 4
    }
    return out
}

// Relay captured child output on stdout without adding or dropping bytes.
// `print` always appends one newline, so one trailing newline is moved from
// the text into the terminator.
func cli_relay(_ text: String) {
    if text.isEmpty { return }
    if text.hasSuffix("\n") {
        print(String(text.dropLast(1)))
    } else {
        print(text)
    }
}

// `commandLineArguments()[0]` as an absolute path ("" when unavailable).
func cli_executable_path() -> String {
    let args = commandLineArguments()
    if args.isEmpty { return "" }
    let first = args[0]
    if first.isEmpty { return "" }
    return path_resolve(first)
}

// ---------------------------------------------------------------------------
// Runtime / C compiler / cache discovery
// ---------------------------------------------------------------------------
// `SWIM_RUNTIME`, else `runtime` relative to the current directory, else
// relative to the compiler executable (next to it, then one level up, which
// covers `build/stage1/swim` and an installed `bin/Swim`-style layout).
func runtime_dir() -> String {
    let env = getEnv("SWIM_RUNTIME") ?? ""
    if !env.isEmpty { return env }
    let local = path_join(path_resolve(currentDirectory()), "runtime")
    if isDirectory(local) { return local }
    let exe = cli_executable_path()
    if !exe.isEmpty {
        let exe_dir = path_parent(exe)
        let near = path_join(exe_dir, "runtime")
        if isDirectory(near) { return near }
        let up = path_join(path_parent(exe_dir), "runtime")
        if isDirectory(up) { return up }
    }
    return local
}

// The runtime C files linked into every program, filtered by existence.
func runtime_source_files(_ rt: String) -> [String] {
    let names: [String] = ["swimrt_core.c", "swimrt_collections.c",
                           "swimrt_call.c", "swimrt_builtin.c",
                           "swimrt_error.c", "swimrt_system.c"]
    var out: [String] = []
    for name in names {
        let path = path_join(rt, name)
        if fileExists(path) { out.append(path) }
    }
    return out
}

// True when the compiler is MSVC (cl.exe / clang-cl): the flag set and the
// output naming differ from the GCC/Clang one.
func cli_is_msvc(_ cc: String) -> Bool {
    let base = cli_base_name(cc).lowercased()
    return base == "cl" || base == "cl.exe" || base == "clang-cl" ||
        base == "clang-cl.exe"
}

// `SWIM_CC`, else the first of cc/clang/gcc that answers `--version`.
// On Windows the compiler is MSVC `cl` (normally found through the Developer
// Command Prompt / the PowerShell bootstrap script, or supplied via SWIM_CC).
func cc_executable() throws -> String {
    let env = getEnv("SWIM_CC") ?? ""
    if !env.isEmpty { return env }
    if hostOS() == "Windows" { return "cl" }
    for candidate in ["cc", "clang", "gcc"] {
        let (status, output) = runCommand(candidate, ["--version"])
        let _ = output
        if status == 0 { return candidate }
    }
    throw CompileError(message: "could not find a C compiler; install clang " +
                       "or gcc", filename: "", line: -1, col: -1)
}

// `SWIM_CACHE`, else `<temporary directory>/Swim-build-cache` (created).
func cache_dir() -> String {
    let env = getEnv("SWIM_CACHE") ?? ""
    var path = ""
    if env.isEmpty {
        path = path_join(temporaryDirectory(), "Swim-build-cache")
    } else {
        path = env
    }
    let _ = createDirectory(path)
    return path
}

// ---------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------
// `CompileError.render()`: `filename:line:col: error: message`, with absent
// (0 / negative) positions skipped so loader errors stay "error: ...".
func cli_error_text(_ err: CompileError) -> String {
    let head = "error: " + err.message
    if err.filename.isEmpty { return head }
    var loc = err.filename
    if err.line > 0 {
        loc = loc + ":" + String(err.line)
        if err.col > 0 {
            loc = loc + ":" + String(err.col)
        }
    }
    return loc + ": " + head
}

// The rendered error plus the source excerpt
// (previous line, offending line, caret, next line) when the position and the
// file are available.
func cli_diagnostic(_ err: CompileError) -> String {
    var out: [String] = [cli_error_text(err)]
    if err.line <= 0 || err.filename.isEmpty {
        return out.joined(separator: "\n")
    }
    let maybe_source = readFile(err.filename)
    if maybe_source == nil {
        return out.joined(separator: "\n")
    }
    let lines = (maybe_source ?? "").components(separatedBy: "\n")
    let idx = err.line - 1
    if idx < 0 || idx >= lines.count {
        return out.joined(separator: "\n")
    }
    let gutter = cli_pad_left(String(err.line), 4) + " | "
    out.append("")
    if idx > 0 {
        out.append(cli_pad_left(String(err.line - 1), 4) + " | " +
                   lines[idx - 1])
    }
    out.append(gutter + lines[idx])
    if err.col > 0 {
        out.append(spaces(gutter.count + err.col - 1) + "^")
    }
    if idx + 1 < lines.count {
        out.append(cli_pad_left(String(err.line + 1), 4) + " | " +
                   lines[idx + 1])
    }
    return out.joined(separator: "\n")
}

// The message `writeStderr` should receive for a thrown CompileError.
func cli_report(_ err: CompileError) {
    writeStderr(cli_diagnostic(err) + "\n")
}

// Translate the captured C-compiler output (the line_map is always empty in the
// direct C backend, so this collapses to "one `error: msg` line per distinct
// message", falling back to the whole captured output when nothing parses).
func cli_translate_cc_errors(_ captured: String) -> String {
    var out: [String] = []
    var seen: [String] = []
    for raw in captured.components(separatedBy: "\n") {
        let line = strip_ws(raw)
        if line.isEmpty { continue }
        let marker = "error:"
        let at = index_of_from(line, 0, marker)
        if at < 0 { continue }
        let prefix = strip_ws(line[0..<at])
        if !prefix.hasSuffix(":") { continue }
        let loc = prefix[0..<(prefix.count - 1)]
        if loc.isEmpty { continue }
        let last = Int(loc[loc.count - 1])
        if last < 48 || last > 57 { continue }
        let msg = strip_ws(line[(at + marker.count)..<line.count])
        if !seen.contains(msg) {
            seen.append(msg)
            out.append("error: " + msg)
        }
    }
    if out.isEmpty {
        out.append(strip_ws(captured))
    }
    return out.joined(separator: "\n")
}

// ---------------------------------------------------------------------------
// Link sidecars: what the imported modules' `.link` files add to a program.
// ---------------------------------------------------------------------------
// Each module's sidecar (see modules.sw) names extra C sources, include
// directories and libraries.  Importing a module is therefore all a program
// needs to bind a C library: there is no table of native modules in the
// compiler anymore (docs/internals.md, "Extern declarations").
class LinkContext {
    var sources: [String] = []
    var include_dirs: [String] = []
    var link_flags: [String] = []
    var files: [String] = []

    init(_ links: [LinkSpec]) {
        for spec in links {
            for file in spec.files_to_hash() {
                self.files.append(file)
            }
            for source in spec.sources {
                if !self.sources.contains(source) {
                    self.sources.append(source)
                }
            }
            for include in spec.include_dirs {
                if !self.include_dirs.contains(include) {
                    self.include_dirs.append(include)
                }
            }
            var env_dir = ""
            if !spec.library_dir_env.isEmpty {
                env_dir = strip_ws(getEnv(spec.library_dir_env) ?? "")
            }
            var library_dirs: [String] = []
            if !env_dir.isEmpty {
                library_dirs.append(env_dir)
            } else {
                library_dirs = spec.library_dirs
            }
            for directory in library_dirs {
                let flag = "-L" + directory
                if !self.link_flags.contains(flag) {
                    self.link_flags.append(flag)
                }
                if hostOS().lowercased() != "windows" {
                    let rpath = "-Wl,-rpath," + directory
                    if !self.link_flags.contains(rpath) {
                        self.link_flags.append(rpath)
                    }
                }
            }
            for name in spec.libraries {
                let flag = "-l" + name
                if !self.link_flags.contains(flag) {
                    self.link_flags.append(flag)
                }
            }
            for rpath_dir in spec.rpaths {
                let flag = "-Wl,-rpath," + rpath_dir
                if hostOS().lowercased() != "windows"
                    && !self.link_flags.contains(flag) {
                    self.link_flags.append(flag)
                }
            }
        }
    }
}

// What a `.link` sidecar's POSIX link flags become on MSVC: `-L<dir>` is the
// library search path (`/LIBPATH:`), `-l<name>` is the import library
// (`<name>.lib`), and the rpath flags are dropped -- Windows has no rpath, the
// DLL is found beside the executable or on PATH.
func cli_msvc_link_flags(_ flags: [String]) -> [String] {
    var out: [String] = []
    for flag in flags {
        if flag.hasPrefix("-L") && flag.count > 2 {
            out.append("/LIBPATH:" + flag[2..<flag.count])
        } else if flag.hasPrefix("-l") && flag.count > 2 {
            out.append(flag[2..<flag.count] + ".lib")
        }
    }
    return out
}

// What the cache key has to cover for the imported modules: the sidecar files
// themselves, the C sources they compile in and their include headers.  The
// signature hashes the basename and contents of `LinkContext.files`.
func cli_link_signature(_ links: LinkContext) -> String {
    var text = ""
    for path in links.files {
        text = text + cli_base_name(path) + "\n"
        if fileExists(path) {
            text = text + (readFile(path) ?? "") + "\n"
        }
    }
    return text
}

// ---------------------------------------------------------------------------
// Compilation pipeline
// ---------------------------------------------------------------------------
// Compile *entry* end to end (minus `compile_source`, which is library API
// only).
func compile_project(_ entry: String, keep: Bool = false,
                     emit_only: Bool = false, out_path: String? = nil,
                     cc_args: [String]? = nil, entry_source: String? = nil,
                     defines: [String]? = nil,
                     mm: String = DEFAULT_MEMORY_MANAGEMENT) throws -> BuildResult {
    set_defines(defines ?? [])
    let project = try load_project(entry, entry_source)
    let registry = try build_registry(project.module, entry)
    // Static semantic checking (no code emission).
    try check_program(project.module, registry, entry)
    let c_code = try generate(project.module, registry, entry)

    // Cache key: the emitted C plus everything that changes what cc produces.
    // A stage 1 binary cannot hash the compiler's own sources, so the C text
    // stands in for them.
    let rt = runtime_dir()
    let runtime_sources = runtime_source_files(rt)
    let args = cc_args ?? []
    let links = LinkContext(project.links)
    let link_part = cli_link_signature(links)
    let sig = cli_build_signature(c_code, args, defines ?? [], mm, rt,
                                  runtime_sources, link_part)
    let workdir = path_join(cache_dir(), "src-" + sig)
    let _ = createDirectory(workdir)
    let stem = cli_safe_stem(cli_stem(entry))
    var c_path = path_join(workdir, stem + ".c")
    if keep {
        c_path = cli_with_suffix(entry, ".c")
    }
    if !writeFile(c_path, c_code) {
        throw CompileError(message: "cannot write '" + c_path + "'",
                           filename: c_path, line: -1, col: -1)
    }
    let result = BuildResult()
    result.source = c_code
    result.source_path = c_path
    result.project = project
    if emit_only {
        return result
    }

    var binary = ""
    if let requested = out_path {
        binary = requested
    } else {
        binary = path_join(workdir, stem)
        if hostOS() == "Windows" && !binary.lowercased().hasSuffix(".exe") {
            binary = binary + ".exe"
        }
        if fileExists(binary) {
            result.binary = binary
            return result
        }
    }
    let cc = try cc_executable()
    let msvc = cli_is_msvc(cc)
    var cc_cmd: [String] = []
    // `cc_args` go right after the compiler path.
    for extra in args { cc_cmd.append(extra) }
    // Compile to a temporary next to the target and move it into place, so an
    // interrupted compiler never leaves a partially written binary.
    var tmp_binary = binary + ".swim-tmp"
    if msvc {
        cc_cmd.append("/nologo")
        cc_cmd.append("/std:c11")
        cc_cmd.append("/O2")
        cc_cmd.append("/D_CRT_SECURE_NO_WARNINGS")
        cc_cmd.append("/I")
        cc_cmd.append(rt)
        for include in links.include_dirs {
            if isDirectory(include) {
                cc_cmd.append("/I")
                cc_cmd.append(include)
            }
        }
        cc_cmd.append(c_path)
        for source in runtime_sources { cc_cmd.append(source) }
        for source in links.sources { cc_cmd.append(source) }
        // MSVC names the executable with /Fe; give the temp a .exe suffix.
        tmp_binary = binary + ".swim-tmp.exe"
        cc_cmd.append("/Fe:" + tmp_binary)
        // A `.link` sidecar's libraries reach the linker in MSVC spelling.
        let msvc_links = cli_msvc_link_flags(links.link_flags)
        if !msvc_links.isEmpty {
            cc_cmd.append("/link")
            for flag in msvc_links { cc_cmd.append(flag) }
        }
    } else {
        cc_cmd.append("-std=c11")
        cc_cmd.append("-O2")
        cc_cmd.append("-w")
        cc_cmd.append("-I")
        cc_cmd.append(rt)
        for include in links.include_dirs {
            if isDirectory(include) {
                cc_cmd.append("-I")
                cc_cmd.append(include)
            }
        }
        cc_cmd.append(c_path)
        for source in runtime_sources { cc_cmd.append(source) }
        for source in links.sources { cc_cmd.append(source) }
        cc_cmd.append("-o")
        cc_cmd.append(tmp_binary)
        for flag in links.link_flags { cc_cmd.append(flag) }
        cc_cmd.append("-lm")
    }
    let (status, output) = runCommand(cc, cc_cmd)
    if status != 0 {
        let _ = removePath(tmp_binary)
        throw BuildFailure(message: cli_translate_cc_errors(output))
    }
    // Move the built binary into place.  POSIX systems have `mv` (which keeps
    // the executable bit); Windows has no `mv`, so copy the bytes there.
    if hostOS() == "Windows" {
        let built = readFile(tmp_binary)
        if built == nil || !writeFile(binary, contents: built!) {
            let _ = removePath(tmp_binary)
            throw BuildFailure(message: "could not write '" + binary + "'")
        }
        let _ = removePath(tmp_binary)
    } else {
        let (move_status, move_output) = runCommand("mv",
                                                   [tmp_binary, binary])
        if move_status != 0 {
            let _ = removePath(tmp_binary)
            throw BuildFailure(message: "could not write '" + binary + "'\n" +
                               strip_ws(move_output))
        }
    }
    result.binary = binary
    return result
}

func cli_build_signature(_ c_code: String, _ cc_args: [String],
                         _ defines: [String], _ mm: String, _ rt: String,
                         _ runtime_sources: [String],
                         _ link_part: String = "") -> String {
    var sorted_defines = defines
    sorted_defines.sort()
    var text = SWIM_VERSION + "\n" + mm + "\n" + rt + "\n"
    text = text + sorted_defines.joined(separator: ",") + "\n"
    text = text + cc_args.joined(separator: ",") + "\n"
    text = text + runtime_sources.joined(separator: ",") + "\n"
    text = text + link_part
    text = text + c_code
    return cli_hex8(cli_hash_text(2166136261, text))
}

// Execute the compiled program, returning its status.
func run_binary(_ binary: String, _ args: [String]) throws -> Int {
    if !fileExists(binary) {
        throw CompileError(message: "could not execute compiled program at " +
                           binary, filename: "", line: -1, col: -1)
    }
    let (status, output) = runCommand(path_resolve(binary), args)
    cli_relay(output)
    return status
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------
func cli_parse_common(_ rest: [String]) throws -> CliParsed {
    let parsed = CliParsed()
    let opts = parsed.opts
    var i = 0
    while i < rest.count {
        let arg = rest[i]
        if (arg == "-o" || arg == "--output") && i + 1 < rest.count {
            opts.output = rest[i + 1]
            i += 2
            continue
        }
        if (arg == "-D" || arg == "--define") && i + 1 < rest.count {
            opts.defines.append(rest[i + 1])
            i += 2
            continue
        }
        if arg.hasPrefix("-D") && arg.count > 2 {
            opts.defines.append(arg[2..<arg.count])
            i += 1
            continue
        }
        if arg == "--mm" && i + 1 < rest.count {
            let mode = rest[i + 1]
            if !MEMORY_MANAGEMENT_CHOICES.contains(mode) {
                throw CompileError(message: cli_mm_message(mode), filename: "",
                                   line: -1, col: -1)
            }
            opts.mm = mode
            i += 2
            continue
        }
        if arg.hasPrefix("--mm=") {
            let mode = arg[5..<arg.count]
            if !MEMORY_MANAGEMENT_CHOICES.contains(mode) {
                throw CompileError(message: cli_mm_message(mode), filename: "",
                                   line: -1, col: -1)
            }
            opts.mm = mode
            i += 1
            continue
        }
        if arg == "--cc-arg" && i + 1 < rest.count {
            opts.cc_args.append(rest[i + 1])
            i += 2
            continue
        }
        if arg.hasPrefix("--cc-arg=") {
            opts.cc_args.append(arg[9..<arg.count])
            i += 1
            continue
        }
        if arg.hasPrefix("--cc-arg:") {
            opts.cc_args.append(arg[9..<arg.count])
            i += 1
            continue
        }
        if arg == "--keep" {
            opts.keep = true
        } else if arg == "--release" {
            opts.release = true
        } else if arg == "--cache-dir" && i + 1 < rest.count {
            opts.cache = rest[i + 1]
            i += 2
            continue
        } else if arg == "--" {
            var j = i + 1
            while j < rest.count {
                parsed.pos.append(rest[j])
                j += 1
            }
            break
        } else if !arg.hasPrefix("-") || arg.hasSuffix(".sw") {
            parsed.pos.append(arg)
        }
        i += 1
    }
    return parsed
}

func cli_mm_message(_ mode: String) -> String {
    return "unknown memory management mode '" + mode + "'; choose one of " +
        MEMORY_MANAGEMENT_CHOICES.joined(separator: ", ")
}

// Load the entry, which must exist and be a `.sw` file.
func cli_load(_ path: String) throws -> String {
    if !fileExists(path) {
        throw CompileError(message: "file not found: " + path, filename: "",
                           line: -1, col: -1)
    }
    if !path.hasSuffix(".sw") {
        throw CompileError(message: "expected a .sw file, got '" +
                           cli_base_name(path) + "'", filename: "", line: -1,
                           col: -1)
    }
    if let text = readFile(path) { return text }
    throw CompileError(message: "cannot read " + path, filename: "", line: -1,
                       col: -1)
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------
func cli_cmd_run(_ args: [String]) throws -> Int {
    let parsed = try cli_parse_common(args)
    if parsed.pos.isEmpty {
        writeStderr(USAGE)
        return 2
    }
    let path = parsed.pos[0]
    let _ = try cli_load(path)
    if let cache = parsed.opts.cache {
        let _ = setEnv("SWIM_CACHE", cache)
    }
    var cc_args = parsed.opts.cc_args
    if parsed.opts.release { cc_args.append("-O3") }
    let maybe_args: [String]? = cc_args.isEmpty ? nil : cc_args
    var result = BuildResult()
    do {
        result = try compile_project(path, keep: parsed.opts.keep,
                                     cc_args: maybe_args,
                                     defines: parsed.opts.defines,
                                     mm: parsed.opts.mm)
    } catch let failure as BuildFailure {
        writeStderr(failure.message + "\n")
        writeStderr("(set --keep to inspect the generated C source)\n")
        return 1
    }
    if result.binary == nil {
        throw CompileError(message: "internal error: no binary produced",
                           filename: "", line: -1, col: -1)
    }
    var program_args: [String] = []
    if parsed.pos.count > 1 {
        program_args = parsed.pos[1..<parsed.pos.count]
    }
    return try run_binary(result.binary ?? "", program_args)
}

func cli_cmd_build(_ args: [String]) throws -> Int {
    let parsed = try cli_parse_common(args)
    if parsed.pos.isEmpty {
        writeStderr(USAGE)
        return 2
    }
    let path = parsed.pos[0]
    let _ = try cli_load(path)
    if let cache = parsed.opts.cache {
        let _ = setEnv("SWIM_CACHE", cache)
    }
    var out = path_join(path_resolve(currentDirectory()),
                        cli_safe_stem(cli_stem(path)))
    if let requested = parsed.opts.output {
        out = requested
    }
    var cc_args = parsed.opts.cc_args
    if parsed.opts.release { cc_args.append("-O3") }
    let maybe_args: [String]? = cc_args.isEmpty ? nil : cc_args
    var result = BuildResult()
    do {
        result = try compile_project(path, keep: parsed.opts.keep,
                                     out_path: out, cc_args: maybe_args,
                                     defines: parsed.opts.defines,
                                     mm: parsed.opts.mm)
    } catch let failure as BuildFailure {
        writeStderr(failure.message + "\n")
        return 1
    }
    print("built " + (result.binary ?? ""))
    return 0
}

func cli_cmd_check(_ args: [String]) throws -> Int {
    let parsed = try cli_parse_common(args)
    if parsed.pos.isEmpty {
        writeStderr(USAGE)
        return 2
    }
    let maybe_args: [String]? = parsed.opts.cc_args.isEmpty
        ? nil : parsed.opts.cc_args
    var status = 0
    for path in parsed.pos {
        let _ = try cli_load(path)
        do {
            let _ = try compile_project(path, cc_args: maybe_args,
                                        defines: parsed.opts.defines,
                                        mm: parsed.opts.mm)
        } catch let failure as BuildFailure {
            writeStderr(failure.message + "\n")
            status = 1
            continue
        }
        print(path + ": ok")
    }
    return status
}

func cli_cmd_emit(_ args: [String]) throws -> Int {
    let parsed = try cli_parse_common(args)
    if parsed.pos.isEmpty {
        writeStderr(USAGE)
        return 2
    }
    let path = parsed.pos[0]
    let _ = try cli_load(path)
    if let cache = parsed.opts.cache {
        let _ = setEnv("SWIM_CACHE", cache)
    }
    let result = try compile_project(path, emit_only: true,
                                     defines: parsed.opts.defines)
    // No extra trailing blank line.
    cli_relay(result.source)
    return 0
}

func cli_cmd_deps(_ args: [String]) throws -> Int {
    let parsed = try cli_parse_common(args)
    if parsed.pos.isEmpty {
        writeStderr("usage: Swim deps <file.sw>\n")
        return 2
    }
    let path = parsed.pos[0]
    let _ = try cli_load(path)
    set_defines(parsed.opts.defines)
    let project = try load_project(path, nil)
    print("module import graph for " + path +
          " (execution order, dependencies first):")
    // modules.sw keeps no `imports` map on Project, so rebuild it from each
    // file's ImportDecls with the same resolver the loader used.
    let loader = try Loader(entry: path)
    var index = 1
    for sf in project.files {
        var suffix = ""
        if sf.path == project.entry { suffix = "  (entry)" }
        print("  " + String(index) + ". " + cli_display_path(sf.path) + suffix)
        var parts: [String] = []
        if let mod = sf.module {
            for decl in mod.decls {
                if decl is ImportDecl {
                    let import_decl = decl as! ImportDecl
                    let name = import_decl.path
                    let target = try loader.resolve_module(name, sf.path)
                    if target == nil && BUILTIN_MODULES.contains(name) {
                        parts.append(name + " [builtin]")
                    } else if target == nil {
                        parts.append(name + " [builtin]")
                    } else {
                        parts.append(name + " -> " +
                                     cli_display_path(target ?? ""))
                    }
                }
            }
        }
        if !parts.isEmpty {
            print("     imports: " + parts.joined(separator: ", "))
        }
        index += 1
    }
    return 0
}

func cli_cmd_new(_ args: [String]) throws -> Int {
    if args.isEmpty {
        writeStderr("usage: Swim new <name>\n")
        return 2
    }
    var name = args[0]
    if name.hasSuffix(".sw") {
        name = name[0..<(name.count - 3)]
    }
    let path = path_join(path_resolve(currentDirectory()), name + ".sw")
    if fileExists(path) {
        writeStderr("error: " + path + " already exists\n")
        return 1
    }
    if !writeFile(path, cli_template(name)) {
        writeStderr("error: cannot write " + path + "\n")
        return 1
    }
    print("created " + path)
    print("run it with: Swim run " + name + ".sw")
    return 0
}

// `tests/run_tests.sh`: the current directory when running from a checkout,
// else the nearest ancestor of the executable that has one.
func cli_repo_root() -> String {
    let cwd = path_resolve(currentDirectory())
    if fileExists(path_join(cwd, "tests/run_tests.sh")) {
        return cwd
    }
    let exe = cli_executable_path()
    if !exe.isEmpty {
        var dir = path_parent(exe)
        var depth = 0
        while depth < 6 {
            if fileExists(path_join(dir, "tests/run_tests.sh")) {
                return dir
            }
            let parent = path_parent(dir)
            if parent == dir { break }
            dir = parent
            depth += 1
        }
    }
    return cwd
}

// `Swim test [options]` runs the end-to-end suite (`tests/run_tests.sh`, or
// `tests/run_tests.ps1` under PowerShell on Windows) with this compiler:
// SWIM_BIN is set to the running executable so the suite tests the binary the
// user invoked, not whatever the environment points at.
func cli_cmd_test(_ args: [String]) throws -> Int {
    let tests_dir = path_join(cli_repo_root(), "tests")
    let windows = hostOS() == "Windows"
    let script = path_join(tests_dir, windows ? "run_tests.ps1" : "run_tests.sh")
    if !fileExists(script) {
        writeStderr("error: test suite not found (are you running from a " +
                    "checkout?)\n")
        return 1
    }
    let exe = cli_executable_path()
    if !exe.isEmpty {
        let _ = setEnv("SWIM_BIN", exe)
    }
    var cmd: [String] = []
    var runner = "sh"
    if windows {
        runner = "powershell"
        cmd.append("-NoProfile")
        cmd.append("-ExecutionPolicy")
        cmd.append("Bypass")
        cmd.append("-File")
    }
    cmd.append(script)
    for arg in args { cmd.append(arg) }
    let (status, output) = runCommand(runner, cmd)
    cli_relay(output)
    return status
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------
func cli_main(_ argv: [String]) -> Int {
    if argv.isEmpty {
        print(USAGE)
        return 0
    }
    let cmd = argv[0]
    if cmd == "help" || cmd == "-h" || cmd == "--help" {
        print(USAGE)
        return 0
    }
    var rest: [String] = []
    if argv.count > 1 {
        rest = argv[1..<argv.count]
    }
    do {
        if cmd == "new" {
            return try cli_cmd_new(rest)
        }
        if cmd == "deps" || cmd == "modules" {
            return try cli_cmd_deps(rest)
        }
        if cmd == "test" {
            return try cli_cmd_test(rest)
        }
        if cmd == "version" || cmd == "--version" || cmd == "-v" {
            print("Swim " + SWIM_VERSION +
                  " (direct C backend, atomic ARC, MIT)")
            return 0
        }
        if cmd == "run" {
            return try cli_cmd_run(rest)
        }
        if cmd == "build" {
            return try cli_cmd_build(rest)
        }
        if cmd == "emit" {
            return try cli_cmd_emit(rest)
        }
        if cmd == "check" {
            return try cli_cmd_check(rest)
        }
        if cmd.hasPrefix("-") {
            writeStderr(USAGE)
            return 2
        }
        // Default: run a .sw file (the whole argument list, file first).
        return try cli_cmd_run(argv)
    } catch let err as CompileError {
        cli_report(err)
        return 1
    } catch let failure as BuildFailure {
        writeStderr(failure.message + "\n")
        return 1
    } catch {
        writeStderr("error: internal error\n")
        return 1
    }
}
