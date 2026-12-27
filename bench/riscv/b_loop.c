int main() {
    int i;
    int s;
    int t0;
    int t1;
    s = 0;
    i = 0;
    t0 = uptime();
    while (i < 2000000) {
        s = s + i * 3;
        i = i + 1;
    }
    t1 = uptime();
    printf("loop=%d\n", s);
    printf("ms=%d\n", t1 - t0);
    return 0;
}
