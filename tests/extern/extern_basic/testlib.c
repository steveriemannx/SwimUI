/* testlib.c -- the C side of the `@extern` language test.
 *
 * Every function follows the runtime value ABI the compiler emits for
 * `@extern` declarations: arguments and result are `SwimValue`s (the shim of
 * a real binding is where the typed ABI is adapted; this one is the bare
 * minimum a test needs).
 */
#include "swimrt.h"

#include <stdio.h>

SwimValue testlib_add(SwimValue a, SwimValue b) {
    return SwimInt(SwimUnboxInt(a) + SwimUnboxInt(b));
}

SwimValue testlib_greet(SwimValue name) {
    const char* who = SwimStringData(name);
    char buf[128];
    snprintf(buf, sizeof buf, "Hello, %s!", who);
    return SwimCStr(buf);
}

SwimValue testlib_negate(SwimValue value) {
    return SwimBool(!SwimUnboxBool(value));
}

SwimValue testlib_scaled(SwimValue value, SwimValue by) {
    return SwimDouble(SwimUnboxDouble(value) * SwimUnboxDouble(by));
}

SwimValue testlib_sum(SwimValue values) {
    SwimArrayObj* array = (SwimArrayObj*)values;
    int64_t total = 0;
    for (int64_t i = 0; i < array->n; i++) {
        total += SwimUnboxInt(array->items[i]);
    }
    return SwimInt(total);
}
