#include <stdarg.h>
int ext_sum(int n, ...);
double ext_mix(const char *fmt, ...);

int main(void) {
    double v = ext_mix("abc", 1.25, 2.5, 3.75);
    printf("%d %.2f\n", ext_sum(6, 10, 20, 30, 40, 50, 60), v);
    return ((int)ext_sum(3, 5, 10, 15) + (int)v) % 256;
}
