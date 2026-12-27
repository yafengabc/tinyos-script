#include <stdarg.h>
int ext_sum(int n, ...);
double ext_mix(const char *fmt, ...);

int ext_sum(int n, ...) {
    va_list ap;
    int s = 0;
    int i;
    va_start(ap, n);
    for (i = 0; i < n; i += 1) s += va_arg(ap, int);
    va_end(ap);
    return s;
}

double ext_mix(const char *fmt, ...) {
    va_list ap;
    double s = 0.0;
    int i;
    va_start(ap, fmt);
    for (i = 0; i < 3; i += 1) s += va_arg(ap, double);
    va_end(ap);
    return s;
}
