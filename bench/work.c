int a[300];
int main() {
    int i;
    int j;
    int t;
    int reps;
    int cnt;
    int s;
    cnt = 0;
    s = 0;
    i = 0;
    while (i < 10000000) { s = s + i; i = i + 1; }
    i = 0;
    while (i < 300) { a[i] = 300 - i; i = i + 1; }
    reps = 0;
    while (reps < 200) {
        i = 0;
        while (i < 299) {
            j = 0;
            while (j < 299 - i) {
                cnt = cnt + 1;
                if (a[j] > a[j + 1]) { t = a[j]; a[j] = a[j + 1]; a[j + 1] = t; }
                j = j + 1;
            }
            i = i + 1;
        }
        reps = reps + 1;
    }
    printf("cmp=%d\n", cnt);
    printf("sum=%d\n", s);
    printf("sort=%d\n", a[0]);
    return 0;
}
