#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <stddef.h>
#include <limits.h>
#include <float.h>

int main(void) {
    char buf[64];
    char buf2[64];
    const char *s = "hello world";

    printf("%d %d %d\n", (int)strlen(s), strcmp("abc", "abc") == 0, strcmp("abc", "abd") < 0);
    printf("%d %d\n", strcmp("abd", "abc") > 0, strncmp("abcdef", "abcXYZ", 3) == 0);

    strcpy(buf, "foo");
    strcat(buf, "bar");
    strncpy(buf2, "abcdef", 3);
    buf2[3] = 0;
    printf("%s %s %d\n", buf, buf2, (int)strlen(strcpy(buf2, "xyz")));

    char *p = strchr(s, 'o');
    char *q = strchr(s, 'Z');
    printf("%d %d %d\n", (int)(p - s), q == NULL, strchr(s, '\0') - s);

    memset(buf, 0, sizeof(buf));
    memcpy(buf, "abcdefgh", 8);
    memmove(buf + 2, buf, 6);
    printf("%s %d\n", buf, memcmp("abc", "abc", 3) == 0);
    memmove(buf, buf + 2, 6);
    printf("%s\n", buf);
    strncpy(buf2, "xy", 6);
    printf("%d %d\n", (int)strlen(buf2), (int)sizeof(buf2));

    int *arr = (int *)malloc(5 * sizeof(int));
    int *zarr = (int *)calloc(4, sizeof(int));
    for (int i = 0; i < 5; i++) arr[i] = (i + 1) * 10;
    int *rar = (int *)realloc(arr, 10 * sizeof(int));
    for (int i = 5; i < 10; i++) rar[i] = (i + 1) * 10;
    int cs = 0;
    for (int i = 0; i < 10; i++) cs += rar[i];
    int zs = 0;
    for (int i = 0; i < 4; i++) zs += zarr[i];
    free(rar);
    free(zarr);
    free(NULL);
    printf("%d %d %d\n", cs, zs, EXIT_SUCCESS + EXIT_FAILURE);

    printf("%d %d %d %d\n", abs(-42), abs(17), atoi("  -123abc"), atoi("+57xyz"));

    int flags = 0;
    if (isdigit('7') != 0) flags += 1;
    if (isdigit('a') != 0) flags += 100;
    if (isalpha('g') != 0) flags += 2;
    if (isalnum('Z') != 0) flags += 4;
    if (isupper('A') != 0) flags += 8;
    if (islower('A') != 0) flags += 1000;
    if (isspace(' ') != 0 && isspace('\n') != 0) flags += 16;
    if (isxdigit('F') != 0 && isxdigit('x') == 0) flags += 32;
    printf("%d %c %c %c %c\n", flags, toupper('m'), tolower('Q'), toupper('3'), tolower(' '));

    printf("%d %d %u %d\n", INT_MAX % 1000, INT_MIN == -2147483647 - 1, UINT_MAX == 4294967295U, CHAR_BIT);
    printf("%.2f %.1f\n", DBL_EPSILON * 1000.0, sqrt((double)DBL_DIG));
    size_t sz = strlen("abcd");
    printf("%d %d\n", (int)sz, (int)sizeof(size_t));
    return (cs + zs + flags + abs(-3)) % 256;
}
