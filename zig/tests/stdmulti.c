#include <stdio.h>
#include <stdlib.h>
#include <string.h>

size_t count_a(const char *s) {
    size_t n = 0;
    size_t i;
    for (i = 0; s[i] != 0; i++) {
        if (s[i] == 'a') n += 1;
    }
    return n;
}
