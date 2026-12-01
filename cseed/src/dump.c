/* dump.c -- canonical token dump (see dump.h for the record format). */
#include "dump.h"

#include <stdio.h>

/* Escape one field byte-wise; the empty string becomes `\e`. */
static void print_field(Str s) {
    size_t i;
    if (s.len == 0) {
        fputs("\\e", stdout);
        return;
    }
    for (i = 0; i < s.len; i++) {
        unsigned char b = (unsigned char)s.data[i];
        if (b == 0x5C) {
            fputs("\\\\", stdout);
        } else if (b >= 0x20 && b <= 0x7E) {
            putchar((int)b);
        } else {
            printf("\\x%02X", (unsigned)b);
        }
    }
}

void dump_tokens(TokenVec* toks) {
    size_t i, j;
    for (i = 0; i < toks->len; i++) {
        Token* t = &toks->data[i];
        fputs("T ", stdout);
        print_field(t->kind);
        printf(" %d %d ", t->line, t->col);
        print_field(t->value);
        putchar('\n');
        for (j = 0; j < t->parts.len; j++) {
            StringPart* p = &t->parts.data[j];
            fputs("P ", stdout);
            print_field(p->kind);
            putchar(' ');
            print_field(p->text);
            printf(" %d %d\n", p->line, p->col);
        }
    }
}

void dump_error(int line, int col, Str message) {
    printf("E %d %d ", line, col);
    print_field(message);
    putchar('\n');
}
