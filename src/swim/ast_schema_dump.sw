// ast_schema_dump.sw -- print the canonical AST schema.
//
// Prints one line per node kind, `<Kind>: <field> <field> ...`, with the fields
// in declaration order and inherited fields first (see `astSchemaLines` in
// `ast.sw`).  The Swim-only `nodeId` field is listed; a comparison against
// another object model drops that one token first.

import ast

@main
struct AstSchemaDump {
    static func main() {
        for line in astSchemaLines() {
            print(line)
        }
    }
}
