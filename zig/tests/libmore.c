#include <stdio.h>
#include <string.h>
#include <stdlib.h>

int main(void) {
    char b[64] = "abc";
    strncat(b, "defgh", 3);
    printf("%s %d\n", b, (int)strncat(b, "xyz", 10) == 0 ? 1 : (int)strlen(b));

    char s[] = "hello";
    printf("%d %d %d\n", (int)(strrchr(s, 'l') - s), (int)(strrchr(s, 'o') - s), strrchr(s, 'z') == NULL);
    printf("%d %d %d\n", (int)strspn("abcdef", "abc"), (int)strcspn("abcdef", "de"), (int)(strpbrk(s, "xyzol") - s));

    char hs[] = "hello world";
    char ns[] = "lo w";
    char es[] = "";
    printf("%d %d %d\n", (int)(strstr(hs, ns) - hs), strstr(hs, "xyz") == NULL, strstr(hs, es) == hs);
    printf("%d %d\n", (int)((char *)memchr(hs, 'w', 11) - hs), memchr(hs, 'Q', 5) == NULL);

    char tokbuf[32] = "one,two;;three,four";
    char *tk = strtok(tokbuf, ",;");
    int lens = 0;
    int cnt = 0;
    while (tk != NULL) {
        lens = lens * 10 + (int)strlen(tk);
        cnt += 1;
        tk = strtok(NULL, ",;");
    }
    printf("%d %d\n", cnt, lens);

    char num1[] = "  -0x1fZ";
    char *e1;
    long v1 = strtol(num1, &e1, 0);
    char num2[] = "017 rest";
    char *e2;
    long v2 = strtol(num2, &e2, 0);
    char num3[] = "255!";
    unsigned long v3 = strtoul(num3, NULL, 10);
    printf("%ld %d %ld %d %lu\n", v1, (int)(e1 - num1), v2, (int)(e2 - num2), v3);

    srand(7);
    int r1 = rand();
    int r2 = rand();
    int r3 = rand();
    printf("%d %d %d %d\n", r1, r2, r3, RAND_MAX);

    char out[128];
    char word[] = "abc";
    int n1 = sprintf(out, "%s:%d:%.2f:%o", word, 42, 3.25, 8);
    int n2 = sprintf(out, "%d-%d-%d-%d-%d end", 1, 2, 3, 4, 5);
    printf("%d %d %d %s\n", n1, n2, (int)strlen(out), out);
    return (r1 % 7 + (int)strlen(b) + n1 + n2) % 256;
}
