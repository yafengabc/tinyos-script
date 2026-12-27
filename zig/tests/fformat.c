int main() {
    double e = 12345.678;
    printf("%e\n", e);
    printf("%.2e %G\n", e, 0.00012345);
    printf("%.3g %g\n", 123.456, 123456789.0);
    printf("%8.2f|%-8.2f\n", 3.14159, 2.5);
    printf("%+08.2f|%.0f\n", -1.5, 2.6);
    printf("%.4f %.4f\n", 0.0625, -0.0625);
    printf("%10.1f|%-10.1f\n", 12.3, -0.5);
    printf("%010.1f\n", 3.7);
    return 0;
}
