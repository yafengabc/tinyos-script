/* sort: 300 global ints, 50000 bubble passes (~2.2G compares)
 * The pass count is what buys the >=1 s sample: at 70 ms the 5 ms launch poll and per-run jitter
 * were eating the whole signal (±10% between rounds).  Output is unchanged
 * (sort=301) because the array is already ordered after the first pass. */
int a[300];
int main() {
    int i;
    int j;
    int t;
    int reps;
    i = 0;
    while (i < 300) {
        a[i] = 300 - i;
        i = i + 1;
    }
    reps = 0;
    while (reps < 50000) {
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
    printf("sort=%d\n", a[0] + a[299]);
    return 0;
}
