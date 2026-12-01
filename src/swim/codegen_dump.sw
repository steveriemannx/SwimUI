// codegen_dump.sw -- emit the direct C backend output for one source file.
//
// Usage: codegen_dump <source-file>
//
// Single-file pipeline:
//
//     module   = parse_source(src, path)      // preprocess + tokenize + parse
//     registry = build_registry(module, path)
//     c_code   = generate(module, registry, path)
//
// `parse_source` runs `preprocess` and `tokenize` itself
// (`lexer.tokenize(src, filename)`), so the explicit preprocess/lexer steps of
// the plan are folded into it here.
//
// Single-file mode ignores `import` statements: there is no module resolution
// yet (`modules.sw`), so corpus files that contain imports are out of scope.
//
// Output: the generated C source, byte-exact.  `print` always appends one
// newline, so the trailing newline of the C text is stripped before printing
// (the text always ends with exactly one).
//
// Errors: a thrown CompileError prints
//
//     E <line> <col> <message>
//
// to stderr and exits 1 (line/col are -1 when the error carries no position).
// Exit status: 0 on success, 1 on a compile error, 2 on usage/IO errors.
import codegen
import errors
import parser
import types

@main
struct CodegenDump {
    static func main() {
        let args = commandLineArguments()
        if args.count < 2 {
            writeStderr("usage: codegen_dump <source-file>\n")
            exit(2)
        }
        let path = args[1]
        let maybe_src = readFile(path)
        if maybe_src == nil {
            writeStderr("codegen_dump: cannot read " + path + "\n")
            exit(2)
        }
        let src = maybe_src!
        do {
            let module = try parse_source(src, path)
            let registry = try build_registry(module, path)
            let c_code = try generate(module, registry, path)
            var out = c_code
            if out.hasSuffix("\n") {
                out = String(out.dropLast(1))
            }
            print(out)
        } catch let e as CompileError {
            writeStderr("E " + String(e.line) + " " + String(e.col) + " "
                + e.message + "\n")
            exit(1)
        } catch {
            writeStderr("codegen_dump: internal error\n")
            exit(1)
        }
    }
}
