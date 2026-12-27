double g1 = 1.0 / 3.0;
double g2 = 1 / 2;
float g3 = 2.5f;
double gsum = 1.5 + 2.25;
double arr[3] = {0.5, 1.5, 2.5};
double gscale = 2.0;

double dot(double *a, double *b, int n) {
    double s = 0.0;
    for (int i = 0; i < n; i++) s += a[i] * b[i];
    return s;
}
int main() {
    double x[3] = {1.0, 0.5, 2.0};
    double d = dot(arr, x, 3);
    gsum += d;
    arr[1] = arr[1] * gscale;
    printf("%.6f %.6f\n", g1, g2);
    printf("%.3f %.3f\n", gsum, (double)g3);
    printf("%.2f %.2f\n", arr[1], arr[2] * gscale);
    return (int)d % 251;
}
