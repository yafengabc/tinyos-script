
extern int ext_a[];
extern int ext_m[][4];

int get_ext(void) {
    extern int ext_a[];
    int s = 0;
    int i;
    for (i = 0; i < 5; i += 1) s += ext_a[i];
    return s;
}

int main(void) {
    int i;
    int j;
    int ms = 0;
    for (i = 0; i < 3; i += 1) {
        for (j = 0; j < 4; j += 1) ms += ext_m[i][j];
    }
    ext_a[2] = 100;
    printf("%d %d %d\n", get_ext(), ms, ext_a[2]);
    return (get_ext() + ms) % 256;
}
