unsigned long long dbl2ull(double x) { return (unsigned long long)x; }
double ull2dbl(unsigned long long x) { return (double)x; }
int main() {
    unsigned int u = (unsigned int)-1;
    double du = (double)u;
    int back = (int)(du / 1000000.0);
    float f = (float)du;
    double wide = f;
    int c67 = (int)(char)67.9;
    int neg = (int)(-3.75);
    double d = (double)neg;
    long long q = (long long)(123456789.25 * 10.0);
    double qd = (double)q;
    unsigned long long big = dbl2ull(1.0e19);
    double backb = ull2dbl(big);
    unsigned int u5 = (unsigned int)-5;
    double du5 = (double)u5;
    unsigned char uc = 200;
    short sh = -12345;
    double duc = (double)uc;
    double dsh = (double)sh;
    unsigned long long uq = (unsigned long long)-1;
    double duq = (double)uq;
    printf("%.1f %d %.1f\n", du, back, wide);
    printf("%d %d %.1f\n", c67, neg, d);
    printf("%.4f %llu\n", qd, big);
    printf("%.1f %.1f\n", du5, (double)backb);
    printf("%.1f %.1f %.1f\n", duc, dsh, duq);
    return (back + c67 + neg + (int)q + 5) % 251;
}
