struct Sum { int v; };

int add8(int a, int b, int c, int d, int e, int f, int g, int h) {
    return a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h;
}

double mix7(int a, double b, int c, double d, int e, double f, int g) {
    return a + b * 2.0 + c * 3.0 + d * 4.0 + e * 5.0 + f * 6.0 + g * 7.0;
}

struct Sum make_sum(int a, int b, int c, int d, int e, int f) {
    struct Sum s;
    s.v = a + b + c + d + e + f;
    return s;
}

int main(void) {
    struct Sum s = make_sum(1, 2, 3, 4, 5, 6);
    printf("%d\n", add8(1, 2, 3, 4, 5, 6, 7, 8));
    printf("%d %.1f\n", s.v, mix7(1, 2.5, 3, 4.5, 5, 6.5, 7));
    printf("%o %o %*d\n", 8, 511, 6, 42);
    printf("%d %f %d %f %d %d\n", 1, 2.5, 3, 4.5, 5, 6);
    printf("%-5s|%05d|%+d|%.2f|%x|%o\n", "ab", 42, 7, 3.14159, 255, 64);
    return (add8(8, 7, 6, 5, 4, 3, 2, 1) + s.v) % 256;
}
