// The C ABI has no generics.
@extern("test_symbol")
func externGeneric<T>(_ value: T) -> Int
