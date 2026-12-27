int a[300];
int main() {
    int i; int j; int t; int reps; int t0; int t1;
    i = 0;
    while (i < 300) { a[i] = 300 - i; i = i + 1; }
    t0 = uptime();
    reps = 0;
    while (reps < 2000) {
        i = 0;
        while (i < 299) {
            j = 0;
            while (j < 299 - i) {
                if (a[j] > a[j + 1]) { t = a[j]; a[j] = a[j + 1]; a[j + 1] = t; }
                j = j + 1;
            }
            i = i + 1;
        }
        reps = reps + 1;
    }
    t1 = uptime();
    printf("sort=%d\n", a[0] + a[299]);
    printf("ms=%d\n", t1 - t0);
    return 0;
}
