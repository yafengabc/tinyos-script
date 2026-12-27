int a[300];
int sum_loop(int n) {
    int i;
    int s;
    i = 0;
    s = 0;
    while (i < n) {
        s = s + i;
        i = i + 1;
    }
    return s;
}
int fib(int n) {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}
int main() {
    int i;
    int j;
    int t;
    int r;
    int reps;
    i = 0;
    while (i < 300) {
        a[i] = 300 - i;
        i = i + 1;
    }
    reps = 0;
    while (reps < 200) {
        i = 0;
        while (i < 299) {
            j = 0;
            while (j < 299 - i) {
                if (a[j] > a[j + 1]) {
                    t = a[j];
                    a[j] = a[j + 1];
                    a[j + 1] = t;
                }
                j = j + 1;
            }
            i = i + 1;
        }
        reps = reps + 1;
    }
    r = sum_loop(10000000);
    printf("loop=%d\n", r);
    r = fib(24);
    printf("fib=%d\n", r);
    printf("sort=%d\n", a[0]);
    return 0;
}
