// lexer_dump.sw -- canonical token dump for the bootstrap lexer differ.
//
// Usage: lexer_dump <source-file>
//
// The record format is shared with `cseed lexdump`, which
// `tests/bootstrap/cseed_lexer_diff.sh` compares this dump against:
//
//   T <kind> <line> <col> <escaped-value>
//   P <kind> <escaped-text> <line> <col>     (0+ after a string T record)
//   E <line> <col> <escaped-message>          (lexer error; then no records)
//
// One record per line, single-space separated, no tabs, no trailing spaces.
// Every string field is escaped byte-wise: printable ASCII 0x20..0x7E is
// verbatim except backslash (written as two backslashes); every other byte is
// `\xHH` with uppercase hex digits.  An empty field is written as `\e`, a
// sequence that escaping can never produce otherwise (a literal backslash is
// always `\\`, and `\` followed by anything but `\` or `x` never occurs), so
// the field count stays fixed.
//
// On a thrown CompileError the program prints the E record and exits 0, so
// the differ can compare error behaviour as well.

import errors
import token
import lexer

@main
struct LexerDump {
    static func main() {
        let args = commandLineArguments()
        if args.count < 2 {
            writeStderr("usage: lexer_dump <source-file>\n")
            exit(1)
        }
        let path = args[1]
        if let src = readFile(path) {
            do {
                let pre = preprocess(src, path)
                let toks = Lexer(src: pre, filename: path).tokenize()
                dump_tokens(toks)
            } catch let e as CompileError {
                let eline = e.line < 0 ? 0 : e.line
                let ecol = e.col < 0 ? 0 : e.col
                print("E " + String(eline) + " " + String(ecol) + " "
                    + field(e.message))
            } catch {
                writeStderr("lexer_dump: internal error\n")
                exit(1)
            }
        } else {
            writeStderr("lexer_dump: cannot read " + path + "\n")
            exit(1)
        }
    }
}

func dump_tokens(_ toks: [Token]) {
    for tok in toks {
        print("T " + field(tok.kind) + " " + String(tok.line) + " "
            + String(tok.col) + " " + field(tok.value))
        for p in tok.parts {
            print("P " + field(p.kind) + " " + field(p.text) + " "
                + String(p.line) + " " + String(p.col))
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
