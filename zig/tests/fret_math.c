#include <math.h>

int inc2(int x) { return x + 2; }
int dec2(int x) { return x - 2; }
int zero_fn(void) { return 42; }

int (*fwd_pick(int))(int);
int fwd_use(void) { return fwd_pick(1)(20); }

int (*fwd_pick(int k))(int) {
    if (k > 0) return inc2;
    return dec2;
}

int (*pick(int k))(int) {
    if (k == 0) return dec2;
    return inc2;
}

typedef int (*Z0)(void);
Z0 zglob = zero_fn;

int main(void) {
    int (*p)(int) = pick(1);
    int (*z2)(void) = zero_fn;
    Z0 z = &zero_fn;
    printf("%d %d %d\n", pick(1)(10), pick(0)(10), fwd_use());
    printf("%d %d %d\n", p(5), z2(), z());
    printf("%.6f %.1f %.1f\n", sqrt(2.0), sqrt(16.0), fabs(-3.5));
    printf("%.1f %.1f %.1f %.1f\n", floor(-1.2), ceil(-1.2), floor(2.7), ceil(2.2));
    printf("%.2f %.2f %.2f\n", sqrt(0), fabs(-2 * 3.0), sqrt(2) * 2.0);
    return (pick(1)(10) + z() + (int)sqrt(16.0)) % 256;
}
