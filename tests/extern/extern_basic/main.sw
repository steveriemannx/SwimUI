// The positive `@extern` test: calls of the C functions in testlib.c through
// the declarations of ExternLib.sw (see also tests/errors/extern_*.sw).

import ExternLib

print(externAdd(a: 2, b: 40))
print(externGreet(name: "Swim"))
print(externNegate(value: true))
print(externScaled(value: 1.5, by: 4.0))
print(externSum(values: [1, 2, 3, 4]))
