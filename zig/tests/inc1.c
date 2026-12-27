#include "inc_common.h"
#include "inc_common.h"
#include "inc_once.h"
#include "inc_once.h"

#define FLAG 5
#undef FLAG
#define FLAG 7

#if defined(INC_COMMON_H) && (BASE == 10) && !defined(NOPE)
#define COND 1
#elif 1
#define COND 2
#else
#define COND 3
#endif

#if 0
#define COND 99
#error should be skipped
#endif

#if (BASE * 2 + 1 == 21)
#define MAYBE 4
#endif
#ifdef NOPE
#define MAYBE 99
#endif

/* block comment before a function */
int ext_add(int a, int b) { return a + b + BASE; }

int main() {
    struct Pt p = {BASE, BASE + TWICE};
    struct Once o = {5};
    static int s = 5;
    static int sarr[3] = {1, 2, 3};
    int sum = addp(&p) + ext_add(1, 2) + FLAG + COND + MAYBE + o.z;
    s += 2;
    sarr[1] += s;
    printf("%d %d %d\n", p.x, p.y, addp(&p));
    printf("%d %d %d\n", ext_add(1, 2), FLAG, COND);
    printf("%d %d %d\n", MAYBE, s, sarr[1]);
    printf("%d %d\n", o.z, sum);
    printf("quoted BASE FLAG stays\n");
    return (sum + s + sarr[1]) % 256;
}
