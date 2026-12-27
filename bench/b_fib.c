/* fib: naive recursion, 52 x fib(34) ~ 594M calls, sized so the NAIVE form is >=1 s on every
 * compiler.  gcc keeps fib naive only with -fno-optimize-sibling-calls / -fno-inline
 * (~1.08 s); its default -O2 folds the recursion into a loop and is ~3x faster, so
 * that number is taken with -Runs 3 to still span >=1 s.  Repeating instead of
 * raising n keeps the recursion depth and the call pattern intact. */
volatile int REPS = 52;
int fib(int n) {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}
int main() {
    int k;
    int acc;
    k = 0;
    acc = 0;
    while (k < REPS) {
        acc = acc + fib(34);
        k = k + 1;
    }
    printf("fib=%d\n", acc);
    return 0;
}
