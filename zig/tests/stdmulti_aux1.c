#include <stdio.h>
#include <stdlib.h>
#include <string.h>

size_t count_a(const char *s);

int main(void) {
    size_t a = count_a("banana");
    char *p = (char *)realloc(NULL, 16);
    strcpy(p, "abc");
    strcat(p, "def");
    size_t b = strlen(p);
    int ok = (strcmp(p, "abcdef") == 0 && b == 6 && p != NULL);
    free(p);
    printf("%d %d %d\n", (int)a, (int)b, ok);
    return (int)(a * 10 + b + (size_t)ok);
}
