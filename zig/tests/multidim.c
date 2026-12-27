typedef int Row[4];
typedef int Mat[3][4];

int g[2][3] = {{1, 2, 3}, {4, 5, 6}};
struct S { int a[2][2]; };

int main(void) {
    int a[2][3] = {{1, 2, 3}, {4, 5, 6}};
    int i;
    int j;
    int s = 0;
    Row r = {10, 20, 30, 40};
    Mat m = {{1, 2, 3, 4}, {5, 6, 7, 8}, {9, 10, 11, 12}};
    struct S st = {{{1, 2}, {3, 4}}};
    for (i = 0; i < 2; i += 1) {
        for (j = 0; j < 3; j += 1) {
            s += a[i][j];
        }
    }
    printf("%d %d %d\n", s, (int)sizeof(a), (int)sizeof(a[0]));
    printf("%d %d %d\n", g[1][2], m[2][3], r[2]);
    printf("%d %d %d\n", st.a[1][0], (int)sizeof(Row), (int)sizeof(Mat));
    Row rows[2] = {{1, 2, 3, 4}, {5, 6, 7, 8}};
    Row *pr = rows;
    int (*pa)[4] = rows;
    r[1] += 5;
    a[1][1] = g[0][2];
    printf("%d %d\n", r[1], a[1][1]);
    printf("%d %d %d\n", pr[1][2], (*pr)[3], (int)sizeof(*pr));
    printf("%d %d %d\n", pa[1][1], (*pa)[2], (int)(pa[1] - pa[0]));
    return (s + g[1][2] + m[2][3] + r[1]) % 256;
}
