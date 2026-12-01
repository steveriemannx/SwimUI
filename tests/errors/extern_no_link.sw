// A module with @extern declarations needs a <Module>.link sidecar, this file
// has none, so importing/using the declaration is a compile error.
@extern("test_symbol")
func externWithoutLink() -> Int
