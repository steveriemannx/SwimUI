// ExternLib.sw -- a tiny `@extern` module used by the language test suite.
//
// The test suite's positive extern case: the declarations here say what the
// Swim side may call, `ExternLib.link` says where the C comes from, and
// `testlib.c` follows the runtime value ABI (every argument and the result is
// a `SwimValue`).  `tests/run_tests.sh` compiles and runs `main.sw`, which
// imports this module.

@extern("testlib_add")
func externAdd(a: Int, b: Int) -> Int

@extern("testlib_greet")
func externGreet(name: String) -> String

@extern("testlib_negate")
func externNegate(value: Bool) -> Bool

@extern("testlib_scaled")
func externScaled(value: Double, by: Double) -> Double

@extern("testlib_sum")
func externSum(values: [Int]) -> Int
