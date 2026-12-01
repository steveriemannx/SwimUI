// Only free functions can be extern: a member is defined by its type.
struct Holder {
    @extern("test_symbol")
    func fetch() -> Int
}
