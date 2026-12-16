/* Memoized fib(24): algorithmic comparison for tests/benchfib.c.  The
 * interpreter/native speed benchmark stays benchfib.c; this one shows the
 * effect of caching recursive results in the IR program itself. */
int memo[32];

int fib(int n) {
    if (n < 2)
        return n;
    if (memo[n] != 0)
        return memo[n];
    memo[n] = fib(n - 1) + fib(n - 2);
    return memo[n];
}

int main() {
    int t0;
    int t1;
    int s;

    t0 = uptime();
    s = fib(24);
    t1 = uptime();
    print(t1 - t0);
    print(s);
    return 0;
}
