#include <stdarg.h>

int vsum(int n, va_list ap);

int sum_n(int n, ...);
int sum_n(int n, ...) {
    va_list ap;
    int s = 0;
    int i;
    va_start(ap, n);
    for (i = 0; i < n; i += 1) s += va_arg(ap, int);
    va_end(ap);
    return s;
}

int vsum(int n, va_list ap) {
    int s = 0;
    int i;
    for (i = 0; i < n; i += 1) s += va_arg(ap, int);
    return s;
}

int sum_via_helper(int n, ...) {
    va_list ap;
    int r;
    va_start(ap, n);
    r = vsum(n, ap);
    va_end(ap);
    return r;
}

long long sum_ll(int n, ...) {
    va_list ap;
    long long s = 0;
    int i;
    va_start(ap, n);
    for (i = 0; i < n; i += 1) s += va_arg(ap, long long);
    va_end(ap);
    return s;
}

double mix_vals(int n, const char *tag, ...) {
    va_list ap;
    double total = 0.0;
    int i;
    va_start(ap, tag);
    for (i = 0; i < n; i += 1) {
        total += va_arg(ap, double);
        if (tag[1] == 'x') total += va_arg(ap, int);
    }
    va_end(ap);
    return total;
}

int count_str(char *a, ...) {
    va_list ap;
    int c = 0;
    char *p = a;
    va_start(ap, a);
    while (p != 0) {
        c += (int)p[0];
        p = va_arg(ap, char *);
    }
    va_end(ap);
    return c;
}

int five_named(int a, int b, int c, int d, int e, ...) {
    va_list ap;
    int x;
    va_start(ap, e);
    x = va_arg(ap, int) + va_arg(ap, int);
    va_end(ap);
    return a + b + c + d + e + x;
}


int restart_test(int n, ...) {
    va_list ap;
    int a = 0;
    int b = 0;
    int i;
    va_start(ap, n);
    for (i = 0; i < n; i += 1) a += va_arg(ap, int);
    va_end(ap);
    va_start(ap, n);
    for (i = 0; i < n; i += 1) b += va_arg(ap, int);
    va_end(ap);
    return a * 100 + b;
}

double named_float_mix(float f, int n, ...) {
    va_list ap;
    double s = f;
    int i;
    va_start(ap, n);
    for (i = 0; i < n; i += 1) {
        if (i % 2 == 0) s += va_arg(ap, double);
        else s += va_arg(ap, unsigned int);
    }
    va_end(ap);
    return s;
}

int main(void) {
    int (*vf)(int, ...) = sum_n;
    double m1 = mix_vals(4, "plain", 1.5, 2.5, 3.25, 4.25);
    double m2 = mix_vals(2, "mix", 1.5, 10, 2.5, 20);
    int cs = count_str("A", "B", "C", (char *)0);

    printf("%d %d %d\n", sum_n(5, 10, 20, 30, 40, 50), sum_n(0), sum_n(11, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11));
    printf("%d %d\n", sum_via_helper(8, 1, 2, 3, 4, 5, 6, 7, 8), five_named(1, 2, 3, 4, 5, 10, 20));
    printf("%.2f %.2f\n", m1, m2);
    printf("%d %d\n", (int)(sum_ll(4, 1000000000LL, 2000000000LL, 3000000000LL, 4000000000LL) - 10000000000LL), vf(6, 1, 2, 3, 4, 5, 6));
    printf("%d\n", cs);
    printf("%d %.1f\n", restart_test(4, 1, 2, 3, 4), named_float_mix(1.5f, 4, 2.0, 3, 4.5, 5));
    return (sum_n(5, 10, 20, 30, 40, 50) + cs + five_named(1, 2, 3, 4, 5, 10, 20)) % 256;
}
