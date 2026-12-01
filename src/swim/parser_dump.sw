// parser_dump.sw -- canonical AST dump for the bootstrap parser differ.
//
// Usage: parser_dump <source-file>
//
// Prints `module.dump()` for the parsed module (the canonical format
// documented in `ast.sw`).  On a thrown CompileError it prints one
//
//     E <line> <col> <escaped-message>
//
// record and exits 0, so `tests/bootstrap/cseed_parser_diff.sh` can compare
// error behaviour against `cseed astdump` too.  The record format is the same
// one `lexer_dump.sw` uses: the message is escaped byte-wise, printable ASCII
// 0x20..0x7E verbatim except backslash (written as two backslashes), every
// other byte as `\xHH` with uppercase hex digits; the empty string is written
// as `\e`.
//
// Exit status: 0 on success (including a CompileError), 2 on usage/IO errors,
// 1 on an unexpected internal error.
import ast
import errors
import parser

@main
struct ParserDump {
    static func main() {
        let args = commandLineArguments()
        if args.count < 2 {
            writeStderr("usage: parser_dump <source-file>\n")
            exit(2)
        }
        let path = args[1]
        if let src = readFile(path) {
            do {
                let module = try parse_source(src, path)
                print(module.dump())
            } catch let e as CompileError {
                let eline = e.line < 0 ? 0 : e.line
                let ecol = e.col < 0 ? 0 : e.col
                print("E " + String(eline) + " " + String(ecol) + " "
                    + field(e.message))
            } catch {
                writeStderr("parser_dump: internal error\n")
                exit(1)
            }
        } else {
            writeStderr("parser_dump: cannot read " + path + "\n")
            exit(2)
        }
    }
}

// Escape one string field byte-wise.  The empty string becomes `\e`.
func field(_ s: String) -> String {
    if s.isEmpty {
        return "\\e"
    }
    var out = ""
    for ch in s {
        let b = Int(ch)
        if b == 0x5C {
            out = out + "\\\\"
        } else if b >= 0x20 && b <= 0x7E {
            out = out + String(ch)
        } else {
            out = out + "\\x" + hex_upper((b >> 4) & 0xF)
                + hex_upper(b & 0xF)
        }
    }
    return out
}

func hex_upper(_ n: Int) -> String {
    if n < 10 {
        return String(Character(0x30 + n))
    }
    return String(Character(0x37 + n))
}
