// C trigraphs rewrite "??=" (and seven other "??x" pairs) inside C string
// literals; the compiler escapes '?' in the C it emits, so a Swim string keeps
// its bytes.  This test used to fail for compilers built from C: the escape was
// missing from the string emitter (cseed and src/swim/codegen.sw).
print("??= ??/ ??' ??( ??) ??! ??< ??> ??-")
print("a?b?c ??")
print("one ? two ?? three")
