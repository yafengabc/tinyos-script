float avg(float *a, int n) {
    float s = 0.0f;
    for (int i = 0; i < n; i++) s += a[i];
    return s / (float)n;
}
int main() {
    double z = 0.0;
    double nanv = z / z;
    int c1 = (nanv == nanv);
    int c2 = (nanv != nanv);
    int c3 = (nanv < 1.0);
    int c4 = (nanv >= 1.0);
    int c5 = !nanv;
    double inf = 1.0 / z;
    int c6 = (inf > 1.0e300);
    unsigned long long uq = (unsigned long long)-1;
    double duq = (double)uq;
    float fa[3] = {1.0f, 2.0f, 4.0f};
    float av = avg(fa, 3);
    printf("%d %d %d\n", c1, c2, c3);
    printf("%d %d %d\n", c4, c5, c6);
    printf("%.1f %.0f %.0f\n", duq, -0.0, 0.0);
    printf("%d %d %.4f\n", sizeof(float), sizeof(double), (double)av);
    return c1 + c2 * 2 + c3 * 4 + c4 * 8 + c5 * 16 + c6 * 32 + (int)(av * 10.0);
}
