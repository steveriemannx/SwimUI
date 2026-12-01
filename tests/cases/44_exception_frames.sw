// Exception-frame lifetime and typed catch clauses without a catch-all.
import Foundation

struct E: Error {
    var m: String
}

enum OtherError: Error {
    case bad(Int)
}

func mayThrow(_ n: Int) throws -> Int {
    if n == 0 { throw E(m: "zero") }
    if n < 0 { throw OtherError.bad(n) }
    return n
}

// Returning from inside a `do` body must close the try frame.
func catchAllInner(_ n: Int) -> Int {
    do {
        return try mayThrow(n)
    } catch {
        return -1
    }
}

print("inner", catchAllInner(7))
print("inner", catchAllInner(0))

// A typed catch without a trailing catch-all must not rethrow after it has
// handled the error.
do {
    _ = try mayThrow(0)
} catch let e as E {
    print("typed catch:", e.m)
}
print("after typed catch")

// A non-matching typed clause must fall through to the next clause.
do {
    _ = try mayThrow(-5)
} catch let e as E {
    print("wrong type", e.m)
} catch let e as OtherError {
    print("enum catch:", e)
}
print("after enum catch")
