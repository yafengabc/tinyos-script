#include <time.h>
int fib(int n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }
int main() {
    int r;
    long t0;
    long t1;
    t0 = clock();
    r = fib(34);
    t1 = clock();
    printf("fib=%d us=%d\n", r, (int)(t1 - t0));
    return 0;
}
