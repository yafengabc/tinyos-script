#include <macro1.h>
#include <macro1.h>
#define HDR "macro1.h"
#include HDR

#if defined(MACRO1_H) && (M_BASE == 10) && !defined(NO_SUCH)
#define M_OK 1
#elif 1
#define M_OK 99
#endif

#if M_LONG(1, 2) == 13
#define M_COND 7
#else
#define M_COND 8
#endif

#define M_TMP 100
#undef M_TMP
#ifdef M_TMP
#define M_AFTER_UNDEF 1
#else
#define M_AFTER_UNDEF 2
#endif

#if defined(__LINE__) && defined(__FILE__)
#define M_PREDEF 1
#else
#define M_PREDEF 0
#endif

int main(void) {
    int a = M_BASE;
    int b = M_TWICE(a); \
    b += M_LONG(1, 2);
    int line = __LINE__;
    printf("%d %d %d\n", a, b, M_OK);
    printf("%d %d %d\n", M_COND, M_AFTER_UNDEF, M_PREDEF);
    printf("%d\n", line > 0);
    return (a + b + M_OK + M_COND + M_AFTER_UNDEF + M_PREDEF) % 256;
}
