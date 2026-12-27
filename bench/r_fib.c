int fib(int n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }
int main() {
    int r; int t0; int t1;
    t0 = uptime();
    r = fib(34);
    t1 = uptime();
    printf("fib=%d\n", r);
    printf("ms=%d\n", t1 - t0);
    return 0;
}
