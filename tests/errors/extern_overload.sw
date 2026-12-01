// An extern declaration is one C function, so it cannot be overloaded.
@extern("sym_a")
func repeated() -> Int

@extern("sym_b")
func repeated() -> Bool
