// checker_dump.sw -- single-file checker driver.
//
// Usage: checker_dump <source-file>
//
// Runs the single-file pipeline
//
//     parse_source(src, path) -> build_registry(module, path)
//         -> check_program(module, registry, path)
//
// and prints one line:
//
//   OK                                  the program type-checked
//   E <line> <col> <message>            a CompileError; a negative line/col
//                                       means "absent"
//
// A diagnostic exits 0 so a caller can compare the line as data; usage and I/O
// errors exit 2 (a non-zero exit is a harness failure, not a diagnostic).
//
// Import resolution is milestone M6: only single-file programs can be checked
// here, so corpus files that contain `import` are out of scope.
import errors
import ast
import types
import parser
import checker

@main
struct CheckerDump {
    static func main() {
        let args = commandLineArguments()
        if args.count < 2 {
            writeStderr("usage: checker_dump <source-file>\n")
            exit(2)
        }
        let path = args[1]
        if let src = readFile(path) {
            do {
                let module = try parse_source(src, path)
                let registry = try build_registry(module, path)
                try check_program(module, registry, path)
                print("OK")
            } catch let e as CompileError {
                print("E " + String(e.line) + " " + String(e.col) + " "
                    + e.message)
            } catch {
                writeStderr("checker_dump: internal error\n")
                exit(2)
            }
        } else {
            writeStderr("checker_dump: cannot read " + path + "\n")
            exit(2)
        }
    }
}
