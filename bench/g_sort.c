#include <time.h>
int a[300];
int main() {
    int i; int j; int t; int reps;
    long t0; long t1;
    i = 0;
    while (i < 300) { a[i] = 300 - i; i = i + 1; }
    t0 = clock();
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
    t1 = clock();
    printf("sort=%d us=%d\n", a[0] + a[299], (int)(t1 - t0));
    return 0;
}
