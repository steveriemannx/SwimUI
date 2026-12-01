// errors.sw -- diagnostics shared by the self-hosted Swim compiler.
//
// A diagnostic carries only the message and the source location; optional
// source-text and hint fields are omitted because nothing renders them here.
//
// Swim's Int fields cannot be nil, so a negative `line`/`col` means "absent".
// Lexer diagnostics always carry both coordinates.

struct CompileError: Error {
    var message: String
    var filename: String
    var line: Int
    var col: Int

    // `render()` produces:
    //
    //     error: <message>
    //     <filename>:<line>:<col>: error: <message>   (when a filename exists)
    //
    // Hint and source-excerpt rendering are not implemented here; the location
    // fields are.
    func render() -> String {
        var head = "error: " + self.message
        if self.filename.isEmpty {
            return head
        }
        var loc = self.filename
        if self.line >= 0 {
            loc = loc + ":" + String(self.line)
            if self.col >= 0 {
                loc = loc + ":" + String(self.col)
            }
        }
        return loc + ": " + head
    }
}
