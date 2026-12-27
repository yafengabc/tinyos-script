typedef int Row[4];

int sum1d(int a[], int n) {
    int s = 0;
    int i;
    for (i = 0; i < n; i += 1) s += a[i];
    return s;
}

int sum2d(int m[][4], int rows) {
    int s = 0;
    int i;
    int j;
    for (i = 0; i < rows; i += 1) {
        for (j = 0; j < 4; j += 1) s += m[i][j];
    }
    return s;
}

int elem2d(int m[2][3], int i, int j) { return m[i][j]; }

int sumrow(Row r) { return r[0] + r[1] + r[2] + r[3]; }

int main(void) {
    int a[5] = {1, 2, 3, 4, 5};
    int m[2][4] = {{1, 2, 3, 4}, {5, 6, 7, 8}};
    int m3[2][3] = {{1, 2, 3}, {4, 5, 6}};
    Row r = {10, 20, 30, 40};
    int (*fp)(int[][4], int) = sum2d;
    printf("%d %d %d\n", sum1d(a, 5), sum2d(m, 2), elem2d(m3, 1, 2));
    printf("%d %d\n", sumrow(r), fp(m, 2));
    return (sum1d(a, 5) + sum2d(m, 2) + sumrow(r)) % 256;
}
