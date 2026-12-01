// Two declarations cannot bind the same C symbol.
@extern("same_symbol")
func first() -> Int

@extern("same_symbol")
func second() -> Int
